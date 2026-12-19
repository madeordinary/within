import Foundation

public enum ActivationMode: String, CaseIterable, Sendable { case hold, toggle, hybrid }
public enum ShortcutAction: Equatable { case start, stop }

/// Only the deliberately chosen shortcut is stored, never a stream of keyboard events.
public struct DictationShortcut: Codable, Equatable, Sendable {
    public let keyCode: UInt16
    public let modifiers: UInt8
    public let keyLabel: String
    public static let command: UInt8 = 1
    public static let option: UInt8 = 2
    public static let control: UInt8 = 4
    public static let shift: UInt8 = 8
    public static let controlShiftSpace = DictationShortcut(keyCode: 49, modifiers: control | shift, keyLabel: "Space")
    public static let controlShiftD = DictationShortcut(keyCode: 2, modifiers: control | shift, keyLabel: "D")
    public static let rightControl = DictationShortcut(keyCode: 62, modifiers: 0, keyLabel: "Right Control")
    public init(keyCode: UInt16, modifiers: UInt8, keyLabel: String) {
        self.keyCode = keyCode; self.modifiers = modifiers; self.keyLabel = keyLabel
    }
    public static func modifierName(for code: UInt16) -> String? {
        [54: "Right Command", 55: "Left Command", 56: "Left Shift", 60: "Right Shift",
         58: "Left Option", 61: "Right Option", 59: "Left Control", 62: "Right Control"][code]
    }
    public var isModifierOnly: Bool { modifiers == 0 && Self.modifierName(for: keyCode) != nil }
    /// Standalone non-typing function keys F13–F19.
    public static let standaloneFunctionKeys: Set<UInt16> = [105, 107, 113, 106, 64, 79, 80]
    public var isValid: Bool {
        guard keyCode <= 126, modifiers <= 15, !keyLabel.isEmpty, keyLabel.count <= 24,
              !keyLabel.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        // Shift, Left Command and Left Option are too entangled with ordinary typing.
        if isModifierOnly { return [59, 62, 61, 54].contains(keyCode) }
        // Dedicated F13–F19 keys can be used alone without interfering with typing.
        if modifiers == 0 && Self.standaloneFunctionKeys.contains(keyCode) { return true }
        // Option + Space is a popular dictation chord that doesn't conflict with typing letters.
        if keyCode == 49 && modifiers == Self.option { return true }
        // Ordinary typing, Escape, Caps Lock and Fn/Globe are not assignable here.
        guard Self.modifierName(for: keyCode) == nil && ![53, 57, 63].contains(keyCode),
              modifiers & (Self.command | Self.control) != 0 else { return false }
        if keyCode == 48 { return false } // App/tab switching.
        if modifiers & Self.command != 0 {
            // Preserve editing, application commands, Spotlight and system screenshots.
            if [0, 6, 7, 8, 9, 12, 13, 1, 3, 4, 31, 35, 45, 46, 49, 50].contains(keyCode) { return false }
            if modifiers & Self.shift != 0 && [20, 21, 23].contains(keyCode) { return false }
        }
        if keyCode == 49 && modifiers == Self.control { return false }
        return true
    }
    public var displayName: String {
        if isModifierOnly { return Self.modifierName(for: keyCode)! }
        if modifiers == 0 { return keyLabel }
        return [(Self.control, "⌃"), (Self.option, "⌥"), (Self.shift, "⇧"), (Self.command, "⌘")]
            .filter { modifiers & $0.0 != 0 }.map(\.1).joined(separator: " ") + " " + keyLabel
    }
    public var accessibilityName: String {
        if isModifierOnly { return displayName }
        if modifiers == 0 { return keyLabel }
        return [(Self.control, "Control"), (Self.option, "Option"), (Self.shift, "Shift"), (Self.command, "Command")]
            .filter { modifiers & $0.0 != 0 }.map(\.1).joined(separator: " ") + " " + keyLabel
    }
    public static func restored(from data: Data?, legacyAlternate: Bool) -> Self {
        if let data, let decoded = try? JSONDecoder().decode(Self.self, from: data), decoded.isValid { return decoded }
        return legacyAlternate ? .controlShiftD : .controlShiftSpace
    }
}

public enum ModifierShortcutAction: Equatable { case press, release, tap, cancel }

/// A short arming interval keeps normal modifier+key combinations from starting dictation.
public struct ModifierShortcutGesture {
    private enum State { case idle, armed, active, blocked }
    private var state: State = .idle
    public init() {}
    public var isArmed: Bool { state == .armed }
    public var isActive: Bool { state == .active }
    public mutating func down(isAlone: Bool) {
        guard state == .idle else { return }
        state = isAlone ? .armed : .blocked
    }
    public mutating func activateIfStillHeld() -> ModifierShortcutAction? {
        guard state == .armed else { return nil }
        state = .active
        return .press
    }
    public mutating func interrupt() -> ModifierShortcutAction? {
        let wasActive = state == .active
        if state != .idle { state = .blocked }
        return wasActive ? .cancel : nil
    }
    /// Blocks an arming modifier press (e.g. Cmd+Click or Option+Scroll) without canceling an already-active recording.
    public mutating func interruptIfArming() {
        if state == .armed { state = .blocked }
    }
    public mutating func up(observed: Bool = true) -> ModifierShortcutAction? {
        defer { state = .idle }
        if state == .active { return .release }
        return state == .armed && observed ? .tap : nil
    }
}

/// Repeated key-downs never start another recording. A mode change is effective
/// only after release, so changing preferences cannot strand a held session.
/// Tracks whether this press actually started the session so a Hold shortcut
/// can never stop an independently started (menu/Practice) recording.
public struct ShortcutGesture {
    private var heldMode: ActivationMode?
    private var ownsSession = false
    public init() {}
    public mutating func down(mode: ActivationMode, isActive: Bool) -> ShortcutAction? {
        guard heldMode == nil else { return nil }
        heldMode = mode
        switch mode {
        case .toggle:
            ownsSession = false
            return isActive ? .stop : .start
        case .hold:
            ownsSession = !isActive
            return isActive ? nil : .start
        case .hybrid:
            if isActive {
                ownsSession = false
                return .stop
            }
            ownsSession = true
            return .start
        }
    }
    public mutating func up(heldLongEnough: Bool = true) -> ShortcutAction? {
        let mode = heldMode, owned = ownsSession
        heldMode = nil; ownsSession = false
        switch mode {
        case .hold: return owned ? .stop : nil
        case .hybrid: return (owned && heldLongEnough) ? .stop : nil
        case .toggle, nil: return nil
        }
    }
    /// Clears any armed gesture after a refused start, cancellation, or system boundary.
    public mutating func reset() {
        heldMode = nil; ownsSession = false
    }
    /// Recover a missed key-up through the same transition as a delivered one.
    /// Clear the held gesture as well as stopping capture so the next press works.
    public mutating func poll(chordHeld: Bool) -> ShortcutAction? {
        guard !chordHeld else { return nil }
        return up(heldLongEnough: true)
    }
    /// A toggle or non-owning press whose release macOS never delivered: once the chord is up, forget it, so the next
    /// press works instead of being taken for a repeat. Nothing starts or stops here.
    public mutating func clearMissedToggleRelease(chordHeld: Bool) {
        guard !chordHeld else { return }
        if heldMode == .toggle || !ownsSession { heldMode = nil; ownsSession = false }
    }
}

/// Notices a modifier key that the keyboard reports as held while the shortcut recorder received no event for it.
/// Another app, often another dictation app, may then be taking the key before Within can see it.
/// Only keys seen released first count, so a key already held when the recorder opened is never reported,
/// and a gap between readings (a busy main thread) restarts the wait, so a late event isn't mistaken for a taken key.
public struct UnseenModifierDetector {
    public static let watchedKeys: [UInt16] = [54, 55, 56, 58, 59, 60, 61, 62]
    private var seenUp: Set<UInt16> = []
    private var heldSince: [UInt16: TimeInterval] = [:]
    private var delivered: Set<UInt16> = []
    private var lastPoll: TimeInterval?
    public init() {}
    /// An event for this key reached the recorder. A release clears the press, so a quick second press is judged on its own.
    public mutating func received(_ keyCode: UInt16, down: Bool) {
        heldSince[keyCode] = nil
        if down { delivered.insert(keyCode) } else { delivered.remove(keyCode); seenUp.insert(keyCode) }
    }
    /// One reading of the keyboard. Returns a key held for at least `grace` of steady readings whose press never arrived.
    public mutating func poll(held: Set<UInt16>, at now: TimeInterval, grace: TimeInterval = 0.25, maxGap: TimeInterval = 0.15) -> UInt16? {
        if let lastPoll, now - lastPoll > maxGap { heldSince.removeAll() }
        lastPoll = now
        var unseen: UInt16?
        for key in Self.watchedKeys {
            guard held.contains(key) else {
                seenUp.insert(key); heldSince[key] = nil; delivered.remove(key)
                continue
            }
            guard seenUp.contains(key), !delivered.contains(key) else { continue }
            let since = heldSince[key] ?? now
            heldSince[key] = since
            if unseen == nil && now - since >= grace { unseen = key }
        }
        return unseen
    }
}
