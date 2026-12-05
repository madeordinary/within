import Foundation

/// The newest dictation's words, for Insert Last Dictation. Held in memory only, never saved, and only for a few
/// minutes: the point is a quick second try in the right field, not a record.
public struct RecentDictation: Equatable, Sendable {
    public static let lifetime: TimeInterval = 300
    public let text: String
    public let sessionID: UUID
    public let date: Date
    /// The app's name as macOS shows it, and what happened to the words, for Home's Latest card. Never the field.
    public let app: String?
    public let outcome: HistoryOutcome?
    /// Whether History was keeping dictations when these words were inserted or copied, so Home can say whether
    /// History has its own entry. Turning History off or deleting from it clears these words anyway.
    public let keptInHistory: Bool

    /// Blank words aren't worth inserting again.
    public init?(text: String, sessionID: UUID, date: Date = Date(), app: String? = nil, outcome: HistoryOutcome? = nil, keptInHistory: Bool = false) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let name = app?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = text; self.sessionID = sessionID; self.date = date
        self.app = name?.isEmpty == false ? name : nil; self.outcome = outcome; self.keptInHistory = keptInHistory
    }

    /// "Inserted into Notes", "Copied · meant for Mail", or nil when Within doesn't know.
    public var placeLabel: String? { outcome?.label(app: app) }

    /// A clock set back counts as expired, so a changed clock can't keep words longer than five minutes.
    public func isExpired(at now: Date) -> Bool {
        now < date || now.timeIntervalSince(date) >= Self.lifetime
    }
}
