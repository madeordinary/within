import Foundation
import XCTest
@testable import WithinAppKit
import WithinCore

final class StorageTests: XCTestCase {
    private func tempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("WithinAppKitTests.\(label).\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testHistoryStoreAtomicSaveSetAsideAndRemovalBoundary() throws {
        let dir = try tempDir("History")
        let store = HistoryStore(directory: dir)
        let entry = HistoryEntry(date: Date(), text: "Hello from WithinAppKit tests", app: "Notes", outcome: .inserted)
        try store.save([entry])
        XCTAssertEqual(store.fileExists, true)
        XCTAssertEqual(try store.load(), [entry])
        let file = dir.appendingPathComponent("dictation-history.json")
        let mode = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        // Corrupt file must throw on load, be moved aside owner-only, survive save([]), and be removed by removeAll().
        let corrupt = Data("{truncated".utf8)
        try corrupt.write(to: file)
        XCTAssertThrowsError(try store.load())
        let aside = try store.setAside()
        XCTAssertEqual(try Data(contentsOf: aside), corrupt)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: aside.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(store.setAsideFiles().count, 1)

        // Empty save (e.g., discarding a sole new review entry) removes only the active file, keeping set-aside backups.
        try store.save([entry])
        try store.save([])
        XCTAssertEqual(store.fileExists, false)
        XCTAssertEqual(store.setAsideFiles().count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside.path))

        // Explicit removeAll() (Clear history / History off) deletes both live file and set-aside backups.
        try store.removeAll()
        XCTAssertTrue(store.setAsideFiles().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
    }

    func testDictionaryStoreProtectionAndMaxFileSize() throws {
        let dir = try tempDir("Dictionary")
        let store = DictionaryStore(directory: dir)
        XCTAssertEqual(store.load(), .missing)

        let dict = PersonalDictionary(entries: [DictionaryEntry(heardAs: ["gira"], writeAs: "Jira", created: Date())])
        try store.save(dict)
        XCTAssertEqual(store.load(), .loaded(dict))
        let dirMode = (try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)?.intValue
        let fileMode = (try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirMode, 0o700)
        XCTAssertEqual(fileMode, 0o600)

        // Oversized files past `PersonalDictionary.maximumFileSize` are refused as unreadable.
        try Data(repeating: 0x20, count: PersonalDictionary.maximumFileSize + 1).write(to: store.file)
        XCTAssertEqual(store.load(), .unreadable)

        // Corrupt JSON is reported as unreadable and preserved on setAside.
        try Data("{corrupt".utf8).write(to: store.file)
        XCTAssertEqual(store.load(), .unreadable)
        let aside = try store.setAside()
        XCTAssertEqual(store.setAsideFiles(), [aside])
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: aside.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(store.load(), .missing)

        try store.removeAll()
        XCTAssertTrue(store.setAsideFiles().isEmpty)
    }

    func testNotesStoreAndMeetingUpkeepRecovery() throws {
        let base = try tempDir("Meetings")
        let notesStore = NotesStore(directory: base.appendingPathComponent("Notes", isDirectory: true))
        let note = Note(title: "Test Note", created: Date(), body: "Body text")
        try notesStore.save(note)
        let loadedNotes = notesStore.loadAll()
        XCTAssertEqual(loadedNotes.documents, [note])
        XCTAssertEqual(loadedNotes.unreadable, 0)
        XCTAssertFalse(loadedNotes.unlistable)

        let meetingStore = MeetingStore(meetingsIn: base)
        let now = Date()
        let crashed = Meeting(title: "Standup", created: now.addingTimeInterval(-3600), appName: "Zoom",
                              segments: [MeetingSegment(source: .you, offset: 5, text: "Hello team.")],
                              state: .open)
        let emptyCrashed = Meeting(title: "", created: now.addingTimeInterval(-3600), appName: "Zoom", state: .open)
        try meetingStore.save(crashed)
        try meetingStore.save(emptyCrashed)

        let upkeep = try XCTUnwrap(MeetingUpkeep.atLaunch(base: base, retention: .untilDeleted, now: now))
        XCTAssertEqual(upkeep.recovered, 1)
        XCTAssertEqual(upkeep.deleted, 1)
        XCTAssertEqual(upkeep.saved, 1)
        XCTAssertEqual(upkeep.recoveredIDs, [crashed.id])
        let after = meetingStore.loadAll()
        XCTAssertEqual(after.documents.count, 1)
        XCTAssertEqual(after.documents[0].state, .finished)
    }
}
