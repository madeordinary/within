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

    /// Returns an explanation for review. Synthetic key posting cannot confirm
    /// insertion, so this operation never claims success or discards the text.
    static func perform(text: String, target: AccessibilityTarget, stillCurrent: () -> Bool) async -> String {
        for _ in 0..<100 {
            guard stillCurrent(), !Task.isCancelled else { return "Canceled before paste." }
            let flags = CGEventSource.flagsState(.combinedSessionState)
            if flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]).isEmpty { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        guard flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]).isEmpty else { return "Release the shortcut keys, then copy your words when you’re ready." }
        guard stillCurrent(), !Task.isCancelled, target.evidence(forCompatibilityPaste: true).blockReason == nil else { return "The destination changed before paste. Your words stayed here." }
        // Checked before the clipboard is touched: a fixed key code would send another shortcut on some layouts.
        guard let pasteKey = commandVKeyCode() else { return "Your keyboard layout has no Command-V key Within can use. Your words stayed here for manual Copy." }
        let board = NSPasteboard.general
        let saved: Snapshot
        do { saved = try snapshot(board) }
        catch { return "Within couldn’t safely preserve the current clipboard. Your words stayed here for manual Copy." }
        guard stillCurrent(), board.changeCount == saved.changeCount,
              target.evidence(forCompatibilityPaste: true).blockReason == nil else { return "The destination or clipboard changed. Your words stayed here." }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: pasteKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: pasteKey, keyDown: false) else { return "The paste action wasn’t available. Copy your words manually." }
        let item = NSPasteboardItem()
        item.setString(text, forType: .string); item.setData(Data(), forType: transient); item.setData(Data(), forType: concealed)
        let clearCount = board.clearContents()
        guard board.changeCount == clearCount else { return "Your clipboard changed before paste. Your words stayed here." }
        guard board.writeObjects([item]) else {
            _ = restore(saved, to: board, lease: .init(ownedChangeCount: clearCount))
            return "Clipboard preparation failed. Check your clipboard before using Copy."
        }
        let lease = ClipboardLease(ownedChangeCount: board.changeCount)
        guard stillCurrent(), !Task.isCancelled, target.evidence(forCompatibilityPaste: true).blockReason == nil else {
            _ = restore(saved, to: board, lease: lease)
            return "The destination changed. Paste was canceled; your words stayed here."
        }
        // The layout can change while the clipboard is prepared: the key must still type V, right before it's pressed.
        guard commandVKeyCode() == pasteKey else {
            _ = restore(saved, to: board, lease: lease)
            return "Your keyboard layout changed before paste. Paste was canceled; your words stayed here."
        }
        // Another app may have replaced the words on the clipboard meanwhile: paste only what Within put there.
        guard board.changeCount == lease.ownedChangeCount else {
            return "Your clipboard changed before paste. Paste was canceled; your words stayed here."
        }
        down.flags = .maskCommand; up.flags = .maskCommand
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        // A target may read the clipboard asynchronously. This delay is a preview
        // hypothesis to validate in the app matrix, never a success signal.
        try? await Task.sleep(for: .milliseconds(700))
        let restored = restore(saved, to: board, lease: lease)
        return restored
            ? "Paste was attempted. Check the original field before copying to avoid duplicate text. Discard these words if they arrived."
            : "Paste was attempted, but the previous clipboard couldn’t be restored. Check both the original field and clipboard before continuing."
    }
}
