import AppKit
import Carbon
import WithinCore

@MainActor
final class CompatibilityPaste {
    struct SavedItem { let representations: [(NSPasteboard.PasteboardType, Data)] }
    enum Failure: Error { case cannotPreserve, changed, writeFailed }
    struct Snapshot { let items: [SavedItem]; let changeCount: Int }
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    static func snapshot(_ board: NSPasteboard) throws -> Snapshot {
        let changeCount = board.changeCount
        // Nil is a read error, not an empty clipboard: clearing it would lose what's there.
        guard let original = board.pasteboardItems else { throw Failure.cannotPreserve }
        guard original.count <= 128 else { throw Failure.cannotPreserve }
        var bytes = 0
        var items: [SavedItem] = []
        for item in original {
            guard item.types.count <= 64 else { throw Failure.cannotPreserve }
            var representations: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                guard let data = item.data(forType: type) else { throw Failure.cannotPreserve }
                bytes += data.count
                guard bytes <= 8_388_608 else { throw Failure.cannotPreserve }
                representations.append((type, data))
            }
            items.append(.init(representations: representations))
        }
        guard board.changeCount == changeCount else { throw Failure.changed }
        return Snapshot(items: items, changeCount: changeCount)
    }

    static func restore(_ snapshot: Snapshot, to board: NSPasteboard, lease: ClipboardLease) -> Bool {
        guard lease.mayRestore(currentChangeCount: board.changeCount) else { return true } // Respect a newer copy.
        // For this Mac only: whether the previous contents could go to other devices isn't known, so they don't.
        let clearCount = board.prepareForNewContents(with: .currentHostOnly)
        let items = snapshot.items.map { saved -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in saved.representations { item.setData(data, forType: type) }
            return item
        }
        guard board.changeCount == clearCount else { return true }
        return items.isEmpty || board.writeObjects(items)
    }

    /// The key that types "v" with Command held in the current keyboard layout: key code 9 on QWERTY, 47 on Dvorak,
    /// 9 again on "Dvorak – QWERTY ⌘". An input source without its own layout data, such as some input methods, uses
    /// the ASCII-capable layout macOS uses for its shortcuts. Nil when no key types it.
    static func commandVKeyCode() -> CGKeyCode? {
        for copy in [TISCopyCurrentKeyboardLayoutInputSource, TISCopyCurrentASCIICapableKeyboardLayoutInputSource] {
            guard let source = copy()?.takeRetainedValue() else { continue }
            // The layout data belongs to the input source, which must outlive every read of it.
            let found: CGKeyCode?? = withExtendedLifetime(source) {
                guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
                return .some(keyCode(typing: "v", withCommand: true, layout: Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()))
            }
            if let found { return found }
        }
        return nil
    }

    /// Keys whose code an app may act on directly, whatever a layout maps them to: Return, Tab, Space, Delete, Escape,
    /// keypad Enter, Forward Delete and the arrows. A paste never presses one of them.
    static let actionKeys: Set<Int> = [36, 48, 49, 51, 53, 76, 117, 123, 124, 125, 126]

    /// The first key code, 0–127, whose character in this layout is `character` (letter case ignored), typed without
    /// starting a dead-key sequence. Action keys are skipped.
    static func keyCode(typing character: Character, withCommand: Bool, layout: CFData) -> CGKeyCode? {
        withExtendedLifetime(layout) {
            guard CFDataGetLength(layout) >= MemoryLayout<UCKeyboardLayout>.size, let bytes = CFDataGetBytePtr(layout) else { return nil }
            return bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { keyboard -> CGKeyCode? in
                let modifiers = withCommand ? UInt32((cmdKey >> 8) & 0xFF) : 0
                for code in 0..<128 where !actionKeys.contains(code) {
                    var deadKeys: UInt32 = 0
                    var length = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    let status = UCKeyTranslate(keyboard, UInt16(code), UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()),
                                                0, &deadKeys, chars.count, &length, &chars)
                    guard status == noErr, length == 1, deadKeys == 0 else { continue }
                    if String(utf16CodeUnits: chars, count: 1).lowercased() == String(character).lowercased() { return CGKeyCode(code) }
                }
                return nil
            }
        }
    }

    /// Where a paste goes: the field Within found and watches, or, when no field could be used, the app and window
    /// that were in front.
    @MainActor struct Destination {
        let app: NSRunningApplication
        /// The app's focused window at the start, when it could be read: the paste needs that same window in front.
        let window: AXUIElement?
        /// The field Within found, when there is one. Its length and selection, never its text, confirm the paste.
        let target: AccessibilityTarget?

        init(target: AccessibilityTarget) { app = target.application; window = target.window; self.target = target }
        init(app: NSRunningApplication, window: AXUIElement?) { self.app = app; self.window = window; target = nil }

        /// Nil while the paste may go ahead. With no field, the same app and the same window, read at the start, must be
        /// in front, and whatever is focused now must not be a protected field or one whose safety is unknown. A click
        /// inside that window chooses where the words go, as it would for a paste of your own.
        func blockReason() -> RecoveryReason? {
            if let target { return target.evidence(forCompatibilityPaste: true).blockReason }
            if let reason = quickBlockReason() { return reason }
            guard let window, let now = AccessibilityTarget.focusedWindow(of: app), CFEqual(now, window) else { return .focusChanged }
            return AccessibilityTarget.pasteBlockWithoutField(in: app)
        }

        /// The checks with no Accessibility request, repeated right before Command-V goes.
        func quickBlockReason() -> RecoveryReason? {
            if IsSecureEventInputEnabled() { return .secureField }
            guard AXIsProcessTrusted() else { return .permissionRequired }
            guard !app.isTerminated, NSApp.keyWindow == nil,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return .focusChanged }
            return nil
        }
    }

    enum Outcome {
        /// Command-V went to the app. `confirmed` when the field's length and selection showed the words arrive; `memory`
        /// only when they also proved where the caret ended, for spacing the next dictation.
        case pasted(written: String, confirmed: Bool, memory: InsertionMemory?, clipboardRestored: Bool)
        /// Nothing was pasted: why, and the same in words for the review page. The words stay with Within.
        case notSent(RecoveryReason, String)
    }

    /// One paste at a time: a second would stage its words over the first's and restore the wrong clipboard.
    private static var inFlight = false
    /// Pastes whose previous clipboard isn't back yet, and what waits for them, such as quitting.
    private static var restoring = 0
    private static var afterRestoring: [() -> Void] = []
    static var restorationPending: Bool { restoring > 0 }
    /// Runs once every staged paste has put the previous clipboard back, at once if none is waiting.
    static func whenRestored(_ action: @escaping () -> Void) {
        if restoring == 0 { action() } else { afterRestoring.append(action) }
    }
    private static func finishRestoring() {
        restoring -= 1
        guard restoring == 0 else { return }
        let waiting = afterRestoring; afterRestoring = []
        waiting.forEach { $0() }
    }
    /// Marks the item Within stages, so it can tell its own item from a copy made meanwhile.
    static let marker = NSPasteboard.PasteboardType("com.madeordinary.within.paste")

    /// How long an app gets to read the clipboard before Within puts the previous contents back, unless the field shows
    /// the words sooner. A preview value still to check across apps; a slow reader would paste the old contents.
    static let readWindow = Duration.milliseconds(700)

    /// Pastes the words with the key that types Command-V in the current layout, then restores the clipboard. The words
    /// are marked transient and concealed for clipboard managers that honor those markers, and kept off Universal
    /// Clipboard. Never presses Return or any other key.
    /// Command, the key, the key's release, then Command's release. Posting only the key with a Command flag left the
    /// window server believing Left Command was still held until the next real key: a later click became a ⌘-click,
    /// and Within's own modifier shortcut saw another key down and wouldn't start (live probe on the Mac mini, Dec 11).
    static func commandShortcut(_ key: CGKeyCode) -> [CGEvent]? {
        let command: CGKeyCode = 55
        guard let commandDown = CGEvent(keyboardEventSource: nil, virtualKey: command, keyDown: true),
              let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false),
              let commandUp = CGEvent(keyboardEventSource: nil, virtualKey: command, keyDown: false) else { return nil }
        commandDown.flags = .maskCommand; keyDown.flags = .maskCommand; keyUp.flags = .maskCommand; commandUp.flags = []
        return [commandDown, keyDown, keyUp, commandUp]
    }
    /// `sent` runs the moment Command-V goes: from then the paste can't be taken back.
    static func perform(text words: String, into destination: Destination, continuing memory: InsertionMemory? = nil,
                        stillCurrent: () -> Bool, sent: () -> Void = {}) async -> Outcome {
        guard !inFlight else { return .notSent(.notAccepted, "Another paste was still finishing. Your words are here.") }
        inFlight = true
        defer { inFlight = false }
        for _ in 0..<100 {
            guard stillCurrent(), !Task.isCancelled else { return .notSent(.focusChanged, "Canceled before paste. Your words are here.") }
            let flags = CGEventSource.flagsState(.combinedSessionState)
            if flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]).isEmpty { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        guard flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]).isEmpty else {
            return .notSent(.notAccepted, "A key was still held, so Within didn’t paste. Your words are here.")
        }
        guard stillCurrent(), !Task.isCancelled else { return .notSent(.focusChanged, "Canceled before paste. Your words are here.") }
        if let reason = destination.blockReason() { return .notSent(reason, Self.explanation(reason)) }
        // Checked before the clipboard is touched: a fixed key code would send another shortcut on some layouts.
        guard let pasteKey = commandVKeyCode() else {
            return .notSent(.notAccepted, "Your keyboard layout has no Command-V key Within can use. Your words are here.")
        }
        let board = NSPasteboard.general
        let saved: Snapshot
        do { saved = try snapshot(board) }
        catch { return .notSent(.notAccepted, "Within couldn’t safely keep what’s on your clipboard, so it didn’t paste. Your words are here.") }
        // The field's length and selection, never its text: to see the words arrive and to space a second dictation.
        let before = destination.target?.snapshot()
        let text = InsertionSpacing.prefix(for: words, after: memory, now: before) + words
        guard stillCurrent(), !Task.isCancelled else { return .notSent(.focusChanged, "Canceled before paste. Your words are here.") }
        if let reason = destination.blockReason() { return .notSent(reason, Self.explanation(reason)) }
        guard let keys = Self.commandShortcut(pasteKey) else {
            return .notSent(.notAccepted, "The paste action wasn’t available. Your words are here.")
        }
        let token = Data(UUID().uuidString.utf8)
        let item = NSPasteboardItem()
        item.setString(text, forType: .string); item.setData(Data(), forType: transient); item.setData(Data(), forType: concealed)
        item.setData(token, forType: marker)
        // Compared right before clearing, so a copy made while Within checked the app isn't erased.
        guard board.changeCount == saved.changeCount else { return .notSent(.notAccepted, "Your clipboard changed before paste. Your words are here.") }
        // Clears the clipboard for this Mac only: the words aren't offered to other devices through Universal Clipboard.
        let clearCount = board.prepareForNewContents(with: .currentHostOnly)
        let lease = ClipboardLease(ownedChangeCount: clearCount)
        // Only Within's own item, unchanged since: a copy made in between is another app's and is left alone.
        let staged = { board.changeCount == clearCount && board.data(forType: marker) == token }
        guard board.writeObjects([item]), staged() else {
            _ = restore(saved, to: board, lease: lease)
            return .notSent(.notAccepted, "Within couldn’t put your words on the clipboard. Check your clipboard; your words are here.")
        }
        // From here the previous clipboard is out until restored; quitting waits for it.
        restoring += 1
        defer { finishRestoring() }
        guard stillCurrent(), !Task.isCancelled else {
            _ = restore(saved, to: board, lease: lease)
            return .notSent(.focusChanged, "Canceled before paste. Your words are here.")
        }
        if let reason = destination.blockReason() {
            _ = restore(saved, to: board, lease: lease)
            return .notSent(reason, Self.explanation(reason))
        }
        // The layout can change while the clipboard is prepared: the key must still type V, right before it's pressed.
        guard commandVKeyCode() == pasteKey else {
            _ = restore(saved, to: board, lease: lease)
            return .notSent(.notAccepted, "Your keyboard layout changed before paste. Your words are here.")
        }
        // The last checks, with no Accessibility request between them and the key: the same app in front, no protected
        // input, and Within's own item still on the clipboard.
        if let reason = destination.quickBlockReason() {
            _ = restore(saved, to: board, lease: lease)
            return .notSent(reason, Self.explanation(reason))
        }
        // Escape held right now means the person is canceling: nothing goes.
        if CGEventSource.keyState(.combinedSessionState, key: 53) {
            _ = restore(saved, to: board, lease: lease)
            return .notSent(.focusChanged, "Canceled before paste. Your words are here.")
        }
        guard staged() else {
            // The marker may only have been slow to read: restoration still checks that the item is Within's own.
            _ = restore(saved, to: board, lease: lease)
            return .notSent(.notAccepted, "Your clipboard changed before paste. Your words are here.")
        }
        let pressed = ContinuousClock.now
        keys.forEach { $0.post(tap: .cghidEventTap) }
        sent()
        // A paste counts as confirmed only when the field, with nothing selected before, grew by exactly the words: a caret
        // move alone could be an arrow key, and a replaced selection could be typing. Then the field has read the
        // clipboard, so it can be restored at once; otherwise the app gets the whole read window, even if the dictation
        // is canceled meanwhile.
        var confirmed = false, proven: InsertionMemory?
        if let target = destination.target, let before, let old = before.characters, before.selectionLength == 0 {
            let settled = await target.settle(before: before, length: text.utf16.count, window: readWindow, stillCurrent: { true })
            confirmed = settled.check == .confirmed && settled.after?.characters == old + text.utf16.count
            proven = confirmed ? settled.after.flatMap { InsertionMemory.proven(inserted: text, before: before, after: $0) } : nil
        }
        if !confirmed { await waitUninterrupted(until: pressed.advanced(by: readWindow)) }
        let restored = restore(saved, to: board, lease: lease)
        return .pasted(written: text, confirmed: confirmed, memory: proven, clipboardRestored: restored)
    }

    /// The review page's words for a refusal found by a destination check.
    static func explanation(_ reason: RecoveryReason) -> String {
        switch reason {
        case .secureField: "A protected field was in front, so Within didn’t paste. Your words are here."
        case .permissionRequired: "Within needs Accessibility access to paste. Your words are here."
        case .unknownSafety: "Within couldn’t tell whether the field in front is protected, so it didn’t paste. Your words are here."
        default: "The app or window in front changed before paste. Your words are here."
        }
    }

    /// A wait a canceled dictation doesn't cut short: restoring the clipboard before the app reads it would paste the
    /// previous contents instead of the words.
    private static func waitUninterrupted(until deadline: ContinuousClock.Instant) async {
        await Task.detached { try? await Task.sleep(until: deadline, clock: .continuous) }.value
    }
}
