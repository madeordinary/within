import XCTest
@testable import WithinCore

final class RecentDictationTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testBlankWordsAreNotKept() {
        XCTAssertNil(RecentDictation(text: "  \n ", sessionID: UUID()))
        XCTAssertNotNil(RecentDictation(text: "Done.", sessionID: UUID()))
    }

    func testExpiresAfterFiveMinutes() throws {
        let recent = try XCTUnwrap(RecentDictation(text: "Done.", sessionID: UUID(), date: start))
        XCTAssertFalse(recent.isExpired(at: start))
        XCTAssertFalse(recent.isExpired(at: start.addingTimeInterval(RecentDictation.lifetime - 1)))
        XCTAssertTrue(recent.isExpired(at: start.addingTimeInterval(RecentDictation.lifetime)))
    }

    func testAClockSetBackCountsAsExpired() throws {
        let recent = try XCTUnwrap(RecentDictation(text: "Done.", sessionID: UUID(), date: start))
        XCTAssertTrue(recent.isExpired(at: start.addingTimeInterval(-1)))
    }
}
