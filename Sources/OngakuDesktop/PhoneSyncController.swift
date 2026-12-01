@preconcurrency import MultipeerConnectivity
import AppKit
import Foundation
import OSLog
#if !APP_STORE
import IOKit
#endif

struct DiscoveredPhone: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var pairingCode: String
}

struct USBMobileDevice: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
}

struct NearbyBrowserLifecycle: Equatable, Sendable {
    private(set) var isBrowsing = false

    mutating func startIfNeeded(controllerIsStarted: Bool, hasConnectedPeers: Bool) -> Bool {
        guard controllerIsStarted, !hasConnectedPeers, !isBrowsing else { return false }
        isBrowsing = true
        return true
    }

    mutating func stopIfNeeded() -> Bool {
        guard isBrowsing else { return false }
        isBrowsing = false
        return true
    }

    mutating func markStartFailed() {
        isBrowsing = false
    }
}

final class PhoneSyncController: NSObject, ObservableObject, @unchecked Sendable {
    nonisolated static let auditHistoryDefaultsKey = "deviceSync.overlayAudit.v1"
    @Published private(set) var connectionState: DeviceSyncConnectionState = .disconnected
    @Published private(set) var discoveredPhones: [DiscoveredPhone] = []
    @Published private(set) var usbMobileDevices: [USBMobileDevice] = []
    @Published private(set) var remoteItems: [DeviceSyncItem] = [] {
        didSet {
            remoteItemsByHash = Dictionary(grouping: remoteItems, by: \.sha256)
            remoteLibraryRevision &+= 1
        }
    }
    private(set) var remoteLibraryRevision: UInt64 = 0
    @Published private(set) var remoteStorageInfo: DeviceStorageInfo?
    @Published private(set) var remoteOverlays: [DeviceSyncTrackOverlay] = []
    @Published private(set) var remotePlaylistOverlays: [DeviceSyncPlaylistOverlay] = []
    @Published private(set) var latestOverlayReceipt: DeviceSyncOverlayReceipt?
    @Published private(set) var overlayAuditHistory: [DeviceSyncAuditEntry] = []
    @Published private(set) var transfers: [DeviceTransferState] = []
    private var transferProjectionIndex = DeviceTransferProjectionIndex()
    @Published private(set) var resumableTransfers: [DeviceTransferCheckpointSummary] = []
    @Published private(set) var isBulkSyncing = false
    @Published private(set) var bulkSyncTotalCount = 0
    @Published private(set) var bulkSyncCompletedCount = 0
    @Published private(set) var bulkSyncFailedCount = 0
    @Published private(set) var bulkSyncCurrentTitle: String?

    var onVerifiedIncomingFile: ((URL, DeviceSyncItem) -> Void)?
    var onReceivedOverlays: (([DeviceSyncTrackOverlay]) -> Void)?

    private let peerID = MCPeerID(displayName: Host.current().localizedName ?? "Mac")
    private lazy var session = MCSession(
        peer: peerID,
        securityIdentity: nil,
        encryptionPreference: .required
    )
    private lazy var browser = MCNearbyServiceBrowser(
        peer: peerID,
        serviceType: DeviceSyncService.serviceType
    )
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let defaults: UserDefaults
    private struct ResourceCommit {
        let item: DeviceSyncItem
        let generation: UUID
        let requiresReceipt: Bool
        let completion: (@Sendable (Error?) -> Void)?
        var gate = DeviceResourceCommitGate()
        var timeout: DispatchWorkItem?
    }
    // Accessed only on the main queue.
    private var resourceCommits: [UUID: ResourceCommit] = [:]
    private var remoteSupportsResourceReceipts = false
    private var remoteSupportsChunkTransfer = false
    private let lock = NSLock()
    private var peersByID: [String: MCPeerID] = [:]
    private var localItems: [UUID: DeviceSyncItem] = [:]
    private var localHashes: Set<String> = []
    private var remoteItemsByHash: [String: [DeviceSyncItem]] = [:]
    private var localURLs: [UUID: URL] = [:]
    private var localOverlays: [DeviceSyncTrackOverlay] = []
    private var localPlaylistOverlays: [DeviceSyncPlaylistOverlay] = []
    private var pendingResources: [UUID: DeviceSyncResourceAnnouncement] = [:]
    private var transferProgresses: [UUID: Progress] = [:]
    private var transferObservations: [UUID: NSKeyValueObservation] = [:]
    private var terminalTransferActions: [UUID: DeviceTransferControlAction] = [:]
    private var bulkUploadQueue: [UUID] = []
    private var bulkDownloadQueue: [UUID] = []
    private var bulkDownloadAwaitingSHA256: String?
    private var bulkOperationTimeoutWorkItem: DispatchWorkItem?
    private var discoveryRetryWorkItem: DispatchWorkItem?
    private var connectionAttemptTimeoutWorkItem: DispatchWorkItem?
    private var usbDetectionTimer: DispatchSourceTimer?
    private let usbDetectionQueue = DispatchQueue(
        label: "com.matsushibadenki.OngakuDesktop.usb-device-detection",
        qos: .utility
    )
    private var chunkTransfers: DeviceChunkTransferWorker!
    private var chunkEventTask: Task<Void, Never>?

    private var reconnectRequests = DeviceSyncReconnectRequests()
    private var automaticInvitationCooldowns: [String: Date] = [:]
    private static let connectionLogger = Logger(subsystem: "OngakuDesktop", category: "DeviceSync")
    private var browserLifecycle = NearbyBrowserLifecycle()
    private var isStarted = false

    init(defaults: UserDefaults = .standard, chunkWorker: DeviceChunkTransferWorker? = nil) {
        self.defaults = defaults
        super.init()
        let worker: DeviceChunkTransferWorker
        if let chunkWorker {
            worker = chunkWorker
        } else {
            let sender = DeviceChunkSessionSender(session)
            worker = DeviceChunkTransferWorker(checkpointDirectory: Self.checkpointDirectory,
                destination: .directory(FileManager.default.temporaryDirectory.appendingPathComponent("OngakuIncoming", isDirectory: true)), send: sender.send)
        }
        chunkTransfers = worker
        chunkEventTask = Task { @MainActor [weak self, events = worker.events] in
            for await event in events {
                guard !Task.isCancelled else { break }
                self?.applyChunkEvent(event)
            }
        }
        session.delegate = self
        browser.delegate = self
        if let data = defaults.data(forKey: Self.auditHistoryDefaultsKey),
           let history = try? decoder.decode([DeviceSyncAuditEntry].self, from: data) {
            overlayAuditHistory = history
        }
        refreshResumableTransfers(removingStale: true)
    }

    deinit {
        chunkEventTask?.cancel()
        chunkTransfers?.client.shutdown()
        bulkOperationTimeoutWorkItem?.cancel()
        connectionAttemptTimeoutWorkItem?.cancel()
        usbDetectionTimer?.cancel()
        transferProgresses.values.forEach { $0.cancel() }
        if browserLifecycle.stopIfNeeded() {
            browser.stopBrowsingForPeers()
        }
        session.disconnect()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        connectionState = .searching
        startUSBDetection()
        beginBrowsing()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        discoveryRetryWorkItem?.cancel()
        discoveryRetryWorkItem = nil
        connectionAttemptTimeoutWorkItem?.cancel()
        connectionAttemptTimeoutWorkItem = nil
        if browserLifecycle.stopIfNeeded() {
            browser.stopBrowsingForPeers()
        }
        interruptActiveTransfers()
        session.disconnect()
        connectionState = .disconnected
        lock.withLock { peersByID.removeAll() }
        discoveredPhones = []
        clearRemoteManifest()
        stopUSBDetection()
        resetBulkSync()
    }

    func updateLocalTracks(
        _ tracks: [Track],
        playbackEvents: [PlaybackEvent] = [],
        playlists: [Playlist] = [],
        displayTags: [Track.ID: [String]] = [:]
    ) {
        var items: [UUID: DeviceSyncItem] = [:]
        var urls: [UUID: URL] = [:]
        let statistics = PlaybackStatisticsResolver.statistics(
            events: playbackEvents,
            tracks: tracks
        )
        for track in tracks where track.health == .verified {
            let item = DeviceSyncItem(
                id: track.id,
                title: track.title,
                artist: track.artist,
                album: track.album,
                fileName: track.fileURL.lastPathComponent,
                fileSize: track.fileSize,
                sha256: track.sha256,
                modifiedAt: track.lastVerifiedAt ?? track.addedAt
            )
            items[item.id] = item
            urls[item.id] = track.fileURL
        }
        let tracksByID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        let playlistOverlays = playlists.filter { $0.smartDefinition == nil }.map { playlist in
            DeviceSyncPlaylistOverlay(
                id: playlist.id,
                name: playlist.name,
                tracks: playlist.entries.compactMap { entry in
                    guard let track = tracksByID[entry.trackID] else { return nil }
                    return DeviceSyncTrackReference(
                        sourceKey: "ongakuManaged:\(track.id.uuidString)",
                        title: track.title,
                        artist: track.artist,
                        album: track.album,
                        duration: track.duration
                    )
                },
                createdAt: playlist.createdAt,
                updatedAt: playlist.updatedAt
            )
        }
        lock.withLock {
            localItems = items
            localHashes = Set(items.values.map(\.sha256))
            localURLs = urls
            localOverlays = tracks.map { track in
                let trackStatistics = statistics[track.id] ?? TrackPlaybackStatistics()
                return DeviceSyncTrackOverlay(
                    sourceKey: "ongakuManaged:\(track.id.uuidString)",
                    title: track.title,
                    artist: track.artist,
                    album: track.album,
                    duration: track.duration,
                    isFavorite: track.isFavorite,
                    rating: track.rating,
                    playCount: trackStatistics.playCount,
                    skipCount: trackStatistics.skipCount,
                    lastPlayedAt: trackStatistics.lastPlayedAt,
                    displayTags: displayTags[track.id] ?? [],
                    updatedAt: max(
                        track.syncedOverlayUpdatedAt ?? .distantPast,
                        trackStatistics.lastPlayedAt ?? track.addedAt
                    )
                )
            }
            localPlaylistOverlays = playlistOverlays
        }
        sendManifestIfConnected()
    }

    var overlayPreviews: [DeviceSyncOverlayPreview] {
        let locals = lock.withLock { localOverlays }
        return remoteOverlays.map { remote in
            let matches = locals.filter { remote.matchesIdentity(of: $0) }
            guard matches.count == 1, let local = matches.first else {
                return DeviceSyncOverlayPreview(
                    remote: remote,
                    local: nil,
                    localTrackID: nil,
                    status: matches.isEmpty ? .unmatched : .ambiguous
                )
            }
            let trackID = UUID(uuidString: local.sourceKey.split(separator: ":").last.map(String.init) ?? "")
            return DeviceSyncOverlayPreview(
                remote: remote,
                local: local,
                localTrackID: trackID,
                status: remote.hasSameValues(as: local) ? .identical : .different
            )
        }.sorted {
            $0.remote.title.localizedStandardCompare($1.remote.title) == .orderedAscending
        }
    }

    func playlistPreviews(
        tracks: [Track],
        playlists: [Playlist]
    ) -> [DeviceSyncPlaylistPreview] {
        let localOverlays = tracks.map { track in
            DeviceSyncTrackOverlay(
                sourceKey: "ongakuManaged:\(track.id.uuidString)",
                title: track.title,
                artist: track.artist,
                album: track.album,
                duration: track.duration,
                isFavorite: track.isFavorite,
                rating: track.rating,
                playCount: 0,
                skipCount: 0,
                lastPlayedAt: nil,
                updatedAt: track.syncedOverlayUpdatedAt ?? track.addedAt
            )
        }
        let trackIDsBySourceKey = Dictionary(uniqueKeysWithValues: zip(
            localOverlays.map(\.sourceKey), tracks.map(\.id)
        ))

        return remotePlaylistOverlays.map { remote in
            var matchedTrackIDs: [Track.ID] = []
            var unmatchedTrackCount = 0
            var ambiguousTrackCount = 0
            for reference in remote.tracks {
                let matches = localOverlays.filter { reference.matchesIdentity(of: $0) }
                if matches.isEmpty {
                    unmatchedTrackCount += 1
                } else if matches.count > 1 {
                    ambiguousTrackCount += 1
                } else if let sourceKey = matches.first?.sourceKey,
                          let trackID = trackIDsBySourceKey[sourceKey] {
                    matchedTrackIDs.append(trackID)
                }
            }

            let local = playlists.first(where: { $0.id == remote.id })
            let hasTrackConflict = unmatchedTrackCount > 0 || ambiguousTrackCount > 0
            let status: DeviceSyncPlaylistMatchStatus
            if hasTrackConflict || local?.smartDefinition != nil {
                status = .conflicted
            } else if let local {
                let localTrackIDs = local.entries.map(\.trackID)
                status = local.name == remote.name && localTrackIDs == matchedTrackIDs
                    ? .identical
                    : .different
            } else {
                status = .new
            }
            return DeviceSyncPlaylistPreview(
                remote: remote,
                local: local,
                matchedTrackIDs: matchedTrackIDs,
                unmatchedTrackCount: unmatchedTrackCount,
                ambiguousTrackCount: ambiguousTrackCount,
                status: status
            )
        }.sorted {
            $0.remote.name.localizedStandardCompare($1.remote.name) == .orderedAscending
        }
    }

    func connect(to phone: DiscoveredPhone) {
        invite(phone, automatically: false)
    }

    func openFinderForUSBFileSharing() {
        let finderURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        NSWorkspace.shared.openApplication(
            at: finderURL,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    func sendOverlayReceipt(_ receipt: DeviceSyncOverlayReceipt) {
        latestOverlayReceipt = receipt
        send(.overlayReceipt(receipt))
    }

    func recordOverlayAudit(_ entry: DeviceSyncAuditEntry) {
        overlayAuditHistory.insert(entry, at: 0)
        overlayAuditHistory = Array(overlayAuditHistory.prefix(50))
        persistOverlayAuditHistory()
    }

    func markOverlayAuditUndone(_ id: UUID) {
        guard let index = overlayAuditHistory.firstIndex(where: { $0.id == id }) else { return }
        overlayAuditHistory[index].isUndone = true
        persistOverlayAuditHistory()
    }

    private func persistOverlayAuditHistory() {
        guard let data = try? encoder.encode(overlayAuditHistory) else { return }
        defaults.set(data, forKey: Self.auditHistoryDefaultsKey)
    }

    private func invite(_ phone: DiscoveredPhone, automatically: Bool) {
        guard let peer = lock.withLock({ peersByID[phone.id] }) else { return }
        guard isStarted, session.connectedPeers.isEmpty else { return }
        if case .connecting = connectionState { return }
        if automatically {
            guard automaticInvitationCooldowns[phone.id, default: .distantPast] <= .now else {
                return
            }
            automaticInvitationCooldowns[phone.id] = .now.addingTimeInterval(5 * 60)
        }
        connectionAttemptTimeoutWorkItem?.cancel()
        connectionState = .connecting(phone.name)
        Self.connectionLogger.notice("sync.invitation.started automatic=\(automatically, privacy: .public)")
        let context = try? encoder.encode(["pairingCode": phone.pairingCode])
        browser.invitePeer(peer, to: session, withContext: context, timeout: DeviceSyncService.invitationTimeout)

        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            guard let self,
                  case .connecting = connectionState,
                  session.connectedPeers.isEmpty else { return }
            Self.connectionLogger.notice("sync.invitation.timeout")
            connectionState = .failed(L10n.text("deviceSync.connect.timeout"))
            connectionAttemptTimeoutWorkItem = nil
        }
        connectionAttemptTimeoutWorkItem = timeoutWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + DeviceSyncService.connectionAttemptTimeout, execute: timeoutWorkItem)
    }

    private func attemptAutomaticConnection(to phone: DiscoveredPhone) {
        guard case .searching = connectionState else { return }
        invite(phone, automatically: true)
    }

    private func startUSBDetection() {
#if !APP_STORE
        guard usbDetectionTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: usbDetectionQueue)
        timer.schedule(deadline: .now(), repeating: 2, leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            let devices = Self.detectUSBMobileDevices()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let newlyConnected = self.usbMobileDevices.isEmpty && !devices.isEmpty
                self.usbMobileDevices = devices
                if newlyConnected, self.isStarted, self.session.connectedPeers.isEmpty {
                    self.beginBrowsing()
                }
            }
        }
        usbDetectionTimer = timer
        timer.resume()
#endif
    }

    private func stopUSBDetection() {
        usbDetectionTimer?.cancel()
        usbDetectionTimer = nil
        usbMobileDevices = []
    }

    nonisolated private static func detectUSBMobileDevices() -> [USBMobileDevice] {
#if APP_STORE
        []
#else
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var devices: [USBMobileDevice] = []
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }

            let vendor = usbProperty("idVendor", from: service) as? NSNumber
            let supportsIPhoneOS = usbProperty("SupportsIPhoneOS", from: service) as? NSNumber
            guard vendor?.intValue == 0x05AC, supportsIPhoneOS?.boolValue == true else { continue }

            let name = (usbProperty("USB Product Name", from: service) as? String)
                ?? (usbProperty("kUSBProductString", from: service) as? String)
                ?? "iPhone"
            let serial = (usbProperty("USB Serial Number", from: service) as? String)
                ?? (usbProperty("kUSBSerialNumberString", from: service) as? String)
            var registryID: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &registryID)
            devices.append(USBMobileDevice(
                id: serial ?? String(registryID),
                name: name
            ))
        }
        return devices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
#endif
    }

#if !APP_STORE
    nonisolated private static func usbProperty(
        _ key: String,
        from service: io_registry_entry_t
    ) -> Any? {
        IORegistryEntryCreateCFProperty(
            service,
            key as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue()
    }
#endif

    private func clearRemoteManifest() {
        remoteStorageInfo = nil
        remoteOverlays = []
        remotePlaylistOverlays = []
        remoteItems = []
        lock.withLock {
            remoteSupportsChunkTransfer = false
            remoteSupportsResourceReceipts = false
        }
    }

    func disconnect() {
        interruptActiveTransfers()
        session.disconnect()
        connectionState = isStarted ? .searching : .disconnected
        clearRemoteManifest()
        connectionAttemptTimeoutWorkItem?.cancel()
        connectionAttemptTimeoutWorkItem = nil
        resetBulkSync()
        if isStarted { beginBrowsing() }
    }

    func retryDiscovery() {
        guard isStarted else {
            start()
            return
        }
        if case .connecting = connectionState { return }
        guard session.connectedPeers.isEmpty else { return }
        // An active Bonjour browser only reports changes. Keep known phones
        // visible so the user can retry an invitation after a connection error.
        beginBrowsing()
    }

    func uploadToPhone(_ item: DeviceSyncItem) {
        sendLocalItem(item.id, direction: .macToPhone)
    }

    func syncToPhone(_ items: [DeviceSyncItem]) {
        guard !isBulkSyncing, !session.connectedPeers.isEmpty else { return }

        var seenHashes: Set<String> = []
        let pending = items.filter { item in
            needsUpload(toPhone: item) && seenHashes.insert(item.sha256).inserted
        }
        guard !pending.isEmpty else { return }

        bulkUploadQueue = pending.map(\.id)
        bulkDownloadQueue = []
        bulkDownloadAwaitingSHA256 = nil
        bulkSyncTotalCount = pending.count
        bulkSyncCompletedCount = 0
        bulkSyncFailedCount = 0
        bulkSyncCurrentTitle = nil
        isBulkSyncing = true
        sendNextBulkItem()
    }

    func synchronizeBidirectionally(
        uploadItems: [DeviceSyncItem],
        downloadItems: [DeviceSyncItem]
    ) {
        guard !isBulkSyncing, !session.connectedPeers.isEmpty else { return }

        var uploadHashes: Set<String> = []
        let uploads = uploadItems.filter {
            needsUpload(toPhone: $0) && uploadHashes.insert($0.sha256).inserted
        }
        var downloadHashes: Set<String> = []
        let downloads = downloadItems.filter {
            !hasLocalCopy(of: $0) && downloadHashes.insert($0.sha256).inserted
        }
        guard !uploads.isEmpty || !downloads.isEmpty else { return }

        bulkUploadQueue = uploads.map(\.id)
        bulkDownloadQueue = downloads.map(\.id)
        bulkDownloadAwaitingSHA256 = nil
        bulkSyncTotalCount = uploads.count + downloads.count
        bulkSyncCompletedCount = 0
        bulkSyncFailedCount = 0
        bulkSyncCurrentTitle = nil
        isBulkSyncing = true
        sendNextBulkItem()
    }

    func downloadFromPhone(_ item: DeviceSyncItem) {
        send(.requestItem(item.id))
    }

    func pauseTransfer(_ id: UUID) {
        applyTransferControl(.init(transferID: id, action: .pause), notifyPeer: true)
    }

    func resumeTransfer(_ id: UUID) {
        applyTransferControl(.init(transferID: id, action: .resume), notifyPeer: true)
    }

    func cancelTransfer(_ id: UUID) {
        applyTransferControl(.init(transferID: id, action: .cancel), notifyPeer: true)
    }

    func discardResumableTransfers() {
        chunkTransfers.client.submit(.discardCheckpoints)
    }

    func hasLocalCopy(of item: DeviceSyncItem) -> Bool {
        lock.withLock { localHashes.contains(item.sha256) }
    }

    func needsUpload(toPhone item: DeviceSyncItem) -> Bool {
        guard let copies = remoteItemsByHash[item.sha256] else { return true }
        return !copies.contains {
            $0.title == item.title && $0.artist == item.artist && $0.album == item.album
        }
    }

    func hasRemoteCopy(of item: DeviceSyncItem) -> Bool {
        remoteItemsByHash[item.sha256] != nil
    }

    private func resetBulkSync() {
        bulkOperationTimeoutWorkItem?.cancel()
        bulkOperationTimeoutWorkItem = nil
        bulkUploadQueue = []
        bulkDownloadQueue = []
        bulkDownloadAwaitingSHA256 = nil
        isBulkSyncing = false
        bulkSyncTotalCount = 0
        bulkSyncCompletedCount = 0
        bulkSyncFailedCount = 0
        bulkSyncCurrentTitle = nil
    }

    private func sendNextBulkItem() {
        guard isBulkSyncing else { return }
        guard !session.connectedPeers.isEmpty else { resetBulkSync(); return }

        if bulkDownloadAwaitingSHA256 != nil { return }
        if !bulkDownloadQueue.isEmpty {
            let itemID = bulkDownloadQueue.removeFirst()
            guard let item = remoteItems.first(where: { $0.id == itemID }) else {
                bulkSyncFailedCount += 1
                sendNextBulkItem()
                return
            }
            bulkSyncCurrentTitle = item.title
            bulkDownloadAwaitingSHA256 = item.sha256
            send(.requestItem(item.id))
            scheduleBulkDownloadTimeout(for: item.sha256)
            return
        }

        guard !bulkUploadQueue.isEmpty else {
            isBulkSyncing = false
            bulkSyncCurrentTitle = nil
            return
        }

        let itemID = bulkUploadQueue.removeFirst()
        bulkSyncCurrentTitle = lock.withLock { localItems[itemID]?.title }
        let generation = chunkTransfers.client.connection
        sendLocalItem(itemID, direction: .macToPhone) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.isBulkSyncing,
                      self.chunkTransfers.client.isCurrent(generation) else { return }
                if error == nil {
                    self.bulkSyncCompletedCount += 1
                } else {
                    self.bulkSyncFailedCount += 1
                }
                self.sendNextBulkItem()
            }
        }
    }

    private func scheduleBulkDownloadTimeout(for sha256: String) {
        bulkOperationTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  isBulkSyncing,
                  bulkDownloadAwaitingSHA256 == sha256 else { return }
            bulkDownloadAwaitingSHA256 = nil
            bulkSyncFailedCount += 1
            bulkOperationTimeoutWorkItem = nil
            sendNextBulkItem()
        }
        bulkOperationTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: workItem)
    }

    private func completeBulkDownloadIfNeeded(
        _ announcement: DeviceSyncResourceAnnouncement,
        error: Error?
    ) {
        guard announcement.direction == .phoneToMac else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  isBulkSyncing,
                  bulkDownloadAwaitingSHA256 == announcement.item.sha256 else { return }
            bulkOperationTimeoutWorkItem?.cancel()
            bulkOperationTimeoutWorkItem = nil
            bulkDownloadAwaitingSHA256 = nil
            if error == nil {
                bulkSyncCompletedCount += 1
            } else {
                bulkSyncFailedCount += 1
            }
            sendNextBulkItem()
        }
    }

    private func sendManifestIfConnected() {
        guard !session.connectedPeers.isEmpty else { return }
        let values = lock.withLock {
            (Array(localItems.values), localOverlays, localPlaylistOverlays)
        }
        send(.manifest(DeviceSyncManifest(
            deviceName: peerID.displayName,
            generatedAt: .now,
            items: values.0.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending },
            overlays: values.1,
            playlistOverlays: values.2,
            supportsChunkTransfer: true
        )))
    }

    private func beginBrowsing() {
        discoveryRetryWorkItem?.cancel()
        if session.connectedPeers.isEmpty {
            connectionState = .searching
        }
        guard browserLifecycle.startIfNeeded(
            controllerIsStarted: isStarted,
            hasConnectedPeers: !session.connectedPeers.isEmpty
        ) else { return }
        browser.startBrowsingForPeers()
        scheduleDiscoveryRetry()
    }

    private func scheduleDiscoveryRetry() {
        discoveryRetryWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  isStarted,
                  session.connectedPeers.isEmpty,
                  discoveredPhones.isEmpty else { return }
            discoveryRetryWorkItem = nil
            // MCNearbyServiceBrowser keeps searching after it starts. Repeatedly
            // cancelling and restarting its underlying Bonjour browser can race
            // CoreFoundation's run-loop source teardown and crash in _BrowserCancel.
            guard !browserLifecycle.isBrowsing else { return }
            beginBrowsing()
        }
        discoveryRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: workItem)
    }

    private func send(_ message: DeviceSyncMessage) {
        guard !session.connectedPeers.isEmpty else { return }
        do {
            let data = try encoder.encode(message)
            try session.send(data, toPeers: session.connectedPeers, with: .reliable)
        } catch {
            publishFailure(error.localizedDescription)
        }
    }

    private func sendLocalItem(
        _ id: UUID,
        direction: DeviceSyncDirection,
        connection: UUID? = nil,
        completion: (@Sendable (Error?) -> Void)? = nil
    ) {
        let value = lock.withLock { () -> (DeviceSyncItem, URL)? in
            guard let item = localItems[id], let url = localURLs[id] else { return nil }
            return (item, url)
        }
        guard let (item, url) = value, !session.connectedPeers.isEmpty else {
            completion?(CocoaError(.fileNoSuchFile))
            return
        }

        if lock.withLock({ remoteSupportsChunkTransfer }) {
            chunkTransfers.client.submit(.outgoing(UUID(), item, url, direction, completion), connection: connection)
        } else {
            let generation = chunkTransfers.client.connection
            DispatchQueue.main.async { [weak self] in
                guard let self, self.chunkTransfers.client.isCurrent(generation) else { return }
                self.sendCompatibleResource(item, url: url, direction: direction, completion: completion)
            }
        }
    }

    /// Older iPhone releases understand resource announcements, but not chunk offers.
    private func sendCompatibleResource(_ item: DeviceSyncItem, url: URL,
                                        direction: DeviceSyncDirection,
                                        completion: (@Sendable (Error?) -> Void)?) {
        guard let peer = session.connectedPeers.first else {
            completion?(CocoaError(.fileNoSuchFile)); return
        }
        let id = UUID()
        let generation = chunkTransfers.client.connection
        resourceCommits[id] = ResourceCommit(item: item, generation: generation,
            requiresReceipt: lock.withLock { remoteSupportsResourceReceipts }, completion: completion)
        updateTransfer(.init(id: id, item: item, direction: direction, phase: .transferring))
        do {
            try session.send(encoder.encode(DeviceSyncMessage.resource(.init(
                transferID: id, direction: direction, item: item))), toPeers: [peer], with: .reliable)
        } catch {
            finishResourceCommit(id, error: error); return
        }
        Self.connectionLogger.notice("sync.transfer.transport resource")
        let progress = session.sendResource(at: url, withName: id.uuidString, toPeer: peer) { [weak self] error in
            // Enqueue cleanup after progress registration, even for immediate completion.
            DispatchQueue.main.async {
                guard let self else { return }
                self.removeProgress(for: id)
                guard self.chunkTransfers.client.isCurrent(generation) else { return }
                if let error { self.finishResourceCommit(id, error: error); return }
                guard var pending = self.resourceCommits[id] else { return }
                pending.gate.transportFinished = true
                self.resourceCommits[id] = pending
                if pending.gate.isComplete {
                    self.finishResourceCommit(id, error: nil)
                } else {
                    self.updateTransfer(id: id, phase: .verifying)
                    let timeout = DispatchWorkItem { [weak self] in
                        self?.finishResourceCommit(id, error: URLError(.timedOut))
                    }
                    self.resourceCommits[id]?.timeout = timeout
                    DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: timeout)
                }
            }
        }
        if let progress { observe(progress, transferID: id) }
        else { finishResourceCommit(id, error: URLError(.cannotConnectToHost)) }
    }

    private func finishResourceCommit(_ id: UUID, error: Error?) {
        guard let pending = resourceCommits.removeValue(forKey: id) else { return }
        pending.timeout?.cancel()
        removeProgress(for: id)
        _ = lock.withLock { terminalTransferActions.removeValue(forKey: id) }
        guard chunkTransfers.client.isCurrent(pending.generation) else { return }
        let cancelled = (error as NSError?)?.domain == NSCocoaErrorDomain
            && (error as NSError?)?.code == CocoaError.userCancelled.rawValue
        updateTransfer(id: id, phase: cancelled ? .cancelled : error.map { .failed($0.localizedDescription) } ?? .completed)
        pending.completion?(error)
    }

    private func receiveResourceCommits(_ manifest: DeviceSyncManifest) {
        for id in Array(resourceCommits.keys) {
            guard var pending = resourceCommits[id], chunkTransfers.client.isCurrent(pending.generation) else { continue }
            if pending.requiresReceipt {
                guard let receipt = manifest.resourceReceipts?.first(where: {
                    $0.transferID == id && $0.sha256 == pending.item.sha256
                }) else { continue }
                if let message = receipt.error {
                    finishResourceCommit(id, error: NSError(domain: "Ongaku.Sync.Receiver", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: message]))
                    continue
                }
            } else {
                // Old iPhone sends a fresh manifest only after verifying/importing the file.
                guard manifest.items.contains(where: { $0.sha256 == pending.item.sha256 }) else { continue }
            }
            pending.gate.receiverConfirmed = true
            resourceCommits[id] = pending
            if pending.gate.isComplete { finishResourceCommit(id, error: nil) }
        }
    }

    private func handle(_ message: DeviceSyncMessage, connection: UUID? = nil) {
        if let connection, !chunkTransfers.client.isCurrent(connection) { return }
        switch message {
        case .manifest(let manifest):
            lock.withLock {
                remoteSupportsChunkTransfer = manifest.supportsChunkTransfer == true
                remoteSupportsResourceReceipts = manifest.supportsResourceReceipts == true
            }
            DispatchQueue.main.async { [weak self] in
                if let connection, self?.chunkTransfers.client.isCurrent(connection) != true { return }
                self?.receiveResourceCommits(manifest)
                self?.remoteItems = manifest.items
                self?.remoteStorageInfo = manifest.storage
                self?.remoteOverlays = manifest.overlays ?? []
                self?.remotePlaylistOverlays = manifest.playlistOverlays ?? []
                if let overlays = manifest.overlays, !overlays.isEmpty {
                    self?.onReceivedOverlays?(overlays)
                }
            }
        case .requestItem(let id):
            sendLocalItem(id, direction: .macToPhone, connection: connection)
        case .resource(let announcement):
            guard Self.canReceive(announcement.item) else {
                lock.withLock {
                    terminalTransferActions[announcement.transferID] = .insufficientStorage
                }
                updateTransfer(DeviceTransferState(
                    id: announcement.transferID,
                    item: announcement.item,
                    direction: announcement.direction,
                    phase: .insufficientStorage
                ))
                send(.transferControl(.init(
                    transferID: announcement.transferID,
                    action: .insufficientStorage
                )))
                return
            }
            lock.withLock { pendingResources[announcement.transferID] = announcement }
            updateTransfer(DeviceTransferState(
                id: announcement.transferID,
                item: announcement.item,
                direction: announcement.direction,
                phase: .transferring
            ))
        case .transferControl(let control):
            applyTransferControl(control, notifyPeer: false, connection: connection)
        case .chunkOffer(let descriptor):
            chunkTransfers.client.submit(.offer(descriptor), connection: connection)
        case .chunkRequest(let request):
            chunkTransfers.client.submit(.request(request), connection: connection)
        case .chunkPayload(let payload):
            chunkTransfers.client.submit(.payload(payload), connection: connection)
        case .chunkCompletion(let completion):
            chunkTransfers.client.submit(.completion(completion), connection: connection)
        case .overlayReceipt(let receipt):
            DispatchQueue.main.async { [weak self] in
                self?.latestOverlayReceipt = receipt
            }
        case .error(let message):
            publishFailure(message)
        }
    }

    private func finishReceivedResource(name: String, temporaryURL: URL?, error: Error?) {
        guard let transferID = UUID(uuidString: name) else { return }
        guard let announcement = lock.withLock({ pendingResources.removeValue(forKey: transferID) }) else {
            _ = lock.withLock { terminalTransferActions.removeValue(forKey: transferID) }
            removeProgress(for: transferID)
            return
        }
        if let terminalAction = lock.withLock({ terminalTransferActions.removeValue(forKey: transferID) }) {
            updateTransfer(
                id: transferID,
                phase: terminalAction == .insufficientStorage ? .insufficientStorage : .cancelled
            )
            removeProgress(for: transferID)
            return
        }
        if let error {
            updateTransfer(id: transferID, phase: .failed(error.localizedDescription))
            removeProgress(for: transferID)
            completeBulkDownloadIfNeeded(announcement, error: error)
            return
        }
        guard let temporaryURL else {
            let error = CocoaError(.fileNoSuchFile)
            updateTransfer(id: transferID, phase: .failed(error.localizedDescription))
            removeProgress(for: transferID)
            completeBulkDownloadIfNeeded(announcement, error: error)
            return
        }

        updateTransfer(id: transferID, phase: .verifying)
        do {
            guard try DeviceSyncFileIntegrity.verified(temporaryURL, matches: announcement.item) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let incomingDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("OngakuIncoming", isDirectory: true)
            try FileManager.default.createDirectory(
                at: incomingDirectory,
                withIntermediateDirectories: true
            )
            let safeFileName = URL(fileURLWithPath: announcement.item.fileName).lastPathComponent
            let destination = incomingDirectory.appendingPathComponent(
                "\(transferID.uuidString)-\(safeFileName)"
            )
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: temporaryURL, to: destination)
            updateTransfer(id: transferID, phase: .completed)
            updateTransferProgress(id: transferID, fraction: 1, completedBytes: announcement.item.fileSize)
            removeProgress(for: transferID)
            DispatchQueue.main.async { [weak self] in
                self?.onVerifiedIncomingFile?(destination, announcement.item)
            }
            completeBulkDownloadIfNeeded(announcement, error: nil)
        } catch {
            updateTransfer(id: transferID, phase: .failed(error.localizedDescription))
            removeProgress(for: transferID)
            completeBulkDownloadIfNeeded(announcement, error: error)
            send(.error(error.localizedDescription))
        }
    }

    private func updateTransfer(_ state: DeviceTransferState) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            transferProjectionIndex.apply(state, to: &transfers)
        }
    }

    private func updateTransfer(id: UUID, phase: DeviceTransferState.Phase) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let index = transferProjectionIndex.index(of: id, in: transfers) else { return }
            transfers[index].phase = phase
        }
    }

    private func updateTransferProgress(id: UUID, fraction: Double, completedBytes: Int64) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let index = transferProjectionIndex.index(of: id, in: transfers) else { return }
            var updated = transfers[index]
            updated.updateProgress(fraction: fraction, completedBytes: completedBytes)
            guard transfers[index].fractionCompleted != updated.fractionCompleted
                    || transfers[index].bytesTransferred != updated.bytesTransferred else { return }
            transfers[index] = updated
        }
    }

    private func observe(_ progress: Progress, transferID: UUID) {
        let observation = progress.observe(\.fractionCompleted, options: [.initial, .new]) { [weak self] value, _ in
            self?.updateTransferProgress(
                id: transferID,
                fraction: value.fractionCompleted,
                completedBytes: value.completedUnitCount
            )
        }
        lock.withLock {
            transferProgresses[transferID] = progress
            transferObservations[transferID] = observation
        }
    }

    private func removeProgress(for transferID: UUID) {
        lock.withLock {
            transferObservations.removeValue(forKey: transferID)?.invalidate()
            transferProgresses.removeValue(forKey: transferID)
        }
    }

    private func applyTransferControl(_ control: DeviceTransferControl, notifyPeer: Bool, connection: UUID? = nil) {
        chunkTransfers.client.submit(.control(control, notifyPeer: notifyPeer), connection: connection)
        if control.action == .cancel || control.action == .insufficientStorage {
            DispatchQueue.main.async { [weak self] in
                self?.finishResourceCommit(control.transferID, error: CocoaError(
                    control.action == .cancel ? .userCancelled : .fileWriteOutOfSpace))
            }
        }
        let value = lock.withLock {
            (transferProgresses[control.transferID], pendingResources[control.transferID] != nil)
        }
        guard value.0 != nil || value.1 else { return }
        switch control.action {
        case .pause:
            value.0?.pause(); updateTransfer(id: control.transferID, phase: .paused)
        case .resume:
            value.0?.resume(); updateTransfer(id: control.transferID, phase: .transferring)
        case .cancel, .insufficientStorage:
            lock.withLock { terminalTransferActions[control.transferID] = control.action }
            value.0?.cancel(); removeProgress(for: control.transferID)
            updateTransfer(id: control.transferID, phase: control.action == .cancel ? .cancelled : .insufficientStorage)
        }
        if notifyPeer && lock.withLock({ remoteSupportsChunkTransfer }) { send(.transferControl(control)) }
    }

    private func interruptActiveTransfers(resetChunkLink: Bool = true) {
        if resetChunkLink { chunkTransfers.client.disconnect() }
        let ids = lock.withLock { Set(pendingResources.keys).union(transferProgresses.keys) }
        lock.withLock { Array(transferProgresses.values) }.forEach { $0.cancel() }
        lock.withLock {
            transferObservations.values.forEach { $0.invalidate() }
            transferObservations.removeAll(); transferProgresses.removeAll()
            pendingResources.removeAll(); terminalTransferActions.removeAll()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let waiting = Set(self.resourceCommits.keys)
            self.resourceCommits.values.forEach { $0.timeout?.cancel() }
            self.resourceCommits.removeAll()
            for index in transfers.indices where ids.union(waiting).contains(transfers[index].id) && transfers[index].isActive {
                transfers[index].phase = .interrupted
            }
        }
    }

    private static func canReceive(_ item: DeviceSyncItem) -> Bool {
        canReceive(byteCount: item.fileSize)
    }

    private static func canReceive(byteCount: Int64) -> Bool {
        let temporary = FileManager.default.temporaryDirectory
        guard let values = try? temporary.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]) else { return true }
        let available = values.volumeAvailableCapacityForImportantUsage
            ?? values.volumeAvailableCapacity.map(Int64.init)
        guard let available else { return true }
        return DeviceTransferCapacity.canReceive(fileSize: byteCount, availableBytes: available)
    }

    private static var checkpointDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("Ongaku", isDirectory: true)
            .appendingPathComponent("TransferCheckpoints", isDirectory: true)
    }

    private func refreshResumableTransfers(removingStale: Bool = false) {
        chunkTransfers.client.submit(.refresh(removingStale: removingStale))
    }

    // Internal so end-to-end audits can seed existing history through this same
    // reducer; the worker task and UI both retain MainActor ownership.
    @MainActor func applyChunkEvent(_ event: DeviceChunkTransferWorker.Event) {
        switch event {
        case .state(let connection, let state):
            guard chunkTransfers.client.isCurrent(connection) else { return }
            transferProjectionIndex.apply(state, to: &transfers)
            if state.direction == .phoneToMac {
                let error: Error?
                switch state.phase {
                case .failed(let message): error = NSError(domain: "Ongaku.ChunkTransfer", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
                case .cancelled: error = CocoaError(.userCancelled)
                case .insufficientStorage: error = CocoaError(.fileWriteOutOfSpace)
                case .interrupted: error = URLError(.networkConnectionLost)
                default: return
                }
                completeBulkDownloadIfNeeded(.init(transferID: state.id, direction: state.direction, item: state.item), error: error)
            }
        case .checkpoints(let values): resumableTransfers = values
        case .committed(let descriptor, let url, let snapshot):
            onVerifiedIncomingFile?(url, descriptor.item)
            completeBulkDownloadIfNeeded(.init(transferID: descriptor.transferID,
                direction: descriptor.direction, item: descriptor.item), error: nil)
            _ = snapshot
        case .storageFailure(let message): publishFailure(message)
        case .stopped: break
        case .barrier(let done): done()
        }
    }

    private func publishFailure(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.connectionState = .failed(message)
        }
    }
}

extension PhoneSyncController: MCNearbyServiceBrowserDelegate {
    func browser(
        _ browser: MCNearbyServiceBrowser,
        foundPeer peerID: MCPeerID,
        withDiscoveryInfo info: [String: String]?
    ) {
        Task { @MainActor [weak self] in
            guard let self, browser === self.browser, isStarted, browserLifecycle.isBrowsing else { return }
            let id = peerID.displayName
            let replaced = lock.withLock {
                peersByID.updateValue(peerID, forKey: id).map { $0 != peerID } ?? false
            }
            if replaced { automaticInvitationCooldowns.removeValue(forKey: id) }
            Self.connectionLogger.notice("sync.discovery.found endpointReplaced=\(replaced, privacy: .public)")
            let phone = DiscoveredPhone(
                id: id,
                name: peerID.displayName,
                pairingCode: info?["code"] ?? "------"
            )
            discoveryRetryWorkItem?.cancel()
            discoveryRetryWorkItem = nil
            if let index = discoveredPhones.firstIndex(where: { $0.id == id }) {
                discoveredPhones[index] = phone
            } else {
                discoveredPhones.append(phone)
            }
            // A single discovery burst can report two endpoints with the same name.
            // Resolve the current endpoint before using it for the first invitation.
            try? await Task.sleep(for: .milliseconds(750))
            guard isStarted, browserLifecycle.isBrowsing, browser === self.browser,
                  lock.withLock({ peersByID[id] == peerID }),
                  session.connectedPeers.isEmpty else { return }
            if case .connecting = connectionState { return }
            if reconnectRequests.consume(info?["reconnectRequest"], peer: id) {
                invite(phone, automatically: false)
                return
            }
            attemptAutomaticConnection(to: phone)
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        Task { @MainActor [weak self] in
            guard let self, browser === self.browser, isStarted, browserLifecycle.isBrowsing else { return }
            let id = peerID.displayName
            let removed = lock.withLock {
                guard peersByID[id] == peerID else { return false }
                peersByID.removeValue(forKey: id)
                return true
            }
            Self.connectionLogger.notice("sync.discovery.lost activeEndpoint=\(removed, privacy: .public)")
            guard removed else { return }
            automaticInvitationCooldowns.removeValue(forKey: id)
            discoveredPhones.removeAll { $0.id == id }
            if discoveredPhones.isEmpty, isStarted {
                scheduleDiscoveryRetry()
            }
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            browserLifecycle.markStartFailed()
            guard isStarted else { return }
            connectionState = .failed(error.localizedDescription)
            scheduleDiscoveryRetry()
        }
    }
}

extension PhoneSyncController: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        if state == .notConnected {
            lock.withLock { remoteSupportsChunkTransfer = false; remoteSupportsResourceReceipts = false }
            chunkTransfers.client.disconnect()
        }
        let connection = chunkTransfers.client.connection
        Task { @MainActor [weak self] in
            guard let self, chunkTransfers.client.isCurrent(connection) else { return }
            let name = peerID.displayName
            Self.connectionLogger.notice("sync.session.state state=\(state.rawValue, privacy: .public) connectedPeers=\(session.connectedPeers.count, privacy: .public)")
            switch state {
            case .notConnected:
                guard !session.connectedPeers.contains(peerID) else { return }
                interruptActiveTransfers(resetChunkLink: false)
                connectionAttemptTimeoutWorkItem?.cancel()
                connectionAttemptTimeoutWorkItem = nil
                connectionState = isStarted ? .searching : .disconnected
                clearRemoteManifest()
                resetBulkSync()
                if isStarted { scheduleDiscoveryRetry() }
            case .connecting:
                connectionState = .connecting(name)
            case .connected:
                guard session.connectedPeers.contains(peerID) else { return }
                connectionAttemptTimeoutWorkItem?.cancel()
                connectionAttemptTimeoutWorkItem = nil
                discoveryRetryWorkItem?.cancel()
                discoveryRetryWorkItem = nil
                connectionState = .connected(name)
                sendManifestIfConnected()
            @unknown default:
                connectionState = .failed("Unknown connection state")
            }
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        let connection = chunkTransfers.client.connection
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                handle(try decoder.decode(DeviceSyncMessage.self, from: data), connection: connection)
            } catch {
                publishFailure(error.localizedDescription)
            }
        }
    }

    func session(
        _ session: MCSession,
        didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        with progress: Progress
    ) {
        Task { @MainActor [weak self] in
            guard let self, let transferID = UUID(uuidString: resourceName) else { return }
            if lock.withLock({ terminalTransferActions[transferID] }) != nil {
                progress.cancel()
                return
            }
            observe(progress, transferID: transferID)
        }
    }

    func session(
        _ session: MCSession,
        didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        at localURL: URL?,
        withError error: Error?
    ) {
        Task { @MainActor [weak self] in
            self?.finishReceivedResource(name: resourceName, temporaryURL: localURL, error: error)
        }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
