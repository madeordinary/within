import Foundation

/// The newest dictation's words, for Insert Last Dictation. Held in memory only, never saved, and only for a few
/// minutes: the point is a quick second try in the right field, not a record.
public struct RecentDictation: Equatable, Sendable {
    public static let lifetime: TimeInterval = 300
    public let text: String
    public let sessionID: UUID
    public let date: Date

    /// Blank words aren't worth inserting again.
    public init?(text: String, sessionID: UUID, date: Date = Date()) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.text = text; self.sessionID = sessionID; self.date = date
    }

    /// A clock set back counts as expired, so a changed clock can't keep words longer than five minutes.
    public func isExpired(at now: Date) -> Bool {
        now < date || now.timeIntervalSince(date) >= Self.lifetime
    }
}
