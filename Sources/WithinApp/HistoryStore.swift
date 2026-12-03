import Foundation
import WithinCore

/// Optional dictation history lives in one owner-only file on this Mac.
/// The folder is excluded from Time Machine; nothing here is synced or uploaded.
/// Removing entries rewrites or deletes the file; it is not a secure erase of the disk.
struct HistoryStore {
    let directory: URL
    private var file: URL { directory.appendingPathComponent("dictation-history.json") }

    /// Whether a history file exists, without reading it; nil when that can't be told, such as for an unreadable folder.
    var fileExists: Bool? {
        do { _ = try FileManager.default.attributesOfItem(atPath: file.path); return true }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
        catch { return nil }
    }

    func load() throws -> [HistoryEntry] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([HistoryEntry].self, from: Data(contentsOf: file))
    }

    /// A staging file left by an exit mid-save holds a full earlier copy; it never outlives the next save, clear or launch.
    /// Throws when the folder exists but can't be listed or a leftover can't be removed.
    func removeLeftovers() throws {
        let manager = FileManager.default
        let names: [String]
        do { names = try manager.contentsOfDirectory(atPath: directory.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return }
        for name in names where name.hasPrefix(".dictation-history-") && name.hasSuffix(".tmp") {
            try manager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    func save(_ entries: [HistoryEntry]) throws {
        try removeLeftovers()
        guard !entries.isEmpty else { try removeAll(); return }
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

    /// Succeeds only when the file is gone: a folder that can't be read is a failure, not "nothing there".
    func removeAll() throws {
        try removeLeftovers()
        do { try FileManager.default.removeItem(at: file) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    }
}
