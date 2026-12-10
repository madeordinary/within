import Foundation

/// How long optional local dictation history is kept. An unset preference means the user
/// has not chosen yet, which behaves exactly like `off`: nothing is saved.
public enum HistoryRetention: String, CaseIterable, Codable, Sendable {
    case off, day, week, month, forever
    public var interval: TimeInterval? {
        switch self {
        case .off: return 0
        case .day: return 86_400
        case .week: return 7 * 86_400
        case .month: return 30 * 86_400
        case .forever: return nil
        }
    }
    public var keepsHistory: Bool { self != .off }
    public var title: String {
        switch self {
        case .off: return "Off"
        case .day: return "24 hours"
        case .week: return "7 days"
        case .month: return "30 days"
        case .forever: return "Until I delete"
        }
    }
    public static func restored(from value: String?) -> HistoryRetention? { value.flatMap(Self.init(rawValue:)) }
}

/// What happened to a dictation kept in history.
public enum HistoryOutcome: String, Codable, Sendable {
    /// Written into the field it was meant for, at dictation or by Return.
    case inserted
    /// Copied from review.
    case copied
    /// Waiting for review: saved as soon as it went there, so it outlives a quit. Copy or Return updates it; Discard removes it.
    case review
    /// Pasted into the app it was meant for, with the paste fallback on, where Within couldn't see the words arrive.
    /// A paste the field confirmed is `inserted`. Stored so builds before 30 read it as an entry with no outcome.
    case pasted

    /// Where the words went, as History, Home and the menu show it: "Inserted into Slack", "Copied · meant for Mail".
    public func label(app: String?) -> String {
        switch self {
        case .inserted: return app.map { "Inserted into \($0)" } ?? "Inserted"
        case .copied: return app.map { "Copied · meant for \($0)" } ?? "Copied"
        case .review: return app.map { "Kept for review · \($0)" } ?? "Kept for review"
        case .pasted: return app.map { "Pasted into \($0)" } ?? "Pasted"
        }
    }
}

/// Dictated text, its time, the name of the app it was meant for and what happened. No audio, window title or field
/// content. Entries from builds before 25 have no app or outcome.
public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let text: String
    /// The app's name as macOS shows it, such as "Slack"; nil when there was none.
    public let app: String?
    public let outcome: HistoryOutcome?
    /// A random ID linking an entry kept for review to its dictation, so review's Copy, Return or Discard can update or
    /// remove it. Only review entries keep one. Never shown.
    public let dictation: UUID?
    public init(id: UUID = UUID(), date: Date, text: String, app: String? = nil, outcome: HistoryOutcome? = nil, dictation: UUID? = nil) {
        let name = app?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id; self.date = date; self.text = text; self.app = name?.isEmpty == false ? name : nil
        self.outcome = outcome; self.dictation = outcome == .review ? dictation : nil
    }

    /// Where the words went, as History shows it beside the time.
    public var placeLabel: String? { outcome?.label(app: app) }

    private enum CodingKeys: String, CodingKey { case id, date, text, app, outcome, dictation, result }

    /// An outcome this build doesn't know reads as none, so one newer entry never makes the whole file unreadable.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        date = try container.decode(Date.self, forKey: .date)
        text = try container.decode(String.self, forKey: .text)
        app = try container.decodeIfPresent(String.self, forKey: .app)
        var outcome = try container.decodeIfPresent(String.self, forKey: .outcome).flatMap(HistoryOutcome.init(rawValue:))
        if outcome == nil, try container.decodeIfPresent(String.self, forKey: .result) == HistoryOutcome.pasted.rawValue { outcome = .pasted }
        self.outcome = outcome
        dictation = outcome == .review ? try container.decodeIfPresent(UUID.self, forKey: .dictation) : nil
    }

    /// The same keys as before build 30. A pasted entry is written without `outcome` and with `result`, which builds 25–29
    /// ignore: they read it as an entry with no outcome rather than refusing the whole file.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(date, forKey: .date)
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(app, forKey: .app)
        if outcome == .pasted { try container.encode(HistoryOutcome.pasted.rawValue, forKey: .result) }
        else { try container.encodeIfPresent(outcome, forKey: .outcome) }
        try container.encodeIfPresent(dictation, forKey: .dictation)
    }
}

public enum HistoryPolicy {
    /// Builds up to 20 saved 7 days when setup was finished without touching the choice, indistinguishable
    /// from picking it. Those installs are asked once; any explicit choice since build 21 is recorded as confirmed.
    public static func needsReconfirmation(stored: HistoryRetention?, confirmed: Bool) -> Bool {
        stored == .week && !confirmed
    }
    /// Newest first, limited to the chosen retention window.
    public static func prune(_ entries: [HistoryEntry], now: Date, retention: HistoryRetention) -> [HistoryEntry] {
        let sorted = entries.sorted { $0.date > $1.date }
        guard let interval = retention.interval else { return sorted }
        guard interval > 0 else { return [] }
        let cutoff = now.addingTimeInterval(-interval)
        return sorted.filter { $0.date > cutoff }
    }

    public static func adding(_ text: String, at date: Date, to entries: [HistoryEntry], retention: HistoryRetention,
                              app: String? = nil, outcome: HistoryOutcome? = nil, dictation: UUID? = nil) -> [HistoryEntry] {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard retention.keepsHistory, !clean.isEmpty else { return prune(entries, now: date, retention: retention) }
        let entry = HistoryEntry(date: date, text: clean, app: app, outcome: outcome, dictation: dictation)
        return prune(entries + [entry], now: date, retention: retention)
    }

    /// A dictation kept for review was copied or inserted: its entry takes the words used and the new outcome, keeping
    /// its place and time. Without such an entry (history turned on since, or already pruned), a new one is added.
    public static func resolving(_ dictation: UUID, to outcome: HistoryOutcome, text: String, app: String?, at date: Date,
                                 in entries: [HistoryEntry], retention: HistoryRetention) -> [HistoryEntry] {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An entry already past retention doesn't count: the action is recorded afresh, whenever cleanup last ran.
        let live = prune(entries, now: date, retention: retention)
        guard let index = live.firstIndex(where: { $0.dictation == dictation && $0.outcome == .review }) else {
            return adding(text, at: date, to: live, retention: retention, app: app, outcome: outcome, dictation: dictation)
        }
        guard retention.keepsHistory, !clean.isEmpty else { return live }
        var updated = live
        let old = live[index]
        updated[index] = HistoryEntry(id: old.id, date: old.date, text: clean, app: app ?? old.app, outcome: outcome)
        return prune(updated, now: date, retention: retention)
    }

    /// Discarded words are never kept: removes the entry a dictation got while it waited for review.
    public static func removingReview(of dictation: UUID, from entries: [HistoryEntry]) -> [HistoryEntry] {
        entries.filter { !($0.dictation == dictation && $0.outcome == .review) }
    }

    /// Searches the words and the app's name. A chosen outcome or app narrows the list further; entries from before
    /// build 25 have neither, so they show only while both are unset.
    public static func matching(_ entries: [HistoryEntry], query: String, outcome: HistoryOutcome? = nil, app: String? = nil) -> [HistoryEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            if let outcome, entry.outcome != outcome { return false }
            if let app, entry.app != app { return false }
            guard !needle.isEmpty else { return true }
            return entry.text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || entry.app?.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// The apps History can be narrowed to, most used first, then by name.
    public static func apps(in entries: [HistoryEntry]) -> [String] {
        let counts = Dictionary(entries.compactMap(\.app).map { ($0, 1) }, uniquingKeysWith: +)
        return counts.keys.sorted { counts[$0]! != counts[$1]! ? counts[$0]! > counts[$1]! : $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
