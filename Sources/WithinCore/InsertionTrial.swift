/// Non-content evidence supplied by a native target adapter immediately before a write.
public struct TargetEvidence {
    public var permissionGranted: Bool
    public var targetAlive: Bool
    public var sameApplication: Bool
    public var sameWindow: Bool
    public var sameElement: Bool
    public var focusChanged: Bool
    public var secure: Bool?
    public var canReplaceSelection: Bool

    public init(permissionGranted: Bool = true, targetAlive: Bool = true,
                sameApplication: Bool = true, sameWindow: Bool = true,
                sameElement: Bool = true, focusChanged: Bool = false,
                secure: Bool? = false, canReplaceSelection: Bool = true) {
        self.permissionGranted = permissionGranted
        self.targetAlive = targetAlive
        self.sameApplication = sameApplication
        self.sameWindow = sameWindow
        self.sameElement = sameElement
        self.focusChanged = focusChanged
        self.secure = secure
        self.canReplaceSelection = canReplaceSelection
    }

    public var blockReason: RecoveryReason? {
        if !permissionGranted { return .permissionRequired }
        if !targetAlive { return .targetUnavailable }
        if secure == true { return .secureField }
        if secure == nil { return .unknownSafety }
        if !sameApplication || !sameWindow || !sameElement || focusChanged { return .focusChanged }
        if !canReplaceSelection { return .unsupported }
        return nil
    }
}

public enum RecoveryReason: String, Equatable {
    case permissionRequired, targetUnavailable, secureField, unknownSafety
    case focusChanged, unsupported, uncertainWrite
    /// No usable text field was focused when dictation started.
    case noTextField
    /// The app reported the write as done, but the field didn't change: nothing was typed.
    case notAccepted

    public var explanation: String {
        switch self {
        case .permissionRequired: return "Accessibility access is needed to insert into another app."
        case .targetUnavailable: return "The original text field is no longer available."
        case .secureField: return "Protected fields never receive dictation."
        case .unknownSafety: return "We couldn’t establish that this field is safe to use."
        case .focusChanged: return "Your focus changed. Your words stayed here."
        case .unsupported: return "This field doesn’t support direct insertion."
        case .uncertainWrite: return "The app didn’t confirm insertion. Check the field before copying to avoid duplicate text."
        case .noTextField: return "Within couldn’t find a text field to type into when you started."
        case .notAccepted: return "The app didn’t accept the words, so nothing was typed there."
        }
    }

    public var permitsReturn: Bool { self == .focusChanged }
}

/// The paste fallback, an explicit setting: where Within can't type directly, it pastes through the clipboard instead.
public enum PasteFallback {
    /// Why no field could be used at the start, for which a paste into the app in front may still go ahead: nothing
    /// usable was focused, or the focused element isn't a text role Within can check. A protected field, missing
    /// permission or a focus change never qualifies, and the paste itself still refuses while secure input is on.
    public static func allowsPasteWithoutField(after reason: RecoveryReason) -> Bool {
        [.noTextField, .targetUnavailable, .unknownSafety].contains(reason)
    }

    /// Whether a field Within found gets a paste instead of a direct write: one that can't take a direct write, or one
    /// in a Chromium-based app whose direct writes can be silently dropped, unless it's on the verified typing list.
    /// A paste never follows a write that was tried, since a late write would duplicate the words.
    public static func pastesIntoField(canReplaceSelection: Bool, checksWrites: Bool, typesInstead: Bool) -> Bool {
        !canReplaceSelection || (checksWrites && !typesInstead)
    }

    /// Text roles whose protected state Within checks. With no checked field, a focused element in one of these roles
    /// must be known not to be protected before a paste; any other role has no text to protect.
    public static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]

    /// What stops a paste with no checked field, given the element focused right before it: nil for nothing focused, a role
    /// with no text, or a text field known not to be protected. `secure` is whether the element or anything it sits in
    /// is protected, nil if unknown. Any focused element inside a protected field stops it, whatever its role.
    public static func blockForFocus(role: String?, secure: Bool?) -> RecoveryReason? {
        if secure == true { return .secureField }
        guard let role, textRoles.contains(role) else { return nil }
        return secure == false ? nil : .unknownSafety
    }

    /// Clipboard types that mark content as private or short-lived (nspasteboard.org, and older markers password managers
    /// use). Within never reads such content and never puts it back after a paste: it clears the clipboard instead, so a
    /// copied password doesn't outlast the clear its password manager scheduled.
    public static let privateClipboardTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
        "de.petermaurer.TransientPasteboardType", "com.agilebits.onepassword",
    ]
    public static func clipboardIsPrivate(types: [String]) -> Bool { types.contains(where: privateClipboardTypes.contains) }
}

/// When Within puts the previous clipboard back after pressing Command-V. The words are offered to apps only on request,
/// so Within sees when one reads them, though not which app: it could be a clipboard manager rather than the paste. So a
/// read never brings the clipboard back sooner than the `shortest` wait, as before; it only lets a slow app have longer.
/// With no read after the press, an app that hasn't read the words yet gets up to `longest`. A read before the press hides
/// the paste's own read: then the clipboard goes back after the `shortest` wait.
public enum PasteReadWait {
    public static let shortest = Duration.milliseconds(700)
    public static let longest = Duration.seconds(2)
    /// After a read, a moment for the app to finish taking the words.
    public static let afterRead = Duration.milliseconds(50)
    public static func restoreAt(pressed: ContinuousClock.Instant, readBeforePress: Bool,
                                 readAfterPress: ContinuousClock.Instant?) -> ContinuousClock.Instant {
        if readBeforePress { return pressed.advanced(by: shortest) }
        guard let read = readAfterPress else { return pressed.advanced(by: longest) }
        return min(max(read.advanced(by: afterRead), pressed.advanced(by: shortest)), pressed.advanced(by: longest))
    }
}

public enum TrialPhase: Equatable {
    case ready, preparing, inserting, inserted, recovery(RecoveryReason)
}

/// Deliberately contains no recording, network, persistence, or pasteboard code.
public struct InsertionTrial {
    public private(set) var phase: TrialPhase = .ready
    public private(set) var pendingText: String?
    public init() {}

    @discardableResult public mutating func begin(text: String) -> Bool {
        guard pendingText == nil, phase != .preparing, phase != .inserting else { return false }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        pendingText = text
        phase = .preparing
        return true
    }

    /// Call only after native target evidence has been refreshed. A retry is a user action.
    @discardableResult public mutating func authorize(_ evidence: TargetEvidence, explicitReturn: Bool = false) -> Bool {
        guard pendingText != nil else { return false }
        if case .recovery(let reason) = phase {
            guard explicitReturn, reason.permitsReturn else { return false }
        } else if phase != .preparing { return false }
        if let reason = evidence.blockReason {
            phase = .recovery(reason)
            return false
        }
        phase = .inserting
        return true
    }

    public mutating func completeWrite(confirmed: Bool) {
        guard phase == .inserting else { return }
        if confirmed {
            pendingText = nil
            phase = .inserted
        } else {
            // An AX failure may follow a partial/accepted write. Never retry it automatically.
            phase = .recovery(.uncertainWrite)
        }
    }

    /// The write was checked and nothing reached the field: it was dropped (`notAccepted`), or a safety check
    /// stopped it before anything was sent. Unlike an uncertain write, an explicit fallback can't duplicate the words.
    public mutating func writeNotApplied(_ reason: RecoveryReason = .notAccepted) {
        guard phase == .inserting else { return }
        phase = .recovery(reason)
    }

    public mutating func recover(_ reason: RecoveryReason) {
        guard pendingText != nil, phase != .inserting else { return }
        phase = .recovery(reason)
    }

    public mutating func discard() {
        pendingText = nil
        phase = .ready
    }
}

import Foundation
