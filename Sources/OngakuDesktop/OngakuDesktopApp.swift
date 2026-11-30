import AppKit
import AVFoundation
import SwiftUI
#if !APP_STORE
import Sparkle
#endif

struct AppStoreRelease: Decodable, Equatable, Identifiable {
    let version: String
    let trackViewUrl: URL
    let bundleId: String

    var id: String { version }
}

struct AppStoreLookupResponse: Decodable {
    let results: [AppStoreRelease]
}

enum AppVersionComparison {
    static func isNewer(_ candidate: String, than installed: String) -> Bool {
        candidate.compare(installed, options: .numeric) == .orderedDescending
    }
}

/// An explicit, temporary-library launch mode used by the Release UI qualification.
/// It accepts only descendants of the process or UI test runner temporary directory,
/// so an accidental launch argument can never redirect or overwrite a user's library.
struct LibraryQualificationConfiguration: Sendable {
    static let rootArgument = "--ongaku-qualification-root"
    static let prepareArgument = "--ongaku-qualification-prepare"

    let rootURL: URL
    let preparationTrackCount: Int?
    var exercisesRecovery = false
    var preparesSyncAudio = false

    static var current: Self? {
        parse(arguments: ProcessInfo.processInfo.arguments)
    }

    static var isEnabled: Bool { current != nil }

    static func parse(arguments: [String]) -> Self? {
        guard let rootIndex = arguments.firstIndex(of: rootArgument),
              arguments.indices.contains(rootIndex + 1) else { return nil }

        let rootURL = URL(fileURLWithPath: arguments[rootIndex + 1], isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL
        let temporaryRoots = [
            FileManager.default.temporaryDirectory,
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Containers/com.ongaku.desktop.uitests.xctrunner/Data/tmp", isDirectory: true
            ),
        ].map { $0.resolvingSymlinksInPath().standardizedFileURL }
        guard temporaryRoots.contains(where: { rootURL.path.hasPrefix($0.path + "/") }) else { return nil }

        var trackCount: Int?
        if let prepareIndex = arguments.firstIndex(of: prepareArgument),
           arguments.indices.contains(prepareIndex + 1),
           let requestedCount = Int(arguments[prepareIndex + 1]),
           (1...100_000).contains(requestedCount) {
            trackCount = requestedCount
        }
        return Self(rootURL: rootURL, preparationTrackCount: trackCount,
                    exercisesRecovery: arguments.contains("--ongaku-qualification-recovery"),
                    preparesSyncAudio: arguments.contains("--ongaku-qualification-sync-audio"))
    }
}

enum LibraryQualificationFixture {
    static func prepare(_ configuration: LibraryQualificationConfiguration) async throws {
        guard let trackCount = configuration.preparationTrackCount else { return }
        let tracksPerAlbum = 10
        let tracksPerArtist = 20
        let artistCount = max(1, (trackCount + tracksPerArtist - 1) / tracksPerArtist)
        let albumCount = max(1, (trackCount + tracksPerAlbum - 1) / tracksPerAlbum)
        let artistIDs = (0..<artistCount).map { stableUUID(namespace: 0x2000_0000, value: $0) }
        let albumIDs = (0..<albumCount).map { stableUUID(namespace: 0x3000_0000, value: $0) }
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var tracks = (0..<trackCount).map { index in
            let artistIndex = index / tracksPerArtist
            let albumIndex = index / tracksPerAlbum
            let titlePrefix = switch index % 3 {
            case 0: "Track"
            case 1: "楽曲"
            default: "曲目"
            }
            return Track(
                id: stableUUID(namespace: 0x1000_0000, value: index),
                title: "\(titlePrefix) \(padded(index, width: 6))",
                artist: "Artist \(padded(artistIndex, width: 4))",
                album: "Album \(padded(albumIndex, width: 5))",
                duration: TimeInterval(120 + index % 300),
                fileSize: Int64(3_000_000 + index % 12_000_000),
                managedPath: configuration.rootURL
                    .appendingPathComponent("Media/Track \(padded(index, width: 6)).m4a").path,
                sha256: String(format: "%064llx", UInt64(index + 1)),
                addedAt: baseDate.addingTimeInterval(TimeInterval(index)),
                lastVerifiedAt: baseDate,
                health: .verified,
                artistID: artistIDs[artistIndex],
                albumID: albumIDs[albumIndex]
            )
        }
        if configuration.preparesSyncAudio {
            tracks[0] = try makeSyncTrack(in: configuration.rootURL)
        }
        let document = LibraryDocument(
            updatedAt: baseDate,
            tracks: tracks,
            libraryID: stableUUID(namespace: 0x4000_0000, value: 0),
            createdAt: baseDate
        )
        let repository = LibraryRepository(
            rootURL: configuration.rootURL,
            mediaURL: configuration.rootURL.appendingPathComponent("Media", isDirectory: true)
        )
        try await repository.save(document: document)
    }

    private static func makeSyncTrack(in rootURL: URL) throws -> Track {
        let media = rootURL.appendingPathComponent("Media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let url = media.appendingPathComponent("Ongaku Sync QA.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let frames: AVAudioFrameCount = 48_000 * 30
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        if let channel = buffer.floatChannelData?[0] {
            for frame in 0..<Int(frames) {
                let edge = min(frame, Int(frames) - 1 - frame)
                let envelope = min(1.0, Double(edge) / 480.0)
                channel[frame] = Float(0.05 * envelope * sin(Double(frame) * 2 * .pi * 440 / 48_000))
            }
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return Track(id: stableUUID(namespace: 0x5000_0000, value: 0),
                     title: "Ongaku Sync QA", artist: "Ongaku", album: "Sync QA",
                     duration: 30, fileSize: Int64(size), managedPath: url.path,
                     sha256: try DeviceSyncFileIntegrity.sha256(of: url),
                     addedAt: .now, lastVerifiedAt: .now, health: .verified)
    }

    private static func stableUUID(namespace: UInt32, value: Int) -> UUID {
        UUID(uuidString: String(
            format: "%08X-0000-4000-8000-%012llX",
            namespace,
            UInt64(value)
        ))!
    }

    private static func padded(_ value: Int, width: Int) -> String {
        String(format: "%0*d", width, value)
    }
}

@MainActor
final class AppStoreUpdateChecker: ObservableObject {
    nonisolated static let appID = "6807717764"
    nonisolated static let bundleID = "com.ongaku.desktop"

    @Published var availableRelease: AppStoreRelease?
    private var hasChecked = false

    func checkIfNeeded(
        installedVersion: String = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "0"
    ) async {
        guard !hasChecked else { return }
        hasChecked = true

        var components = URLComponents(string: "https://itunes.apple.com/lookup")!
        components.queryItems = [
            URLQueryItem(name: "id", value: Self.appID),
            URLQueryItem(name: "country", value: "jp")
        ]
        guard let url = components.url else { return }

        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let release = try JSONDecoder().decode(
                    AppStoreLookupResponse.self,
                    from: data
                  ).results.first(where: { $0.bundleId == Self.bundleID }),
                  AppVersionComparison.isNewer(release.version, than: installedVersion) else {
                return
            }
            availableRelease = release
        } catch {
            // An update check must never delay launch or surface a network error.
        }
    }

    func dismiss() {
        availableRelease = nil
    }
}

#if !APP_STORE
@MainActor
final class SoftwareUpdateController: ObservableObject {
    let updaterController: SPUStandardUpdaterController

    init() {
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    func checkForUpdates() {
        updaterController.checkForUpdates(nil)
    }
}
#endif

/// Launch the replacement before exiting, so a Launch Services failure never
/// leaves the user with a closed app. Only successful recovery calls this owner.
@MainActor
final class LibraryRecoveryRelauncher: ObservableObject {
    @Published private(set) var isRelaunching = false
    @Published var errorMessage: String?
    private let launch: () async throws -> Void
    private let terminate: () -> Void

    init(launch: (() async throws -> Void)? = nil, terminate: (() -> Void)? = nil) {
        self.launch = launch ?? {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.activates = true
            // Keep isolated qualification launches isolated; never repeat the
            // fixture preparation or forward arbitrary startup arguments.
            if let qualification = LibraryQualificationConfiguration.current {
                configuration.arguments = [LibraryQualificationConfiguration.rootArgument,
                                           qualification.rootURL.path]
                if qualification.exercisesRecovery {
                    configuration.arguments.append("--ongaku-qualification-recovery")
                }
            }
            let replacement = try await NSWorkspace.shared.openApplication(
                at: Bundle.main.bundleURL, configuration: configuration
            )
            guard replacement.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  !replacement.isTerminated else {
                throw NSError(domain: "OngakuRelaunch", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: L10n.text("storage.migration.restartFailed.message"),
                ])
            }
        }
        self.terminate = terminate ?? { NSApplication.shared.terminate(nil) }
    }

    func restart() async {
        guard !isRelaunching else { return }
        isRelaunching = true
        errorMessage = nil
        do {
            try await launch()
            terminate()
            // Keep the gate closed until termination; repeated requests must
            // not create multiple replacement processes.
        } catch {
            isRelaunching = false
            errorMessage = error.localizedDescription
        }
    }
}

@main
struct OngakuDesktopApp: App {
    private let qualificationConfiguration: LibraryQualificationConfiguration?
    @State private var isRecoveringMigration = false
    @State private var migrationRecoveryError: String?
    @State private var migrationRecoverySelection: URL?
    @StateObject private var migrationRelauncher = LibraryRecoveryRelauncher()
    @StateObject private var storage: LibraryStorageSettings
    @StateObject private var libraryProfiles: LibraryProfileSettings
    @StateObject private var library: LibraryStore
    @StateObject private var language: AppLanguageSettings
    @StateObject private var appearance: AppAppearanceSettings
    @StateObject private var meterSettings: PlayerMeterSettings
    @StateObject private var trackTableSettings: TrackTableSettings
    @StateObject private var socialPrivacy: SocialPrivacySettings
    @StateObject private var artworkPrivacy: ArtworkPrivacySettings
    @StateObject private var windowPresentation = WindowPresentationController()
    @StateObject private var player: PlaybackController
    @StateObject private var appleMusicPlayback: AppleMusicPlaybackController
    @StateObject private var appleMusicStore: AppleMusicStoreController
    @StateObject private var systemNowPlaying: SystemNowPlayingController
    @StateObject private var phoneSync = PhoneSyncController()
    @StateObject private var appStoreUpdateChecker = AppStoreUpdateChecker()
#if !APP_STORE
    @StateObject private var softwareUpdater = SoftwareUpdateController()
#endif

    init() {
        NSWindow.allowsAutomaticWindowTabbing = false
        let qualificationConfiguration = LibraryQualificationConfiguration.current
        self.qualificationConfiguration = qualificationConfiguration
        let storageDefaults = qualificationConfiguration.flatMap {
            UserDefaults(suiteName: "Ongaku.Qualification." + $0.rootURL.lastPathComponent)
        } ?? .standard
        let storage = LibraryStorageSettings(
            defaults: storageDefaults,
            freshMusicDirectoryURL: qualificationConfiguration?.rootURL.appendingPathComponent("Media")
        )
        _storage = StateObject(wrappedValue: storage)
        let libraryProfiles = LibraryProfileSettings(
            defaultMediaURL: storage.mediaDirectoryURL, defaults: storageDefaults,
            applicationSupportURL: qualificationConfiguration?.rootURL.appendingPathComponent("Support")
        )
        if qualificationConfiguration == nil || qualificationConfiguration?.exercisesRecovery == true {
            storage.activateProfileMediaDirectory(libraryProfiles.activeProfile.mediaURL)
        }
        _libraryProfiles = StateObject(wrappedValue: libraryProfiles)
        _language = StateObject(wrappedValue: AppLanguageSettings(defaults: storageDefaults))
        _appearance = StateObject(wrappedValue: AppAppearanceSettings(defaults: storageDefaults))
        _meterSettings = StateObject(wrappedValue: PlayerMeterSettings())
        _trackTableSettings = StateObject(wrappedValue: TrackTableSettings(defaults: storageDefaults))
        _socialPrivacy = StateObject(wrappedValue: SocialPrivacySettings())
        _artworkPrivacy = StateObject(wrappedValue: ArtworkPrivacySettings())
        let player = PlaybackController()
        let appleMusicPlayback = AppleMusicPlaybackController()
        player.setExternalPlaybackStopHandler { [weak appleMusicPlayback] in
            appleMusicPlayback?.stopForLocalPlayback()
        }
        _player = StateObject(wrappedValue: player)
        _appleMusicPlayback = StateObject(wrappedValue: appleMusicPlayback)
        _appleMusicStore = StateObject(wrappedValue: AppleMusicStoreController())
        _systemNowPlaying = StateObject(
            wrappedValue: SystemNowPlayingController(
                player: player,
                appleMusicPlayback: appleMusicPlayback
            )
        )
        let repository: LibraryRepository
        if let qualificationConfiguration, !qualificationConfiguration.exercisesRecovery {
            repository = LibraryRepository(
                rootURL: qualificationConfiguration.rootURL,
                mediaURL: qualificationConfiguration.rootURL
                    .appendingPathComponent("Media", isDirectory: true)
            )
        } else {
            repository = LibraryRepository(
                rootURL: PortableLibraryStorage(mediaURL: libraryProfiles.activeProfile.mediaURL).rootURL,
                mediaURL: libraryProfiles.activeProfile.mediaURL
            )
        }
        _library = StateObject(wrappedValue: LibraryStore(repository: repository))
    }

    @MainActor
    private func recoverLibraryMigration() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = libraryProfiles.activeProfile.mediaURL
        panel.message = L10n.text("storage.migration.sameFolder")
        guard panel.runModal() == .OK, let initialSelection = panel.url else { return }
        var authorizedSelection = initialSelection
        if initialSelection.lastPathComponent == PortableLibraryStorage.directoryName {
            // A sandbox grant for the catalog does not grant access to sibling audio files.
            let media = initialSelection.deletingLastPathComponent().standardizedFileURL
            let authorization = NSOpenPanel()
            authorization.canChooseFiles = false
            authorization.canChooseDirectories = true
            authorization.allowsMultipleSelection = false
            authorization.directoryURL = media
            authorization.message = L10n.text("storage.migration.authorizeMediaFolder")
            guard authorization.runModal() == .OK, let granted = authorization.url,
                  granted.standardizedFileURL == media else {
                migrationRecoveryError = L10n.text("storage.migration.authorizeMediaFolder")
                migrationRecoverySelection = initialSelection
                return
            }
            authorizedSelection = granted
        }
        let selected = authorizedSelection
        isRecoveringMigration = true
        migrationRecoveryError = nil
        migrationRecoverySelection = selected
        Task { @MainActor in
            defer { isRecoveringMigration = false }
            do {
                let didAccess = selected.startAccessingSecurityScopedResource()
                defer { if didAccess { selected.stopAccessingSecurityScopedResource() } }
                let expectedMedia = libraryProfiles.activeProfile.mediaURL
                let expectedCatalog = libraryProfiles.activeProfile.catalogURL
                let expectedLibraryID = libraryProfiles.recoveryLibraryID
                let discovered = try await Task.detached {
                    try LibraryMigrationRecovery.existingMediaCandidates(in: selected)
                }.value
                if discovered.count > 1 {
                    let picker = NSAlert()
                    picker.messageText = L10n.text("storage.migration.chooseExisting.title")
                    picker.informativeText = L10n.text("storage.migration.chooseExisting.message")
                    let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 520, height: 26))
                    menu.addItems(withTitles: discovered.map(\.path))
                    picker.accessoryView = menu
                    picker.addButton(withTitle: L10n.text("common.cancel"))
                    picker.addButton(withTitle: L10n.text("storage.migration.otherLibrary.open"))
                    guard picker.runModal() == .alertSecondButtonReturn,
                          discovered.indices.contains(menu.indexOfSelectedItem) else { return }
                    let chosen = discovered[menu.indexOfSelectedItem]
                    let catalog = PortableLibraryStorage(mediaURL: chosen).rootURL
                    let reader = LibraryRepository(rootURL: catalog, mediaURL: chosen)
                    let document = try await reader.readExternalLibraryDocument(
                        at: catalog.appendingPathComponent("library-v1.json")
                    )
                    let matches = expectedLibraryID.flatMap(UUID.init(uuidString:)) == document.libraryID
                    let confirmation = NSAlert()
                    confirmation.messageText = L10n.text("storage.migration.confirmExisting.title")
                    confirmation.informativeText = L10n.format(
                        "storage.migration.confirmExisting.message", document.tracks.count
                    ) + "\n\n" + chosen.path
                    confirmation.addButton(withTitle: L10n.text("common.cancel"))
                    confirmation.addButton(withTitle: L10n.text("storage.migration.otherLibrary.open"))
                    guard confirmation.runModal() == .alertSecondButtonReturn else { return }
                    try storage.authorizeMigrationAccess(selecting: selected, mediaURL: chosen) {
                        if matches { try libraryProfiles.repairMigration(at: chosen) }
                        else { try libraryProfiles.openExistingLibraryAfterRecoveryConfirmation(at: chosen) }
                    }
                    storage.activateProfileMediaDirectory(chosen)
                    await migrationRelauncher.restart()
                    return
                }
                let destination: URL
                do {
                    destination = try await Task.detached {
                        try LibraryMigrationRecovery.findMediaDirectory(
                            in: selected, expectedMedia: expectedMedia, expectedCatalog: expectedCatalog,
                            expectedLibraryID: expectedLibraryID
                        )
                    }.value
                } catch {
                    let originalError = error
                    let nsError = error as NSError
                    let alternative = nsError.domain == "OngakuMigration" && [3, 7].contains(nsError.code)
                        ? discovered.first : nil
                    if let other = alternative {
                        let catalog = PortableLibraryStorage(mediaURL: other).rootURL
                        let reader = LibraryRepository(rootURL: catalog, mediaURL: other)
                        let document = try await reader.readExternalLibraryDocument(
                            at: catalog.appendingPathComponent("library-v1.json")
                        )
                        let confirmation = NSAlert()
                        confirmation.messageText = L10n.text("storage.migration.otherLibrary.title")
                        confirmation.informativeText = L10n.format(
                            "storage.migration.otherLibrary.message", document.tracks.count
                        ) + "\n\n" + other.path
                        confirmation.addButton(withTitle: L10n.text("common.cancel"))
                        confirmation.addButton(withTitle: L10n.text("storage.migration.otherLibrary.open"))
                        guard confirmation.runModal() == .alertSecondButtonReturn else { return }
                        try storage.authorizeMigrationAccess(selecting: selected, mediaURL: other) {
                            try libraryProfiles.openExistingLibraryAfterRecoveryConfirmation(at: other)
                        }
                        storage.activateProfileMediaDirectory(other)
                        await migrationRelauncher.restart()
                        return
                    }
                    guard LibraryMigrationRecovery.canOfferCreation(after: originalError) else { throw originalError }
                    let confirmation = NSAlert()
                    confirmation.messageText = L10n.text("storage.migration.create.title")
                    confirmation.informativeText = L10n.text("storage.migration.create.message")
                        + "\n\n" + selected.path
                    confirmation.addButton(withTitle: L10n.text("common.cancel"))
                    confirmation.addButton(withTitle: L10n.text("common.create"))
                    guard confirmation.runModal() == .alertSecondButtonReturn else { return }
                    try storage.authorizeMigrationAccess(selecting: selected, mediaURL: selected) {
                        try libraryProfiles.createLibraryAtSelectedFolderAfterConfirmation(selected)
                    }
                    storage.activateProfileMediaDirectory(selected)
                    let catalog = PortableLibraryStorage(mediaURL: selected).rootURL
                    let importer = LibraryStore(repository: LibraryRepository(rootURL: catalog, mediaURL: selected))
                    await importer.load()
                    let summary = await importer.registerMediaFolderInPlace(selected)
                    if case .failed(let message) = importer.activity {
                        let warning = NSAlert()
                        warning.messageText = L10n.text("storage.migration.registrationWarning")
                        warning.informativeText = message + "\n\n" + L10n.format(
                            "settings.storage.folderRegistrationResult", summary.discovered,
                            summary.imported, summary.relinked, summary.issues
                        )
                        warning.addButton(withTitle: L10n.text("common.ok"))
                        warning.runModal()
                    }
                    await migrationRelauncher.restart()
                    return
                }
                try storage.authorizeMigrationAccess(selecting: selected, mediaURL: destination) {
                    try libraryProfiles.repairMigration(at: destination)
                }
                storage.activateProfileMediaDirectory(destination)
                await migrationRelauncher.restart()
            } catch {
                migrationRecoveryError = error.localizedDescription
            }
        }
    }

    var body: some Scene {
        Window("Ongaku", id: "main") {
            Group {
                if migrationRelauncher.isRelaunching {
                    ProgressView(L10n.text("storage.migration.restarting"))
                        .padding(.horizontal, 24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(AppTheme.canvas.ignoresSafeArea())
                } else if (qualificationConfiguration == nil || qualificationConfiguration?.exercisesRecovery == true),
                   let error = libraryProfiles.migrationError {
                    VStack(spacing: 16) {
                        Text(L10n.text("storage.migration.failed")).font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(error).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(libraryProfiles.activeProfile.mediaURL.path)
                            .font(.caption).textSelection(.enabled)
                        Button(L10n.text("storage.migration.retry")) {
                            recoverLibraryMigration()
                        }
                        .disabled(isRecoveringMigration)
                        if isRecoveringMigration {
                            ProgressView(L10n.text("storage.migration.checking"))
                        }
                        if let migrationRecoveryError {
                            if migrationRecoveryError != error {
                                Text(migrationRecoveryError).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let migrationRecoverySelection {
                                Text(L10n.format("storage.migration.searchedFolder", migrationRecoverySelection.path))
                                    .font(.caption).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 640)
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // The main window is transparent for the player's backdrop.
                    // Recovery must cover the entire window, including unused space.
                    .background(AppTheme.canvas.ignoresSafeArea())
                } else if windowPresentation.isMiniPlayer {
                    MiniPlayerView()
                } else {
                    ContentView()
                        .frame(minWidth: 1_160, minHeight: 620)
                }
            }
                .alert(L10n.text("storage.migration.recoveryFailed"), isPresented: Binding(
                    get: { migrationRecoveryError != nil && libraryProfiles.migrationError == nil },
                    set: { if !$0 { migrationRecoveryError = nil } }
                )) {
                    Button(L10n.text("common.ok"), role: .cancel) { migrationRecoveryError = nil }
                } message: {
                    Text(migrationRecoveryError ?? "")
                }
                .alert(L10n.text("storage.migration.restartFailed"), isPresented: Binding(
                    get: { migrationRelauncher.errorMessage != nil },
                    set: { if !$0 { migrationRelauncher.errorMessage = nil } }
                )) {
                    Button(L10n.text("storage.migration.restart")) {
                        Task { await migrationRelauncher.restart() }
                    }
                    Button(L10n.text("common.cancel"), role: .cancel) { migrationRelauncher.errorMessage = nil }
                } message: {
                    Text(L10n.text("storage.migration.restartFailed.message") + "\n\n"
                         + (migrationRelauncher.errorMessage ?? ""))
                }
                .background(WindowMiniaturizeBridge(controller: windowPresentation, barColor: AppTheme.windowBar))
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(appleMusicPlayback)
                .environmentObject(appleMusicStore)
                .environmentObject(storage)
                .environmentObject(libraryProfiles)
                .environmentObject(language)
                .environmentObject(appearance)
                .environmentObject(meterSettings)
                .environmentObject(trackTableSettings)
                .environmentObject(socialPrivacy)
                .environmentObject(artworkPrivacy)
                .environmentObject(phoneSync)
                .environment(\.locale, language.selectedLanguage.locale ?? .current)
                .preferredColorScheme(appearance.selectedAppearance.colorScheme)
                .id(language.selectedLanguage.rawValue)
                .task(id: libraryProfiles.migrationError == nil) {
                    guard !isRecoveringMigration, !migrationRelauncher.isRelaunching else { return }
                    if let qualificationConfiguration, !qualificationConfiguration.exercisesRecovery {
                        try? await LibraryQualificationFixture.prepare(qualificationConfiguration)
                        await library.load()
                        player.updateAudioFeatures(library.audioFeatures)
                        return
                    }
#if APP_STORE
                    await appStoreUpdateChecker.checkIfNeeded()
#endif
                    guard libraryProfiles.migrationError == nil else { return }
                    try? await ArtworkResolver.shared.configure(
                        libraryRootURL: libraryProfiles.activeProfile.catalogURL
                    )
                    let profile = libraryProfiles.activeProfile
                    if library.isUsingCatalog(at: profile.catalogURL) {
                        await library.load()
                    } else {
                        await library.switchLibrary(catalogURL: profile.catalogURL, mediaURL: profile.mediaURL)
                    }
                    await library.refreshFileAvailability(force: true)
                    phoneSync.updateLocalTracks(
                        library.tracks,
                        playbackEvents: library.playbackEvents,
                        playlists: library.playlists,
                        displayTags: library.syncedDisplayTags
                    )
                    if qualificationConfiguration == nil { phoneSync.start() }
                    player.updateAudioFeatures(library.audioFeatures)
                    player.restorePlaybackQueue(library.playbackQueue, tracks: library.tracks)
                }
                .onChange(of: library.contentRevision) {
                    guard qualificationConfiguration == nil else { return }
                    phoneSync.updateLocalTracks(
                        library.tracks,
                        playbackEvents: library.playbackEvents,
                        playlists: library.playlists,
                        displayTags: library.syncedDisplayTags
                    )
                    if !library.isSwitchingLibrary {
                        player.reconcilePlaybackQueue(with: library.tracks)
                    }
                }
                .onChange(of: library.audioFeatureRevision) {
                    player.updateAudioFeatures(library.audioFeatures)
                }
                .onChange(of: libraryProfiles.activeLibraryID) {
                    guard !isRecoveringMigration, !migrationRelauncher.isRelaunching else { return }
                    guard qualificationConfiguration == nil || qualificationConfiguration?.exercisesRecovery == true else { return }
                    let profile = libraryProfiles.activeProfile
                    storage.activateProfileMediaDirectory(profile.mediaURL)
                    guard !library.isUsingCatalog(at: profile.catalogURL) else { return }
                    Task {
                        try? await ArtworkResolver.shared.configure(
                            libraryRootURL: profile.catalogURL
                        )
                        await library.switchLibrary(
                            catalogURL: profile.catalogURL,
                            mediaURL: profile.mediaURL
                        )
                        await library.refreshFileAvailability(force: true)
                        player.restorePlaybackQueue(library.playbackQueue, tracks: library.tracks)
                    }
                }
                .onChange(of: libraryProfiles.activeLocationRevision) {
                    guard !isRecoveringMigration, !migrationRelauncher.isRelaunching else { return }
                    guard qualificationConfiguration == nil else { return }
                    let profile = libraryProfiles.activeProfile
                    guard !library.isUsingCatalog(at: profile.catalogURL) else { return }
                    storage.activateProfileMediaDirectory(profile.mediaURL)
                    Task {
                        try? await ArtworkResolver.shared.configure(
                            libraryRootURL: profile.catalogURL
                        )
                        await library.switchLibrary(
                            catalogURL: profile.catalogURL,
                            mediaURL: profile.mediaURL
                        )
                        await library.refreshFileAvailability(force: true)
                        player.restorePlaybackQueue(library.playbackQueue, tracks: library.tracks)
                    }
                }
                .onChange(of: player.queueState) {
                    library.schedulePlaybackQueueSave(player.queueState)
                }
                .onReceive(NotificationCenter.default.publisher(for: .requestLibraryRecovery)) { _ in
                    guard !isRecoveringMigration, !migrationRelauncher.isRelaunching else { return }
                    recoverLibraryMigration()
                }
                .onReceive(player.playbackEventPublisher) { event in
                    guard !library.isSwitchingLibrary,
                          library.tracks.contains(where: { $0.id == event.trackID }) else { return }
                    Task { await library.recordPlaybackEvent(event) }
                }
                .onReceive(player.missingTrackPublisher) { trackID in
                    Task { await library.handleMissingPlaybackFile(id: trackID) }
                }
                .onAppear {
                    systemNowPlaying.activate()
                }
#if APP_STORE
                .alert(
                    L10n.text("appStoreUpdate.title"),
                    isPresented: Binding(
                        get: { appStoreUpdateChecker.availableRelease != nil },
                        set: { if !$0 { appStoreUpdateChecker.dismiss() } }
                    ),
                    presenting: appStoreUpdateChecker.availableRelease
                ) { release in
                    Button(L10n.text("appStoreUpdate.update")) {
                        NSWorkspace.shared.open(release.trackViewUrl)
                        appStoreUpdateChecker.dismiss()
                    }
                    Button(L10n.text("appStoreUpdate.later"), role: .cancel) {
                        appStoreUpdateChecker.dismiss()
                    }
                } message: { release in
                    Text(L10n.format("appStoreUpdate.message", release.version))
                }
#endif
        }
        .commandsRemoved()
        .defaultSize(width: 1_320, height: 780)
        .windowResizability(.contentSize)
        .commands {
#if !APP_STORE
            CommandGroup(after: .appInfo) {
                Button(L10n.text("command.softwareUpdate")) {
                    softwareUpdater.checkForUpdates()
                }
            }
#endif

            CommandGroup(replacing: .newItem) {
                Button(L10n.text("command.import")) {
                    NotificationCenter.default.post(name: .requestImport, object: nil)
                }
                .keyboardShortcut("o", modifiers: .command)

#if !APP_STORE
                Button(L10n.text("command.importCD")) {
                    NotificationCenter.default.post(name: .requestCDImport, object: nil)
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
#endif

                Button(L10n.text("command.importURL")) {
                    NotificationCenter.default.post(name: .requestURLImport, object: nil)
                }
                .keyboardShortcut("o", modifiers: [.command, .option])

                Divider()

                Button(L10n.text("command.migrateLibrary")) {
                    NotificationCenter.default.post(name: .requestLibraryMigration, object: nil)
                }

                Button(L10n.text("command.migrateOngakuLibrary")) {
                    NotificationCenter.default.post(
                        name: .requestOngakuLibraryMigration,
                        object: nil
                    )
                }

                Button(L10n.text("command.migrateSharedFolder")) {
                    NotificationCenter.default.post(
                        name: .requestSharedFolderMigration,
                        object: nil
                    )
                }

                Divider()

                Button(L10n.text("command.organizeMedia")) {
                    NotificationCenter.default.post(
                        name: .requestMediaOrganization,
                        object: nil
                    )
                }
            }

            CommandGroup(replacing: .help) {
                Link(
                    L10n.text("command.onlineHelp"),
                    destination: URL(string: "https://github.com/matsushibadenki/Ongaku-desktop")!
                )
            }

            CommandMenu(L10n.text("command.library")) {
                Button(L10n.text("command.verify")) {
                    NotificationCenter.default.post(name: .requestVerification, object: nil)
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            }

            CommandMenu(L10n.text("command.store")) {
                Button(L10n.text("command.appleMusicStore")) {
                    NotificationCenter.default.post(name: .requestAppleMusicStore, object: nil)
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            }

            CommandMenu(L10n.text("command.playback")) {
                Picker(L10n.text("player.mode.title"), selection: $player.playbackMode) {
                    ForEach(PlaybackMode.allCases) { mode in
                        Label(L10n.text(mode.localizationKey), systemImage: mode.systemImage)
                            .tag(mode)
                    }
                }

                Divider()

                Toggle(L10n.text("command.automaticUpsampling"), isOn: $player.automaticUpsampling)
            }
        }

        Settings {
            PreferencesView(socialPrivacy: socialPrivacy)
                .environmentObject(artworkPrivacy)
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(storage)
                .environmentObject(libraryProfiles)
                .environmentObject(language)
                .environmentObject(appearance)
                .environmentObject(meterSettings)
                .environmentObject(trackTableSettings)
                .environmentObject(phoneSync)
                .id(language.selectedLanguage.rawValue)
        }
        .defaultSize(width: 761, height: 440)
        .windowResizability(.contentSize)
    }
}

extension Notification.Name {
    static let requestLibraryRecovery = Notification.Name("OngakuDesktop.requestLibraryRecovery")
    static let requestImport = Notification.Name("OngakuDesktop.requestImport")
    static let requestCDImport = Notification.Name("OngakuDesktop.requestCDImport")
    static let requestURLImport = Notification.Name("OngakuDesktop.requestURLImport")
    static let requestLibraryMigration = Notification.Name("OngakuDesktop.requestLibraryMigration")
    static let requestOngakuLibraryMigration = Notification.Name(
        "OngakuDesktop.requestOngakuLibraryMigration"
    )
    static let requestSharedFolderMigration = Notification.Name(
        "OngakuDesktop.requestSharedFolderMigration"
    )
    static let requestMediaOrganization = Notification.Name(
        "OngakuDesktop.requestMediaOrganization"
    )
    static let requestAppleMusicStore = Notification.Name("OngakuDesktop.requestAppleMusicStore")
    static let requestVerification = Notification.Name("OngakuDesktop.requestVerification")
}
