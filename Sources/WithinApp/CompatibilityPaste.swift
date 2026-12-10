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
        let original = board.pasteboardItems ?? []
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
        let clearCount = board.clearContents()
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

        /// Nil while the paste may go ahead. With no field, the same app and window must be in front: a click inside
        /// that window chooses where the words go, as it would for a paste of your own.
        func blockReason() -> RecoveryReason? {
            if let target { return target.evidence(forCompatibilityPaste: true).blockReason }
            if IsSecureEventInputEnabled() { return .secureField }
            guard AXIsProcessTrusted() else { return .permissionRequired }
            guard !app.isTerminated, NSApp.keyWindow == nil,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return .focusChanged }
            if let window {
                guard let now = AccessibilityTarget.focusedWindow(of: app), CFEqual(now, window) else { return .focusChanged }
            }
            return nil
        }
    }

    enum Outcome {
        /// Command-V went to the app. `confirmed` when the field's length and selection showed the words arrive; `memory`
        /// only when they also proved where the caret ended, for spacing the next dictation.
        case pasted(written: String, confirmed: Bool, memory: InsertionMemory?, clipboardRestored: Bool)
        /// Nothing was pasted. Why, in words for the review page; the words stay with Within.
        case notSent(String)
    }

    /// How long an app gets to read the clipboard before Within puts the previous contents back, unless the field shows
    /// the words sooner. A preview value still to check across apps; a slow reader would paste the old contents.
    static let readWindow = Duration.milliseconds(700)

    /// Pastes the words with the key that types Command-V in the current layout, then restores the clipboard. The words
    /// are marked transient and concealed for clipboard managers that honor those markers, and kept off Universal
    /// Clipboard. Never presses Return or any other key.
    static func perform(text words: String, into destination: Destination, continuing memory: InsertionMemory? = nil,
                        stillCurrent: () -> Bool) async -> Outcome {
        for _ in 0..<100 {
            guard stillCurrent(), !Task.isCancelled else { return .notSent("Canceled before paste.") }
            let flags = CGEventSource.flagsState(.combinedSessionState)
            if flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]).isEmpty { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        guard flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]).isEmpty else {
            return .notSent("A key was still held, so Within didn’t paste. Your words are here.")
        }
        guard stillCurrent(), !Task.isCancelled, destination.blockReason() == nil else {
            return .notSent("The app or window in front changed before paste. Your words are here.")
        }
        // Checked before the clipboard is touched: a fixed key code would send another shortcut on some layouts.
        guard let pasteKey = commandVKeyCode() else { return .notSent("Your keyboard layout has no Command-V key Within can use. Your words are here.") }
        let board = NSPasteboard.general
        let saved: Snapshot
        do { saved = try snapshot(board) }
        catch { return .notSent("Within couldn’t safely keep what’s on your clipboard, so it didn’t paste. Your words are here.") }
        // The field's length and selection, never its text: to see the words arrive and to space a second dictation.
        let before = destination.target?.snapshot()
        let text = InsertionSpacing.prefix(for: words, after: memory, now: before) + words
        guard stillCurrent(), board.changeCount == saved.changeCount, destination.blockReason() == nil else {
            return .notSent("The app in front or your clipboard changed before paste. Your words are here.")
        }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: pasteKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: pasteKey, keyDown: false) else {
            return .notSent("The paste action wasn’t available. Your words are here.")
        }
        let item = NSPasteboardItem()
        item.setString(text, forType: .string); item.setData(Data(), forType: transient); item.setData(Data(), forType: concealed)
        // Clears the clipboard for this Mac only: the words aren't offered to other devices through Universal Clipboard.
        let clearCount = board.prepareForNewContents(with: .currentHostOnly)
        guard board.changeCount == clearCount else { return .notSent("Your clipboard changed before paste. Your words are here.") }
        guard board.writeObjects([item]) else {
            _ = restore(saved, to: board, lease: .init(ownedChangeCount: clearCount))
            return .notSent("Within couldn’t put your words on the clipboard. Check your clipboard; your words are here.")
        }
        let lease = ClipboardLease(ownedChangeCount: board.changeCount)
        guard stillCurrent(), !Task.isCancelled, destination.blockReason() == nil else {
            _ = restore(saved, to: board, lease: lease)
            return .notSent("The app or window in front changed, so Within didn’t paste. Your words are here.")
        }
        // The layout can change while the clipboard is prepared: the key must still type V, right before it's pressed.
        guard commandVKeyCode() == pasteKey else {
            _ = restore(saved, to: board, lease: lease)
            return .notSent("Your keyboard layout changed before paste. Your words are here.")
        }
        // Another app may have replaced the words on the clipboard meanwhile: paste only what Within put there.
        guard board.changeCount == lease.ownedChangeCount else {
            return .notSent("Your clipboard changed before paste. Your words are here.")
        }
        let pressed = ContinuousClock.now
        down.flags = .maskCommand; up.flags = .maskCommand
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        // A field that shows the words has read the clipboard, so it can be restored at once. Otherwise the app gets the
        // whole read window, even if the dictation is canceled meanwhile.
        var confirmed = false, proven: InsertionMemory?
        if let target = destination.target, let before, !before.isEmpty {
            let settled = await target.settle(before: before, length: text.utf16.count, window: readWindow, stillCurrent: stillCurrent)
            confirmed = settled.check == .confirmed
            proven = settled.after.flatMap { InsertionMemory.proven(inserted: text, before: before, after: $0) }
        }
        if !confirmed { await waitUninterrupted(until: pressed.advanced(by: readWindow)) }
        let restored = restore(saved, to: board, lease: lease)
        return .pasted(written: text, confirmed: confirmed, memory: proven, clipboardRestored: restored)
    }

    /// A wait a canceled dictation doesn't cut short: restoring the clipboard before the app reads it would paste the
    /// previous contents instead of the words.
    private static func waitUninterrupted(until deadline: ContinuousClock.Instant) async {
        await Task.detached { try? await Task.sleep(until: deadline, clock: .continuous) }.value
    }
}
