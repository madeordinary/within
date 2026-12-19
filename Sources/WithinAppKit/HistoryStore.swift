import Foundation
import WithinCore

/// Optional dictation history lives in one owner-only file on this Mac.
/// The folder is excluded from Time Machine; nothing here is synced or uploaded.
/// Removing entries rewrites or deletes the file; it is not a secure erase of the disk.
public struct HistoryStore {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }
    private var file: URL { directory.appendingPathComponent("dictation-history.json") }

    /// Whether a history file exists, without reading it; nil when that can't be told, such as for an unreadable folder.
    public var fileExists: Bool? {
        do { _ = try FileManager.default.attributesOfItem(atPath: file.path); return true }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
        catch { return nil }
    }

    public func load() throws -> [HistoryEntry] {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return [] }
        catch let error as POSIXError where error.code == .ENOENT { return [] }
        return try JSONDecoder().decode([HistoryEntry].self, from: data)
    }

    /// Moves an unreadable history file aside under a unique owner-only name in the same backup-excluded folder
    /// so a user who chooses to start fresh doesn't silently destroy data that might still be recoverable.
    @discardableResult public func setAside() throws -> URL {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyyMMdd"
        let target = directory.appendingPathComponent("dictation-history.unreadable-\(day.string(from: Date()))-\(UUID().uuidString).json")
        guard rename(file.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        return target
    }

    public static func isSetAside(_ name: String) -> Bool {
        name.hasPrefix("dictation-history.unreadable-") && name.hasSuffix(".json")
    }
    public static func isStaging(_ name: String) -> Bool {
        name.hasPrefix(".dictation-history-") && name.hasSuffix(".tmp")
    }
    public func setAsideFiles() -> [URL] {
        (try? matchingFiles(Self.isSetAside)) ?? []
    }
    public func shownInFinder(setAside: Bool = false) -> [URL] {
        let manager = FileManager.default
        if setAside { return setAsideFiles().filter { manager.fileExists(atPath: $0.path) } }
        if manager.fileExists(atPath: file.path) { return [file] }
        let copies = setAsideFiles().filter { manager.fileExists(atPath: $0.path) }
        if !copies.isEmpty { return copies }
        return manager.fileExists(atPath: directory.path) ? [directory] : []
    }
    private func matchingFiles(_ predicate: (String) -> Bool) throws -> [URL] {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: directory.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return [] }
        return names.filter(predicate).sorted().map { directory.appendingPathComponent($0) }
    }

    /// Removes only set-aside unreadable copies, reporting the first failure if any cannot be removed.
    public func removeSetAsideFiles() throws {
        var failure: Error?
        for url in try matchingFiles(Self.isSetAside) {
            do { try FileManager.default.removeItem(at: url) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// A staging file left by an exit mid-save holds a full earlier copy; it never outlives the next save, clear or launch.
    /// Throws when the folder exists but can't be listed or a leftover can't be removed.
    public func removeLeftovers() throws {
        let manager = FileManager.default
        let names: [String]
        do { names = try manager.contentsOfDirectory(atPath: directory.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return }
        for name in names where name.hasPrefix(".dictation-history-") && name.hasSuffix(".tmp") {
            try manager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    public func save(_ entries: [HistoryEntry]) throws {
        try removeLeftovers()
        // Empty saves remove only the active history file, preserving any set-aside unreadable backups
        // until the user explicitly chooses Clear history, History off, or Delete copies.
        guard !entries.isEmpty else { try removeCurrentFile(); return }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var folder = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let data = try JSONEncoder().encode(entries)
        let staging = directory.appendingPathComponent(".dictation-history-\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let handle = try FileHandle(forWritingTo: staging)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            guard rename(staging.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
    }

    /// Removes only the active history file and staging leftovers, leaving set-aside unreadable backups intact.
    public func removeCurrentFile() throws {
        try removeLeftovers()
        do { try FileManager.default.removeItem(at: file) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    }

    /// Succeeds only when the history file, every set-aside copy, and every staging leftover are gone:
    /// a folder that can't be read is a failure, not "nothing there".
    public func removeAll() throws {
        var failure: Error?
        for url in try matchingFiles({ $0 == file.lastPathComponent || Self.isSetAside($0) || Self.isStaging($0) }) {
            do { try FileManager.default.removeItem(at: url) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }
}
