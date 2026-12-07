import Foundation
import CryptoKit
import Darwin

/// A verified local snapshot. Restore runs before any library or background jobs open.
enum LibraryBackup {
    static let itemNames = ["library", "saved-people.json", "voice-profiles.json"]
    static let preferenceKeys: Set<String> = [
        "language", "translate", "selectedModel", "unloadIdleModelMinutes", "microphoneSpeakerName", "expectedRemoteSpeakerCount",
        "preferredInputDeviceUID", "preferredOutputDeviceUID", "automaticSpeakerRecognition", "speakerDetectionModel", "voiceRecognitionEnabled",
        "manualAutoStopEnabled", "meetingMuteSyncEnabled", "callDetectionEnabled", "recordingAppShortcuts", "recordingVideoEnabled", "recordingVideoMode",
        "textReplacementRules", "replacementCaseSensitive", "replacementWholeWords", "removeFillerWords",
        "aiProvider", "aiModel", "aiModel.anthropic", "aiModel.openai", "aiOllamaModel", "aiModel.claudeCode", "aiModel.codex", "aiModel.cursor", "summaryPrompt", "watchAutoTranscribe", "watchAutoExport",
        "watchExportFormats", "watchedFolders", "watchSeenSignatures", "calendarSyncEnabled", "calendarLeadMinutes",
        "calendarSelectedIDs", "calendarOnlyWithLinks", "autoRecordEnabled", "autoRecordCalendarIDs",
        "autoRecordLateJoinMinutes", "autoRecordGraceMinutes", "autoRecordSilenceMinutes", "autoRecordEventOverrides",
        "autoRecordConsentShown", "autoRecordStoreEventDetails"
    ]
    /// Settings of removed features. Older backups may contain them, so they
    /// still validate, but restore drops them.
    static let retiredPreferenceKeys: Set<String> = [
        "dictationEnabled", "dictationCleanupEnabled", "dictationCleanupBackend", "dictationCleanupOllamaModel",
    ]
    static var supportURL: URL { LibraryStore.baseURL.deletingLastPathComponent() }

    struct Entry: Codable, Equatable {
        let path: String
        let bytes: Int64
        let sha256: String
    }
    struct Manifest: Codable {
        var version = 1
        let createdAt: Date
        let entries: [Entry]
        var recordingCount: Int { entries.filter { $0.path.hasSuffix("/document.json") }.count }
        var totalBytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }
    }
    private struct FileFingerprint: Equatable {
        let relativePath: String
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let inode: UInt64
        let device: Int32
    }
    private struct SourceSnapshot: Equatable {
        let directories: [String]
        let files: [FileFingerprint]
    }
    private struct RestoreJournal: Codable {
        let stageName: String
        let previousName: String
        let originals: [String]
        var committed: Bool = false
    }
    enum BackupError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
    }

    static func selectedPreferences(_ values: [String: Any]) -> [String: Any] {
        values.filter { preferenceKeys.contains($0.key) }
    }

    @discardableResult
    static func create(support: URL, preferences: [String: Any], at destination: URL) throws -> Manifest {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path), !isInside(destination, support) else {
            throw BackupError.message("Choose a new backup folder outside Kleio's data folder.")
        }
        let before = try snapshotSource(support)
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".kleio-backup-\(UUID().uuidString)")
        let stageData = stage.appendingPathComponent("data")
        try fm.createDirectory(at: stageData, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        for dir in before.directories {
            try fm.createDirectory(at: stageData.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        var copiedEntries: [Entry] = []
        copiedEntries.reserveCapacity(before.files.count + 1)
        for file in before.files {
            let entry = try streamCopyAndHash(
                from: support.appendingPathComponent(file.relativePath),
                expected: file,
                to: stageData.appendingPathComponent(file.relativePath)
            )
            copiedEntries.append(entry)
        }
        let prefsData = try writePreferences(preferences, to: stage.appendingPathComponent("preferences.plist"))
        let prefsHash = SHA256.hash(data: prefsData).map { String(format: "%02x", $0) }.joined()
        copiedEntries.append(Entry(path: "preferences.plist", bytes: Int64(prefsData.count), sha256: prefsHash))
        let after = try snapshotSource(support)
        guard before == after else {
            throw BackupError.message("The library changed during backup. Try again after recording and edits finish.")
        }
        let manifest = try seal(stage, entries: copiedEntries)
        _ = try inspect(stage, verifyHashes: false)
        try fm.moveItem(at: stage, to: destination)
        return manifest
    }

    static func inspect(_ backup: URL) throws -> Manifest {
        try inspect(backup, verifyHashes: true)
    }

    private static func inspect(_ backup: URL, verifyHashes: Bool) throws -> Manifest {
        let fm = FileManager.default
        try requireDirectory(backup)
        let rootItems = try fm.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil)
            .filter { !(try isIgnoredMetadata($0)) }
        guard rootItems.allSatisfy({ ["backup.json", "data", "preferences.plist"].contains($0.lastPathComponent) }) else {
            throw BackupError.message("The backup contains unexpected items.")
        }
        let manifestURL = backup.appendingPathComponent("backup.json")
        try requireRegularFile(manifestURL)
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        guard manifest.version == 1, Set(manifest.entries.map(\.path)).count == manifest.entries.count else {
            throw BackupError.message("This backup format is unsupported or its file list is invalid.")
        }
        let expected = manifest.entries.sorted { $0.path < $1.path }
        if verifyHashes {
            let actual = try payloadEntries(backup)
            guard expected == actual else {
                throw BackupError.message("The backup is incomplete or a file has changed. Your current library has not been replaced.")
            }
        } else {
            let data = backup.appendingPathComponent("data")
            try requireDirectory(data)
            let children = try fm.contentsOfDirectory(at: data, includingPropertiesForKeys: nil)
                .filter { !(try isIgnoredMetadata($0)) }
            guard children.allSatisfy({ itemNames.contains($0.lastPathComponent) }) else {
                throw BackupError.message("The backup contains unsupported library items.")
            }
        }
        _ = try readPreferences(backup.appendingPathComponent("preferences.plist"))
        let library = backup.appendingPathComponent("data/library")
        if fm.fileExists(atPath: library.path) { try requireDirectory(library) }
        for entry in expected where entry.path.hasSuffix("/document.json") {
            let url = backup.appendingPathComponent(entry.path)
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let doc = try decoder.decode(ScribeDocument.self, from: Data(contentsOf: url))
            guard url.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath() == library.resolvingSymlinksInPath(),
                  url.deletingLastPathComponent().lastPathComponent == doc.id.uuidString,
                  (doc.tracks.map(\.fileName) + (doc.videoTracks ?? []).map(\.fileName)).allSatisfy(safeFileName),
                  Set(doc.segments.map(\.id)).count == doc.segments.count,
                  Set((doc.speakers ?? []).map(\.id)).count == (doc.speakers ?? []).count else {
                throw BackupError.message("A recording in this backup has invalid file references or identifiers.")
            }
        }
        let people = backup.appendingPathComponent("data/saved-people.json")
        if fm.fileExists(atPath: people.path) {
            let saved = try JSONDecoder().decode([SavedPerson].self, from: Data(contentsOf: people))
            guard Set(saved.map(\.id)).count == saved.count,
                  saved.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw BackupError.message("The saved people list is invalid.")
            }
        }
        let voices = backup.appendingPathComponent("data/voice-profiles.json")
        if fm.fileExists(atPath: voices.path) {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let profiles = try decoder.decode([VoiceProfile].self, from: Data(contentsOf: voices))
            guard profiles.allSatisfy({ profile in
                !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && profile.sampleCount >= 0
                    && profile.centroids.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isFinite) }
            }) else { throw BackupError.message("The saved voice profiles are invalid.") }
        }
        return manifest
    }

    /// Returns the retained previous library. A journal allows the next launch to undo interruption.
    @discardableResult
    static func restore(_ backup: URL, support: URL, defaults: UserDefaults, domain: String,
                        checkpoint: (String) throws -> Void = { _ in }) throws -> URL {
        let fm = FileManager.default
        _ = try inspect(backup)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try recoverInterruptedRestore(support: support, defaults: defaults, domain: domain)
        let stageName = ".restore-stage-\(UUID().uuidString)"
        let previousName = "Before restore \(UUID().uuidString).kleiobackup"
        let stage = support.appendingPathComponent(stageName)
        let previous = support.appendingPathComponent("Backups/\(previousName)")
        try fm.copyItem(at: backup, to: stage)
        defer { try? fm.removeItem(at: stage) }
        _ = try inspect(stage)
        try sanitizeRestoredDocuments(in: stage)
        try fm.createDirectory(at: previous.appendingPathComponent("data"), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try writePreferences(defaults.persistentDomain(forName: domain) ?? [:], to: previous.appendingPathComponent("preferences.plist"))
        var journal = RestoreJournal(stageName: stageName, previousName: previousName,
                                     originals: itemNames.filter { fm.fileExists(atPath: support.appendingPathComponent($0).path) })
        let journalURL = support.appendingPathComponent(".restore-journal.json")
        try JSONEncoder().encode(journal).write(to: journalURL, options: .atomic)
        do {
            for name in journal.originals {
                try fm.moveItem(at: support.appendingPathComponent(name), to: previous.appendingPathComponent("data/\(name)"))
                try checkpoint("preserved:\(name)")
            }
            _ = try seal(previous)
            for name in itemNames where fm.fileExists(atPath: stage.appendingPathComponent("data/\(name)").path) {
                try fm.moveItem(at: stage.appendingPathComponent("data/\(name)"), to: support.appendingPathComponent(name))
                try checkpoint("restored:\(name)")
            }
            applyPreferences(try readPreferences(stage.appendingPathComponent("preferences.plist")), defaults: defaults, domain: domain)
            try checkpoint("preferences")
            journal.committed = true
            try JSONEncoder().encode(journal).write(to: journalURL, options: .atomic)
        } catch {
            do { try recoverInterruptedRestore(support: support, defaults: defaults, domain: domain) }
            catch { throw BackupError.message("Restore stopped and needs recovery before Kleio can open. Preserved files are in \(previous.path). \(error.localizedDescription)") }
            throw error
        }
        try checkpoint("committed")
        // Remove the stage before its journal so an interrupted cleanup can resume next launch.
        try? recoverInterruptedRestore(support: support, defaults: defaults, domain: domain)
        return previous
    }

    static func recoverInterruptedRestore(support: URL, defaults: UserDefaults, domain: String) throws {
        let fm = FileManager.default
        let url = support.appendingPathComponent(".restore-journal.json")
        guard fm.fileExists(atPath: url.path) else { return }
        let journal = try JSONDecoder().decode(RestoreJournal.self, from: Data(contentsOf: url))
        guard safeFileName(journal.stageName), journal.stageName.hasPrefix(".restore-stage-"),
              safeFileName(journal.previousName), journal.previousName.hasSuffix(".kleiobackup"),
              journal.originals.allSatisfy(itemNames.contains) else { throw BackupError.message("The restore recovery record is invalid.") }
        if !journal.committed {
            let previous = support.appendingPathComponent("Backups/\(journal.previousName)")
            let rejected = previous.appendingPathComponent("interrupted-restored-files")
            for name in itemNames {
                let old = previous.appendingPathComponent("data/\(name)")
                let current = support.appendingPathComponent(name)
                if fm.fileExists(atPath: old.path) || !journal.originals.contains(name) {
                    if fm.fileExists(atPath: current.path) {
                        try fm.createDirectory(at: rejected, withIntermediateDirectories: true)
                        try fm.moveItem(at: current, to: rejected.appendingPathComponent("\(UUID().uuidString)-\(name)"))
                    }
                    if fm.fileExists(atPath: old.path) { try fm.moveItem(at: old, to: current) }
                }
            }
            applyPreferences(try readPreferences(previous.appendingPathComponent("preferences.plist")), defaults: defaults, domain: domain)
        }
        let stage = support.appendingPathComponent(journal.stageName)
        if fm.fileExists(atPath: stage.path) {
            try requireDirectory(stage)
            try fm.removeItem(at: stage)
        }
        try fm.removeItem(at: url)
    }

    static func scheduleRestore(_ backup: URL, support: URL) throws {
        _ = try inspect(backup)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data(backup.standardizedFileURL.path.utf8).write(to: support.appendingPathComponent(".restore-on-launch"), options: .atomic)
    }

    static func restoreOnLaunch(support: URL, defaults: UserDefaults, domain: String) throws {
        try recoverInterruptedRestore(support: support, defaults: defaults, domain: domain)
        let request = support.appendingPathComponent(".restore-on-launch")
        guard FileManager.default.fileExists(atPath: request.path) else { return }
        let path = try String(contentsOf: request, encoding: .utf8)
        // Consume first so a failed validation cannot trap the next launch in a restore loop.
        try FileManager.default.removeItem(at: request)
        do {
            _ = try restore(URL(fileURLWithPath: path), support: support, defaults: defaults, domain: domain)
        } catch {
            if FileManager.default.fileExists(atPath: support.appendingPathComponent(".restore-journal.json").path) {
                throw error
            }
            throw BackupError.message("\(error.localizedDescription) The pending restore was cancelled so Kleio can open normally next time; re-select the backup in Settings → Library & Backup to try again.")
        }
    }

    private static func seal(_ backup: URL, entries: [Entry]? = nil) throws -> Manifest {
        let resolvedEntries = try entries ?? payloadEntries(backup)
        let manifest = Manifest(createdAt: Date(), entries: resolvedEntries.sorted { $0.path < $1.path })
        try JSONEncoder().encode(manifest).write(to: backup.appendingPathComponent("backup.json"), options: .atomic)
        return manifest
    }
    private static func snapshotSource(_ support: URL) throws -> SourceSnapshot {
        let rootComponents = support.resolvingSymlinksInPath().pathComponents
        var directories: [String] = []
        var files: [FileFingerprint] = []
        for name in itemNames {
            let url = support.appendingPathComponent(name)
            var st = stat()
            if Darwin.lstat(url.path, &st) != 0 {
                if errno == ENOENT { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try collectSnapshot(url, rootComponents: rootComponents, directories: &directories, files: &files)
        }
        return SourceSnapshot(directories: directories.sorted(), files: files.sorted { $0.relativePath < $1.relativePath })
    }
    private static func collectSnapshot(_ url: URL, rootComponents: [String], directories: inout [String], files: inout [FileFingerprint]) throws {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            if errno == ENOENT {
                throw BackupError.message("The library changed during backup. Try again after recording and edits finish.")
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let kind = st.st_mode & S_IFMT
        guard kind != S_IFLNK else { throw BackupError.message("Backups cannot contain symbolic links.") }
        if url.lastPathComponent == ".DS_Store", kind == S_IFREG { return }
        let fileComponents = url.resolvingSymlinksInPath().pathComponents
        guard fileComponents.starts(with: rootComponents) else { throw BackupError.message("A backup file is outside the library.") }
        let relativePath = fileComponents.dropFirst(rootComponents.count).joined(separator: "/")
        if kind == S_IFDIR {
            directories.append(relativePath)
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                try collectSnapshot(child, rootComponents: rootComponents, directories: &directories, files: &files)
            }
            return
        }
        guard kind == S_IFREG else { throw BackupError.message("A backup file is missing or is not a regular file.") }
        files.append(FileFingerprint(
            relativePath: relativePath,
            size: Int64(st.st_size),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            inode: st.st_ino,
            device: st.st_dev
        ))
    }
    private static func streamCopyAndHash(from source: URL, expected: FileFingerprint, to destination: URL) throws -> Entry {
        let srcFD = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW)
        if srcFD < 0 {
            let code = errno
            if code == ELOOP { throw BackupError.message("Backups cannot contain symbolic links.") }
            if code == ENOENT { throw BackupError.message("The library changed during backup. Try again after recording and edits finish.") }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { _ = Darwin.close(srcFD) }

        var st = stat()
        guard Darwin.fstat(srcFD, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw BackupError.message("A backup file is missing or is not a regular file.")
        }
        guard st.st_ino == expected.inode, st.st_dev == expected.device, Int64(st.st_size) == expected.size else {
            throw BackupError.message("The library changed during backup. Try again after recording and edits finish.")
        }

        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let mode = mode_t((st.st_mode & 0o666) | 0o600)
        let dstFD = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        if dstFD < 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var dstClosed = false
        defer { if !dstClosed { _ = Darwin.close(dstFD) } }

        let chunkSize = 1_048_576
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { buffer.deallocate() }

        var hash = SHA256()
        var totalBytes: Int64 = 0
        while true {
            let bytesRead = Darwin.read(srcFD, buffer, chunkSize)
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if bytesRead == 0 { break }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: bytesRead))
            var offset = 0
            while offset < bytesRead {
                let written = Darwin.write(dstFD, buffer.advanced(by: offset), bytesRead - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
            }
            totalBytes += Int64(bytesRead)
        }
        dstClosed = true
        guard Darwin.close(dstFD) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard totalBytes == expected.size else {
            throw BackupError.message("The library changed during backup. Try again after recording and edits finish.")
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return Entry(path: "data/\(expected.relativePath)", bytes: totalBytes, sha256: digest)
    }
    private static func sanitizeRestoredDocuments(in stage: URL) throws {
        let fm = FileManager.default
        let library = stage.appendingPathComponent("data/library")
        guard fm.fileExists(atPath: library.path) else { return }
        let folders = try fm.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        for folder in folders {
            if try isIgnoredMetadata(folder) { continue }
            let docURL = folder.appendingPathComponent("document.json")
            guard fm.fileExists(atPath: docURL.path) else { continue }
            var doc = try decoder.decode(ScribeDocument.self, from: Data(contentsOf: docURL))
            guard doc.automaticExportDirectory != nil || doc.automaticExportFormats != nil else { continue }
            doc.automaticExportDirectory = nil
            doc.automaticExportFormats = nil
            try encoder.encode(doc).write(to: docURL, options: .atomic)
        }
    }
    private static func isIgnoredMetadata(_ url: URL) throws -> Bool {
        guard url.lastPathComponent == ".DS_Store" else { return false }
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values.isSymbolicLink != true else {
            throw BackupError.message("Backups cannot contain symbolic links.")
        }
        return values.isRegularFile == true
    }
    private static func payloadEntries(_ backup: URL) throws -> [Entry] {
        let data = backup.appendingPathComponent("data")
        try requireDirectory(data)
        let children = try FileManager.default.contentsOfDirectory(at: data, includingPropertiesForKeys: nil)
            .filter { !(try isIgnoredMetadata($0)) }
        guard children.allSatisfy({ itemNames.contains($0.lastPathComponent) }) else { throw BackupError.message("The backup contains unsupported library items.") }
        return try (entries(data, relativeTo: backup) + entries(backup.appendingPathComponent("preferences.plist"), relativeTo: backup)).sorted { $0.path < $1.path }
    }
    private static func entries(_ url: URL, relativeTo root: URL) throws -> [Entry] {
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
        guard values.isSymbolicLink != true else { throw BackupError.message("Backups cannot contain symbolic links.") }
        if values.isDirectory == true {
            var result: [Entry] = []
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                if try isIgnoredMetadata(child) { continue }
                result += try entries(child, relativeTo: root)
            }
            return result
        }
        try requireRegularFile(url)
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256(); var bytes: Int64 = 0
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data); bytes += Int64(data.count) }
        let rootComponents = root.resolvingSymlinksInPath().pathComponents
        let fileComponents = url.resolvingSymlinksInPath().pathComponents
        guard fileComponents.starts(with: rootComponents) else { throw BackupError.message("A backup file is outside the library.") }
        let path = fileComponents.dropFirst(rootComponents.count).joined(separator: "/")
        return [Entry(path: path, bytes: bytes, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())]
    }
    @discardableResult
    private static func writePreferences(_ values: [String: Any], to url: URL) throws -> Data {
        let data = try PropertyListSerialization.data(fromPropertyList: selectedPreferences(values), format: .binary, options: 0)
        try data.write(to: url, options: .atomic)
        return data
    }
    private static func readPreferences(_ url: URL) throws -> [String: Any] {
        try requireRegularFile(url)
        guard let values = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any],
              Set(values.keys).isSubset(of: preferenceKeys.union(retiredPreferenceKeys)) else {
            throw BackupError.message("The backup preferences are invalid.")
        }
        return values.filter { !retiredPreferenceKeys.contains($0.key) }
    }
    private static func applyPreferences(_ values: [String: Any], defaults: UserDefaults, domain: String) {
        SummarySettings(defaults: defaults).captureLegacyProvider()
        var restoredValues = values
        // Older backups shared a cloud model preference. Attribute it to the
        // backup's provider, independently of any key retained on this Mac.
        if let model = restoredValues.removeValue(forKey: "aiModel") {
            let provider = SummaryService.Provider(rawValue: values["aiProvider"] as? String ?? "anthropic")
            if let provider, provider.usesAPIKey, restoredValues[provider.modelDefaultsKey] == nil {
                restoredValues[provider.modelDefaultsKey] = model
            }
        }
        var merged = defaults.persistentDomain(forName: domain) ?? [:]
        for key in preferenceKeys { merged.removeValue(forKey: key) }
        merged.merge(restoredValues) { _, restored in restored }
        defaults.setPersistentDomain(merged, forName: domain)
        defaults.synchronize()
    }
    private static func safeFileName(_ name: String) -> Bool { !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") }
    private static func isInside(_ child: URL, _ parent: URL) -> Bool {
        let c = child.resolvingSymlinksInPath().path; let p = parent.resolvingSymlinksInPath().path
        return c == p || c.hasPrefix(p + "/")
    }
    private static func requireRegularFile(_ url: URL) throws {
        let value = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard value.isRegularFile == true, value.isSymbolicLink != true else { throw BackupError.message("A backup file is missing or is not a regular file.") }
    }
    private static func requireDirectory(_ url: URL) throws {
        let value = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard value.isDirectory == true, value.isSymbolicLink != true else { throw BackupError.message("Choose a complete Kleio backup folder.") }
    }
}
