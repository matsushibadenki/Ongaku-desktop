import Darwin
import Foundation

struct RecoverySnapshot: Identifiable, Sendable {
  let url: URL
  var id: URL { url }

  struct Candidate: Codable, Identifiable, Sendable {
    let backupFile: String
    let sha256: String
    let matchingCatalogPaths: [String]
    let matchingBackupCatalogPaths: [String]?
    var id: String { backupFile }
  }

  struct Report: Codable, Sendable {
    static let fileName = "media-organization-recovery-matches.json"
    let candidates: [Candidate]
    let catalogReadable: Bool?
    let backupCatalogReadable: Bool?
    let unreadableBackupFiles: [String]?
  }

  func loadCandidates() async throws -> [Candidate] {
    try await loadReport().candidates
  }

  func loadReport() async throws -> Report {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    let report = url.appendingPathComponent(Report.fileName)
    let decoder = JSONDecoder()
    do {
      return try decoder.decode(Report.self, from: Data(contentsOf: report))
    } catch CocoaError.fileReadNoSuchFile {
      // Older exports may not include a report.
    } catch is DecodingError {
      // Rebuild in memory and retain the damaged report as recovery evidence.
    }
    let repository = LibraryRepository(rootURL: url)
    return try await repository.mediaOrganizationRecoveryMatches(in: url)
      ?? Report(candidates: [], catalogReadable: nil, backupCatalogReadable: nil, unreadableBackupFiles: nil)
  }

  enum RestoreProgress: Sendable {
    case copying(percent: Int?)
    case verifying
  }

  @discardableResult
  func restore(
    _ candidate: Candidate, to target: URL, keepBoth: Bool = false,
    availableCapacity: (URL) -> Int64? = { folder in
      (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init)
    },
    checkCancellation: () throws -> Void = { try Task.checkCancellation() },
    onProgress: (RestoreProgress) -> Void = { _ in }
  ) throws -> URL {
    try checkCancellation()
    guard !candidate.backupFile.isEmpty, candidate.backupFile != ".", candidate.backupFile != "..",
          !candidate.backupFile.contains("/") else { throw CocoaError(.fileReadInvalidFileName) }
    let directory = url.appendingPathComponent("Media Organization Backups", isDirectory: true)
    let source = directory.appendingPathComponent(candidate.backupFile)
    let directoryInfo = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    let sourceInfo = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard directoryInfo.isDirectory == true, directoryInfo.isSymbolicLink != true,
          sourceInfo.isRegularFile == true, sourceInfo.isSymbolicLink != true else {
      throw CocoaError(.fileReadNoPermission)
    }
    let folder = target.deletingLastPathComponent()
    // Resolve aliases through symlinks before creating any staging files.
    let snapshotPath = url.resolvingSymlinksInPath().standardizedFileURL.path
    let folderPath = folder.resolvingSymlinksInPath().standardizedFileURL.path
    let snapshotPrefix = snapshotPath.hasSuffix("/") ? snapshotPath : snapshotPath + "/"
    guard folderPath.caseInsensitiveCompare(snapshotPath) != .orderedSame,
          !folderPath.lowercased().hasPrefix(snapshotPrefix.lowercased()) else {
      throw CocoaError(.fileWriteNoPermission, userInfo: [
        NSLocalizedDescriptionKey: L10n.text("settings.storage.restoreOutsideSnapshot")
      ])
    }
    if let size = sourceInfo.fileSize, let available = availableCapacity(folder), available >= 0,
       Int64(size) > available {
      throw CocoaError(.fileWriteOutOfSpace, userInfo: [NSFilePathErrorKey: folder.path])
    }
    let manager = FileManager.default
    let staging = folder.appendingPathComponent(".ongaku-restore-" + UUID().uuidString)
    try manager.createDirectory(at: staging, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: staging) }
    let copied = staging.appendingPathComponent("audio")
    try Data().write(to: copied, options: .withoutOverwriting)
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    let output = try FileHandle(forWritingTo: copied)
    defer { try? output.close() }
    let total = sourceInfo.fileSize ?? 0
    var copiedBytes: Int64 = 0
    var percent = 0
    onProgress(.copying(percent: total > 0 ? 0 : nil))
    while true {
      try checkCancellation()
      guard let block = try input.read(upToCount: 1_048_576), !block.isEmpty else { break }
      try output.write(contentsOf: block)
      copiedBytes += Int64(block.count)
      if total > 0 {
        let next = Int(min(100, Double(copiedBytes) * 100 / Double(total)))
        if next != percent {
          percent = next
          onProgress(.copying(percent: percent))
        }
      }
    }
    try output.close()
    onProgress(.verifying)
    guard try DeviceSyncFileIntegrity.sha256(of: copied, checkCancellation: checkCancellation) == candidate.sha256.lowercased() else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let stem = target.deletingPathExtension().lastPathComponent
    for number in 1...1000 {
      var destination = target
      if number > 1 {
        destination = folder.appendingPathComponent("\(stem) \(number)")
        if !target.pathExtension.isEmpty {
          destination.appendPathExtension(target.pathExtension)
        }
      }
      try checkCancellation()
      do {
        try publish(copied, to: destination)
        return destination
      } catch {
        let failure = error as NSError
        let occupied = (failure.domain == NSPOSIXErrorDomain && failure.code == Int(EEXIST))
          || (failure.domain == NSCocoaErrorDomain && failure.code == CocoaError.fileWriteFileExists.rawValue)
        if !keepBoth || !occupied { throw error }
      }
    }
    throw CocoaError(.fileWriteFileExists)
  }

  private func publish(_ copied: URL, to target: URL) throws {
    // Both paths are on the destination volume. Publish the verified
    // file atomically and reject an existing destination, even in a race.
    try copied.withUnsafeFileSystemRepresentation { sourcePath in
      try target.withUnsafeFileSystemRepresentation { targetPath in
        guard let sourcePath, let targetPath else { throw CocoaError(.fileWriteInvalidFileName) }
        if renamex_np(sourcePath, targetPath, UInt32(RENAME_EXCL)) != 0 {
          let failure = errno
          // Keep support for volumes that offer hard links but no exclusive rename.
          if failure == ENOTSUP {
            try FileManager.default.linkItem(at: copied, to: target)
          } else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure),
                          userInfo: [NSFilePathErrorKey: target.path])
          }
        }
      }
    }
  }
}
