import XCTest
@testable import WithinCore

final class DictationHistoryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func entry(_ ageSeconds: TimeInterval, _ text: String = "Words") -> HistoryEntry {
        HistoryEntry(date: now.addingTimeInterval(-ageSeconds), text: text)
    }

    func testUnsetPreferenceIsNotAChoice() {
        XCTAssertNil(HistoryRetention.restored(from: nil))
        XCTAssertNil(HistoryRetention.restored(from: "unknown"))
        XCTAssertEqual(HistoryRetention.restored(from: "week"), .week)
    }

    func testOffKeepsNothingAndNeverAdds() {
        XCTAssertEqual(HistoryPolicy.prune([entry(1), entry(60)], now: now, retention: .off), [])
        XCTAssertEqual(HistoryPolicy.adding("Hello", at: now, to: [entry(1)], retention: .off), [])
    }

    func testRetentionBoundariesAndNewestFirst() {
        let kept = entry(7 * 86_400 - 1, "kept")
        let expired = entry(7 * 86_400 + 1, "expired")
        let newest = entry(5, "newest")
        XCTAssertEqual(HistoryPolicy.prune([kept, expired, newest], now: now, retention: .week), [newest, kept])
        XCTAssertEqual(HistoryPolicy.prune([entry(86_401)], now: now, retention: .day), [])
        XCTAssertEqual(HistoryPolicy.prune([entry(29 * 86_400)], now: now, retention: .month).count, 1)
    }

    func testForeverKeepsEverything() {
        let old = entry(3 * 365 * 86_400, "old")
        XCTAssertEqual(HistoryPolicy.prune([old, entry(1)], now: now, retention: .forever).count, 2)
    }

    func testShorterRetentionPrunesImmediately() {
        let entries = [entry(10), entry(2 * 86_400), entry(20 * 86_400)]
        let month = HistoryPolicy.prune(entries, now: now, retention: .month)
        XCTAssertEqual(month.count, 3)
        XCTAssertEqual(HistoryPolicy.prune(month, now: now, retention: .day).count, 1)
    }

    func testAddingTrimsAndSkipsBlankText() {
        let added = HistoryPolicy.adding("  Keep these words.\n", at: now, to: [], retention: .week)
        XCTAssertEqual(added.map(\.text), ["Keep these words."])
        XCTAssertEqual(HistoryPolicy.adding(" \n\t", at: now, to: added, retention: .week), added)
    }

    func testSearchIsCaseAndDiacriticInsensitive() {
        let entries = [entry(1, "Café notes for Tuesday"), entry(2, "Groceries")]
        XCTAssertEqual(HistoryPolicy.matching(entries, query: "cafe").map(\.text), ["Café notes for Tuesday"])
        XCTAssertEqual(HistoryPolicy.matching(entries, query: "  ").count, 2)
    }

    func testStoredEntryContainsOnlyIdentifierDateAndText() throws {
        let data = try JSONEncoder().encode(entry(1, "Private words"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "date", "text"])
    }
    func testOnlyAnUnconfirmedSevenDayHistoryIsAskedAgain() {
        XCTAssertTrue(HistoryPolicy.needsReconfirmation(stored: .week, confirmed: false), "builds up to 20 could save this untouched")
        XCTAssertFalse(HistoryPolicy.needsReconfirmation(stored: .week, confirmed: true))
        XCTAssertFalse(HistoryPolicy.needsReconfirmation(stored: nil, confirmed: false), "unset is off and asks nothing")
        for retention in [HistoryRetention.off, .day, .month, .forever] {
            XCTAssertFalse(HistoryPolicy.needsReconfirmation(stored: retention, confirmed: false), "\(retention) was always an explicit choice")
        }
    }

    func testEntriesFromEarlierBuildsStillLoadAndShowNoPlace() throws {
        let old = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","date":786000000,"text":"From build 24."}]"#
        let entries = try JSONDecoder().decode([HistoryEntry].self, from: Data(old.utf8))
        XCTAssertEqual(entries.first?.text, "From build 24.")
        XCTAssertNil(entries.first?.app); XCTAssertNil(entries.first?.outcome); XCTAssertNil(entries.first?.placeLabel)
        // New entries round-trip their app and outcome.
        let new = HistoryEntry(date: Date(timeIntervalSince1970: 1_000), text: "Hi.", app: "Slack", outcome: .inserted, dictation: UUID())
        XCTAssertEqual(try JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(new)), new)
    }

    func testPlaceLabelsSayWhereTheWordsWent() {
        func label(_ app: String?, _ outcome: HistoryOutcome) -> String? { HistoryEntry(date: Date(), text: "x", app: app, outcome: outcome).placeLabel }
        XCTAssertEqual(label("Slack", .inserted), "Inserted into Slack")
        XCTAssertEqual(label("Claude", .copied), "Copied · meant for Claude")
        XCTAssertEqual(label("Claude", .review), "Kept for review · Claude")
        XCTAssertEqual(label(nil, .inserted), "Inserted")
        XCTAssertEqual(label(nil, .copied), "Copied")
        XCTAssertEqual(label(nil, .review), "Kept for review")
    }

    func testReviewEntriesAreUpdatedByCopyOrReturnAndRemovedByDiscard() {
        let start = Date(timeIntervalSince1970: 10_000), dictation = UUID()
        var entries = HistoryPolicy.adding("Draft words.", at: start, to: [], retention: .week, app: "Claude", outcome: .review, dictation: dictation)
        XCTAssertEqual(entries.count, 1)
        let reviewID = entries[0].id
        // Copy: the same entry, now copied, with the version used; its time and place stay.
        entries = HistoryPolicy.resolving(dictation, to: .copied, text: "Draft words, spelled.", app: nil, at: start.addingTimeInterval(60),
                                          in: entries, retention: .week)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].id, reviewID); XCTAssertEqual(entries[0].date, start)
        XCTAssertEqual(entries[0].outcome, .copied); XCTAssertEqual(entries[0].app, "Claude"); XCTAssertEqual(entries[0].text, "Draft words, spelled.")
        XCTAssertNil(entries[0].dictation, "only review entries keep the link")
        // Resolving again finds no review entry and adds one, as any explicit Copy does.
        entries = HistoryPolicy.resolving(dictation, to: .copied, text: "Again.", app: "Claude", at: start.addingTimeInterval(90), in: entries, retention: .week)
        XCTAssertEqual(entries.count, 2)
        // Discard removes only the review entry of that dictation.
        let other = UUID()
        entries = HistoryPolicy.adding("Waiting.", at: start.addingTimeInterval(120), to: entries, retention: .week, app: "Slack", outcome: .review, dictation: other)
        XCTAssertEqual(HistoryPolicy.removingReview(of: other, from: entries).count, 2)
        XCTAssertEqual(HistoryPolicy.removingReview(of: dictation, from: entries).count, 3)
        // With history off nothing is added or kept.
        XCTAssertTrue(HistoryPolicy.resolving(UUID(), to: .inserted, text: "x", app: nil, at: start, in: [], retention: .off).isEmpty)
    }

    func testAnExpiredReviewEntryDoesNotSwallowALaterCopy() {
        let start = Date(timeIntervalSince1970: 10_000), dictation = UUID()
        let entries = HistoryPolicy.adding("Old words.", at: start, to: [], retention: .day, app: "Mail", outcome: .review, dictation: dictation)
        // A day and ten minutes later, before hourly cleanup: the Copy is kept, dated now.
        let later = start.addingTimeInterval(86_400 + 600)
        let resolved = HistoryPolicy.resolving(dictation, to: .copied, text: "Old words.", app: "Mail", at: later, in: entries, retention: .day)
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved.first?.outcome, .copied); XCTAssertEqual(resolved.first?.date, later)
    }

    func testBlankAppNamesAndNonReviewLinksAreDropped() {
        XCTAssertNil(HistoryEntry(date: Date(), text: "x", app: "  ", outcome: .inserted).app)
        XCTAssertEqual(HistoryEntry(date: Date(), text: "x", app: "  ", outcome: .inserted).placeLabel, "Inserted")
        XCTAssertEqual(HistoryEntry(date: Date(), text: "x", app: " Notes ", outcome: .inserted).placeLabel, "Inserted into Notes")
        XCTAssertNil(HistoryEntry(date: Date(), text: "x", outcome: .inserted, dictation: UUID()).dictation)
        XCTAssertNotNil(HistoryEntry(date: Date(), text: "x", outcome: .review, dictation: UUID()).dictation)
    }

    func testSearchFindsTheAppName() {
        let entries = [HistoryEntry(date: Date(), text: "Lunch at noon.", app: "Slack", outcome: .inserted),
                       HistoryEntry(date: Date(), text: "Ship it.", app: "Claude", outcome: .copied)]
        XCTAssertEqual(HistoryPolicy.matching(entries, query: "slack").map(\.text), ["Lunch at noon."])
        XCTAssertEqual(HistoryPolicy.matching(entries, query: "ship").map(\.text), ["Ship it."])
    }

    func testFiltersByOutcomeAndApp() {
        let now = Date()
        let entries = [HistoryEntry(date: now, text: "Lunch at noon.", app: "Slack", outcome: .inserted),
                       HistoryEntry(date: now, text: "Ship it.", app: "Claude", outcome: .copied),
                       HistoryEntry(date: now, text: "Standup moved.", app: "Slack", outcome: .review),
                       HistoryEntry(date: now, text: "Old words.")]
        XCTAssertEqual(HistoryPolicy.matching(entries, query: "").count, 4)
        XCTAssertEqual(HistoryPolicy.matching(entries, query: "", outcome: .inserted).map(\.text), ["Lunch at noon."])
        XCTAssertEqual(HistoryPolicy.matching(entries, query: "", app: "Slack").map(\.text), ["Lunch at noon.", "Standup moved."])
        XCTAssertEqual(HistoryPolicy.matching(entries, query: "", outcome: .review, app: "Slack").map(\.text), ["Standup moved."])
        XCTAssertEqual(HistoryPolicy.matching(entries, query: "lunch", outcome: .copied).count, 0)
        // Words from before build 25 have no app or outcome, so any filter leaves them out.
        XCTAssertFalse(HistoryPolicy.matching(entries, query: "old", outcome: .inserted).contains { $0.text == "Old words." })
        XCTAssertEqual(HistoryPolicy.apps(in: entries), ["Slack", "Claude"])
    }

    func testPlaceLabelsMatchEverywhere() {
        XCTAssertEqual(HistoryOutcome.inserted.label(app: "Notes"), "Inserted into Notes")
        XCTAssertEqual(HistoryOutcome.copied.label(app: nil), "Copied")
        XCTAssertEqual(HistoryEntry(date: Date(), text: "x", app: "Mail", outcome: .copied).placeLabel, "Copied · meant for Mail")
        XCTAssertEqual(RecentDictation(text: "x", sessionID: UUID(), app: " Mail ", outcome: .copied)?.placeLabel, "Copied · meant for Mail")
        XCTAssertNil(RecentDictation(text: "x", sessionID: UUID())?.placeLabel)
    }

    func testPastedEntriesSayTheyWerePastedAndRoundTrip() throws {
        XCTAssertEqual(HistoryEntry(date: Date(), text: "x", app: "ChatGPT", outcome: .pasted).placeLabel, "Pasted into ChatGPT")
        XCTAssertEqual(HistoryEntry(date: Date(), text: "x", outcome: .pasted).placeLabel, "Pasted")
        let entry = HistoryEntry(date: Date(timeIntervalSince1970: 1_800_000_000), text: "Hello there.", app: "ChatGPT", outcome: .pasted)
        let decoded = try JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(decoded, entry)
        // Only review entries keep a dictation ID.
        XCTAssertNil(HistoryEntry(date: Date(), text: "x", outcome: .pasted, dictation: UUID()).dictation)
        XCTAssertEqual(HistoryPolicy.matching([entry], query: "", outcome: .pasted).count, 1)
        XCTAssertTrue(HistoryPolicy.matching([entry], query: "", outcome: .inserted).isEmpty)
    }

    /// Build 29's entry, as its synthesized Codable decoded one: three outcomes, and an unknown one fails the whole file.
    private struct Build29Entry: Codable {
        enum Outcome: String, Codable { case inserted, copied, review }
        let id: UUID; let date: Date; let text: String; let app: String?; let outcome: Outcome?; let dictation: UUID?
    }

    func testBuild29StillReadsAFileWithPastedEntries() throws {
        let entries = [HistoryEntry(date: Date(timeIntervalSince1970: 1_800_000_000), text: "Pasted words.", app: "ChatGPT", outcome: .pasted),
                       HistoryEntry(date: Date(timeIntervalSince1970: 1_800_000_100), text: "Kept.", app: "Notes", outcome: .review, dictation: UUID()),
                       HistoryEntry(date: Date(timeIntervalSince1970: 1_800_000_200), text: "Typed.", app: "Mail", outcome: .inserted)]
        let data = try JSONEncoder().encode(entries)
        // Build 29 reads every entry; the pasted one has no outcome there, as entries from before build 25 had none.
        let old = try JSONDecoder().decode([Build29Entry].self, from: data)
        XCTAssertEqual(old.map(\.text), entries.map(\.text))
        XCTAssertNil(old[0].outcome); XCTAssertEqual(old[1].outcome, .review); XCTAssertEqual(old[2].outcome, .inserted)
        XCTAssertEqual(old[1].dictation, entries[1].dictation)
        // And this build reads them back exactly.
        XCTAssertEqual(try JSONDecoder().decode([HistoryEntry].self, from: data), entries)
        // A file written by build 29 reads the same as before.
        let written = try JSONEncoder().encode(old)
        XCTAssertEqual(try JSONDecoder().decode([HistoryEntry].self, from: written).map(\.outcome), [nil, .review, .inserted])
    }

    func testAnUnknownOutcomeReadsAsNoneRatherThanFailingTheFile() throws {
        let json = #"[{"id":"7D1F5B0E-7A0B-4C4B-9C61-0D8B8A1B2C3D","date":800000000,"text":"From the future.","app":"Notes","outcome":"teleported"}]"#
        let entries = try JSONDecoder().decode([HistoryEntry].self, from: Data(json.utf8))
        XCTAssertEqual(entries.first?.text, "From the future.")
        XCTAssertNil(entries.first?.outcome)
    }
}
