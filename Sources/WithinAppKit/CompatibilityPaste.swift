import AppKit
import Carbon
import WithinCore

@MainActor
public final class CompatibilityPaste {
    public struct SavedItem {
        public let representations: [(NSPasteboard.PasteboardType, Data)]
        public init(representations: [(NSPasteboard.PasteboardType, Data)]) { self.representations = representations }
    }
    public enum Failure: Error { case cannotPreserve, changed, writeFailed }
    /// `isPrivate`: the clipboard held content marked concealed or transient, such as a copied password. It is never
    /// read, and after the paste the clipboard is cleared rather than given it back.
    public struct Snapshot {
        public let items: [SavedItem]
        public let changeCount: Int
        public var isPrivate: Bool
        public init(items: [SavedItem], changeCount: Int, isPrivate: Bool = false) {
            self.items = items; self.changeCount = changeCount; self.isPrivate = isPrivate
        }
    }
    public static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    public static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    public static let clipboardNotRestored = "Within couldn’t put your previous clipboard back."

    /// 32 MiB ceiling preserves Retina screenshots (`public.tiff` / `public.png`) while still bounding memory.
    public static let maxSnapshotBytes = 33_554_432

    public static func snapshot(_ board: NSPasteboard) throws -> Snapshot {
        let changeCount = board.changeCount
        // Nil is a read error, not an empty clipboard: clearing it would lose what's there.
        guard let original = board.pasteboardItems else { throw Failure.cannotPreserve }
        if PasteFallback.clipboardIsPrivate(types: original.flatMap { $0.types.map(\.rawValue) } + (board.types ?? []).map(\.rawValue)) {
            guard board.changeCount == changeCount else { throw Failure.changed }
            return Snapshot(items: [], changeCount: changeCount, isPrivate: true)
        }
        guard original.count <= 128 else { throw Failure.cannotPreserve }
        var bytes = 0
        var items: [SavedItem] = []
        for item in original {
            guard item.types.count <= 64 else { throw Failure.cannotPreserve }
            var representations: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                // Refuse automatic clipboard replacement unless every advertised representation can be preserved whole.
                guard let data = item.data(forType: type) else { throw Failure.cannotPreserve }
                bytes += data.count
                guard bytes <= maxSnapshotBytes else { throw Failure.cannotPreserve }
                representations.append((type, data))
            }
            items.append(.init(representations: representations))
        }
        guard board.changeCount == changeCount else { throw Failure.changed }
        return Snapshot(items: items, changeCount: changeCount)
    }

    /// What became of the previous clipboard: put back, left alone because something newer was copied, cleared because it
    /// was private, or not put back whole.
    public enum Restoration: String { case restored, superseded, privateCleared, failed }
    public static func restore(_ snapshot: Snapshot, to board: NSPasteboard, lease: ClipboardLease) -> Restoration {
        guard lease.mayRestore(currentChangeCount: board.changeCount) else { return .superseded } // Respect a newer copy.
        // For this Mac only: whether the previous contents could go to other devices isn't known, so they don't.
        let clearCount = board.prepareForNewContents(with: .currentHostOnly)
        // A private clipboard stays cleared: putting a password back would outlast the clear its app scheduled.
        guard !snapshot.isPrivate else { return .privateCleared }
        var whole = true
        let items = snapshot.items.map { saved -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in saved.representations where !item.setData(data, forType: type) { whole = false }
            return item
        }
        guard board.changeCount == clearCount else { return .superseded }
        return (items.isEmpty || board.writeObjects(items)) && whole ? .restored : .failed
    }

    private enum LayoutLookup { case found(CGKeyCode), unmapped, noLayoutData }

    /// The key that types "v" with Command held in the current keyboard layout: key code 9 on QWERTY, 47 on Dvorak,
    /// 9 again on "Dvorak – QWERTY ⌘". Only when the active input source has no layout data of its own (such as some
    /// CJK input methods) does this fall back to the ASCII-capable layout macOS uses for shortcuts. A readable layout
    /// with no safe Command-V mapping returns nil instead of guessing another layout's physical key.
    public static func commandVKeyCode() -> CGKeyCode? {
        for copy in [TISCopyCurrentKeyboardLayoutInputSource, TISCopyCurrentASCIICapableKeyboardLayoutInputSource] {
            guard let source = copy()?.takeRetainedValue() else { continue }
            // The layout data belongs to the input source, which must outlive every read of it.
            let lookup: LayoutLookup = withExtendedLifetime(source) {
                guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return .noLayoutData }
                guard let code = keyCode(typing: "v", withCommand: true, layout: Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()) else {
                    return .unmapped
                }
                return .found(code)
            }
            switch lookup {
            case .found(let code): return code
            case .unmapped: return nil
            case .noLayoutData: continue
            }
        }
        return nil
    }

    /// Keys whose code an app may act on directly, whatever a layout maps them to: Return, Tab, Space, Delete, Escape,
    /// keypad Enter, Forward Delete and the arrows. A paste never presses one of them.
    public static let actionKeys: Set<Int> = [36, 48, 49, 51, 53, 76, 117, 123, 124, 125, 126]

    /// The first key code, 0–127, whose character in this layout is `character` (letter case ignored), typed without
    /// starting a dead-key sequence. Action keys are skipped.
    public static func keyCode(typing character: Character, withCommand: Bool, layout: CFData) -> CGKeyCode? {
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
    @MainActor public struct Destination {
        public let app: NSRunningApplication
        /// The app's focused window at the start, when it could be read: the paste needs that same window in front.
        public let window: AXUIElement?
        /// The field Within found, when there is one. Its length and selection, never its text, confirm the paste.
        public let target: AccessibilityTarget?

        public init(target: AccessibilityTarget) { app = target.application; window = target.window; self.target = target }
        public init(app: NSRunningApplication, window: AXUIElement?) { self.app = app; self.window = window; target = nil }

        /// Nil while the paste may go ahead. With no field, the same app and the same window, read at the start, must be
        /// in front, and whatever is focused now must not be a protected field or one whose safety is unknown. A click
        /// inside that window chooses where the words go, as it would for a paste of your own.
        public func blockReason() -> RecoveryReason? {
            if let target { return target.evidence(forCompatibilityPaste: true).blockReason }
            if let reason = quickBlockReason() { return reason }
            guard let window, let now = AccessibilityTarget.focusedWindow(of: app), CFEqual(now, window) else { return .focusChanged }
            return AccessibilityTarget.pasteBlockWithoutField(in: app)
        }

        /// One quick read of what's focused, right before Command-V: the same window, and with a field, the same field.
        /// A slow check before it can't then let a click into another field take the words.
        public func focusStillSame() -> Bool {
            if let target { return target.focusUnchanged() }
            guard let window, let now = AccessibilityTarget.focusedWindow(of: app) else { return false }
            return CFEqual(now, window)
        }

        /// The checks with no Accessibility request, repeated right before Command-V goes.
        public func quickBlockReason() -> RecoveryReason? {
            if IsSecureEventInputEnabled() { return .secureField }
            guard AXIsProcessTrusted() else { return .permissionRequired }
            guard !app.isTerminated, NSApp.keyWindow == nil,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return .focusChanged }
            return nil
        }
    }

    public enum RestorationState: Equatable { case restored, pending, failed }

    public enum Outcome {
        /// Command-V went to the app. `confirmed` when the field's length and selection showed the words arrive;
        /// `readObserved` when a pasteboard read occurred at or after Command-V (or the field confirmed); `memory` only
        /// when the snapshots also proved where the caret ended, for spacing the next dictation.
        case pasted(written: String, confirmed: Bool, readObserved: Bool, memory: InsertionMemory?, restoration: RestorationState)
        /// Nothing was pasted: why, and the same in words for the review page. The words stay with Within.
        case notSent(RecoveryReason, String)
    }

    /// One paste at a time: a second waits for any pending restoration before touching the clipboard.
    private static var inFlight = false
    /// Background task finishing a prior paste's clipboard restoration after the words were already read.
    private static var pendingRestorationTask: Task<Void, Never>?
    /// Pastes whose previous clipboard isn't back yet, and what waits for them, such as quitting.
    private static var restoring = 0
    private static var afterRestoring: [() -> Void] = []
    public static var restorationPending: Bool { restoring > 0 }
    /// Runs once every staged paste has put the previous clipboard back, at once if none is waiting.
    public static func whenRestored(_ action: @escaping () -> Void) {
        if restoring == 0 { action() } else { afterRestoring.append(action) }
    }
    private static func finishRestoring() {
        restoring -= 1
        guard restoring == 0 else { return }
        let waiting = afterRestoring; afterRestoring = []
        // Defer waiters onto the next main-actor turn so `perform`'s caller finishes delivery/History accounting first.
        guard !waiting.isEmpty else { return }
        Task { @MainActor in waiting.forEach { $0() } }
    }
    /// Marks the item Within stages, so it can tell its own item from a copy made meanwhile.
    public static let marker = NSPasteboard.PasteboardType("com.madeordinary.within.paste")

    /// How long the field gets to show the words, when Within can see it. When it can't, the previous clipboard goes back
    /// once the app has read the words (`PasteReadWait`).
    public static let readWindow = Duration.milliseconds(700)
    /// Content-free timing of the last paste, for the insertion probe: whether an app read the words before or after
    /// Command-V, and when the previous clipboard went back.
    public struct Timing {
        public let readBeforePress: Bool
        public let readAfterPressMs: Int?
        public let restoredAfterMs: Int
        public let restoration: Restoration
    }
    public private(set) static var lastTiming: Timing?
    /// Any key besides Caps Lock held right now: a modifier, or the paste key itself.
    public static func keysHeld(pasteKey: CGKeyCode) -> Bool {
        let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]
        return !CGEventSource.flagsState(.combinedSessionState).intersection(modifiers).isEmpty
            || !CGEventSource.flagsState(.hidSystemState).intersection(modifiers).isEmpty
            || CGEventSource.keyState(.hidSystemState, key: pasteKey)
    }

    /// Pastes the words with the key that types Command-V in the current layout, then restores the clipboard. The words
    /// are marked transient and concealed for clipboard managers that honor those markers, and kept off Universal
    /// Clipboard. Never presses Return or any other key.
    /// Command, the key, the key's release, then Command's release. Posting only the key with a Command flag left the
    /// window server believing Left Command was still held until the next real key: a later click became a ⌘-click,
    /// and Within's own modifier shortcut saw another key down and wouldn't start (live probe on the Mac mini, Dec 11).
    public static func commandShortcut(_ key: CGKeyCode) -> [CGEvent]? {
        let command: CGKeyCode = 55
        guard let commandDown = CGEvent(keyboardEventSource: nil, virtualKey: command, keyDown: true),
              let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false),
              let commandUp = CGEvent(keyboardEventSource: nil, virtualKey: command, keyDown: false) else { return nil }
        commandDown.flags = .maskCommand; keyDown.flags = .maskCommand; keyUp.flags = .maskCommand; commandUp.flags = []
        return [commandDown, keyDown, keyUp, commandUp]
    }
    /// `sent` runs the moment Command-V goes: from then the paste can't be taken back.
    /// When `waitForRestoration` is false (default for dictation), returns as soon as the field confirms or an app
    /// reads the staged words, while clipboard restoration finishes in the background so back-to-back dictation stays snappy.
    public static func perform(text words: String, into destination: Destination, continuing memory: InsertionMemory? = nil,
                        stillCurrent: () -> Bool, sent: () -> Void = {},
                        waitForRestoration: Bool = false,
                        onRestoreFailed: (@MainActor () -> Void)? = nil) async -> Outcome {
        // If a previous paste is still finishing its background clipboard restore, let it complete first.
        if let pending = pendingRestorationTask {
            await pending.value
            guard stillCurrent(), !Task.isCancelled else { return .notSent(.focusChanged, "Canceled before paste. Your words are here.") }
        }
        guard !inFlight else { return .notSent(.notAccepted, "Another paste was still finishing. Your words are here.") }
        inFlight = true
        defer { inFlight = false }
        // Checked before the clipboard is touched: a fixed key code would send another shortcut on some layouts.
        guard let pasteKey = commandVKeyCode() else {
            return .notSent(.notAccepted, "Your keyboard layout has no Command-V key Within can use. Your words are here.")
        }
        // Waits for the shortcut's keys to be released, including V after ⌃⌘V.
        for _ in 0..<100 {
            guard stillCurrent(), !Task.isCancelled else { return .notSent(.focusChanged, "Canceled before paste. Your words are here.") }
            if !Self.keysHeld(pasteKey: pasteKey) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard !Self.keysHeld(pasteKey: pasteKey) else {
            return .notSent(.notAccepted, "A key was still held, so Within didn’t paste. Your words are here.")
        }
        guard stillCurrent(), !Task.isCancelled else { return .notSent(.focusChanged, "Canceled before paste. Your words are here.") }
        if let reason = destination.blockReason() { return .notSent(reason, Self.explanation(reason)) }
        let board = NSPasteboard.general
        let saved: Snapshot
        do { saved = try snapshot(board) }
        catch { return .notSent(.notAccepted, "Within couldn’t safely keep what’s on your clipboard, so it didn’t paste. Your words are here.") }
        // The field's length and selection, never its text: to see the words arrive and to space a second dictation.
        let before = destination.target?.snapshot()
        let text = InsertionSpacing.prefix(for: words, after: memory, now: before) + words
        guard stillCurrent(), !Task.isCancelled else { return .notSent(.focusChanged, "Canceled before paste. Your words are here.") }
        // Run slow AX checks BEFORE touching the general clipboard so an aborted paste never wipes a private clipboard.
        if let reason = destination.blockReason() { return .notSent(reason, Self.explanation(reason)) }
        guard destination.focusStillSame() else { return .notSent(.focusChanged, Self.explanation(.focusChanged)) }
        guard commandVKeyCode() == pasteKey else { return .notSent(.notAccepted, "Your keyboard layout changed before paste. Your words are here.") }
        if let reason = destination.quickBlockReason() { return .notSent(reason, Self.explanation(reason)) }
        if CGEventSource.keyState(.combinedSessionState, key: 53) { return .notSent(.focusChanged, "Canceled before paste. Your words are here.") }
        if Self.keysHeld(pasteKey: pasteKey) { return .notSent(.notAccepted, "A key was pressed just before paste, so Within didn’t paste. Your words are here.") }
        guard let keys = Self.commandShortcut(pasteKey) else {
            return .notSent(.notAccepted, "The paste action wasn’t available. Your words are here.")
        }
        let token = Data(UUID().uuidString.utf8)
        let item = NSPasteboardItem()
        // The words are handed over only when an app asks for them, so Within knows when the paste has read them.
        let offered = OfferedWords(text)
        guard item.setDataProvider(offered, forTypes: [.string]),
              item.setData(Data(), forType: transient),
              item.setData(Data(), forType: concealed),
              item.setData(token, forType: marker) else {
            return .notSent(.notAccepted, "Within couldn’t put your words on the clipboard. Your words are here.")
        }
        // Compared right before clearing, so a copy made while Within checked the app isn't erased.
        guard board.changeCount == saved.changeCount else { return .notSent(.notAccepted, "Your clipboard changed before paste. Your words are here.") }
        // Clears the clipboard for this Mac only: the words aren't offered to other devices through Universal Clipboard.
        let clearCount = board.prepareForNewContents(with: .currentHostOnly)
        let lease = ClipboardLease(ownedChangeCount: clearCount)
        // Only Within's own item, unchanged since: a copy made in between is another app's and is left alone.
        let staged = { board.changeCount == clearCount && board.data(forType: marker) == token }
        // Nothing went: the previous clipboard goes back, and the reason says so when it couldn't, or when it held
        // private content, which is cleared rather than put back.
        func notSent(_ reason: RecoveryReason, _ detail: String) -> Outcome {
            switch restore(saved, to: board, lease: lease) {
            case .restored, .superseded: return .notSent(reason, detail)
            case .privateCleared: return .notSent(reason, detail + " " + Self.privateClipboardCleared)
            case .failed: return .notSent(reason, detail + " " + Self.clipboardNotRestored)
            }
        }
        guard board.writeObjects([item]), staged() else {
            return notSent(.notAccepted, "Within couldn’t put your words on the clipboard. Your words are here.")
        }
        // From here the previous clipboard is out until restored; quitting waits for it.
        restoring += 1
        var handedOffRestoration = false
        defer { if !handedOffRestoration { finishRestoring() } }
        guard stillCurrent(), !Task.isCancelled else { return notSent(.focusChanged, "Canceled before paste. Your words are here.") }
        // Final focus, layout, and fast checks right before marking irreversible and posting Command-V so a same-app
        // window/field switch or layout change during staging cannot redirect the paste.
        guard destination.focusStillSame() else { return notSent(.focusChanged, Self.explanation(.focusChanged)) }
        guard commandVKeyCode() == pasteKey else { return notSent(.notAccepted, "Your keyboard layout changed before paste. Your words are here.") }
        if let reason = destination.quickBlockReason() { return notSent(reason, Self.explanation(reason)) }
        if CGEventSource.keyState(.combinedSessionState, key: 53) { return notSent(.focusChanged, "Canceled before paste. Your words are here.") }
        guard staged() else { return notSent(.notAccepted, "Your clipboard changed before paste. Your words are here.") }
        if Self.keysHeld(pasteKey: pasteKey) { return notSent(.notAccepted, "A key was pressed just before paste, so Within didn’t paste. Your words are here.") }
        let pressed = ContinuousClock.now
        // Transition to irreversible delivery BEFORE posting Command-down, and post all four balanced key events
        // synchronously without yielding the main actor so cancel/Escape/focus switches cannot interleave mid-chord.
        sent()
        for (index, event) in keys.enumerated() {
            event.post(tap: .cghidEventTap)
            if index + 1 < keys.count { usleep(1_000) }
        }
        // A paste counts as confirmed when the field, with nothing selected before, grew by exactly the words.
        // Only verified typing targets (e.g. Claude's empty-paragraph box) receive the 1-char empty-paragraph allowance.
        var confirmed = false, proven: InsertionMemory?
        if let target = destination.target, let before, let old = before.characters, before.selectionLength == 0 {
            let emptyParagraph = target.typesInstead
            let settled = await target.settle(before: before, length: text.utf16.count, window: readWindow,
                                              emptyParagraph: emptyParagraph, stillCurrent: { true })
            let matchesLength = settled.after?.characters == old + text.utf16.count
                || (emptyParagraph && old == 1 && before.selectionLocation == 0 && settled.after?.characters == text.utf16.count)
            confirmed = settled.check == .confirmed && matchesLength
            proven = confirmed ? settled.after.flatMap { InsertionMemory.proven(inserted: text, before: before, after: $0) } : nil
        }
        if confirmed || waitForRestoration {
            if !confirmed { await waitForRead(of: offered, pressed: pressed) }
            let restoration = restore(saved, to: board, lease: lease)
            let reads = offered.readTimes()
            let readAfterPress = reads.contains { $0 >= pressed }
            lastTiming = Timing(readBeforePress: reads.contains { $0 < pressed },
                                readAfterPressMs: reads.first { $0 >= pressed }.map { Int(pressed.duration(to: $0) / .milliseconds(1)) },
                                restoredAfterMs: Int(pressed.duration(to: .now) / .milliseconds(1)), restoration: restoration)
            withExtendedLifetime(offered) {}
            return .pasted(written: text, confirmed: confirmed, readObserved: confirmed || readAfterPress,
                           memory: proven, restoration: restoration == .failed ? .failed : .restored)
        }
        // Unconfirmed paste: wait only until a clipboard read occurs AT OR AFTER Command-V (ignoring pre-press
        // clipboard-manager reads) or the read window expires.
        let readAfterPress = await waitForReadAfterPress(of: offered, pressed: pressed)
        if !readAfterPress {
            // No app read the staged words after Command-V across the entire wait: restore now and surface uncertainty.
            let restoration = restore(saved, to: board, lease: lease)
            let reads = offered.readTimes()
            lastTiming = Timing(readBeforePress: reads.contains { $0 < pressed },
                                readAfterPressMs: nil,
                                restoredAfterMs: Int(pressed.duration(to: .now) / .milliseconds(1)), restoration: restoration)
            withExtendedLifetime(offered) {}
            return .pasted(written: text, confirmed: false, readObserved: false,
                           memory: nil, restoration: restoration == .failed ? .failed : .restored)
        }
        // A post-key read arrived: finish the PasteReadWait lease and restore on a detached background task (still keeping
        // `restoring` active for quit safety and serialized ahead of any next paste).
        handedOffRestoration = true
        pendingRestorationTask = Task { @MainActor in
            defer {
                Self.pendingRestorationTask = nil
                Self.finishRestoring()
            }
            await Self.waitForRead(of: offered, pressed: pressed)
            let restoration = Self.restore(saved, to: board, lease: lease)
            let reads = offered.readTimes()
            Self.lastTiming = Timing(readBeforePress: reads.contains { $0 < pressed },
                                     readAfterPressMs: reads.first { $0 >= pressed }.map { Int(pressed.duration(to: $0) / .milliseconds(1)) },
                                     restoredAfterMs: Int(pressed.duration(to: .now) / .milliseconds(1)), restoration: restoration)
            withExtendedLifetime(offered) {}
            if restoration == .failed { onRestoreFailed?() }
        }
        return .pasted(written: text, confirmed: false, readObserved: true, memory: nil, restoration: .pending)
    }

    public static let privateClipboardCleared = "Your clipboard held private or temporary content, so Within cleared it rather than put it back."
    /// The review page's words for a refusal found by a destination check.
    public static func explanation(_ reason: RecoveryReason) -> String {
        switch reason {
        case .secureField: "A protected field was in front, so Within didn’t paste. Your words are here."
        case .permissionRequired: "Within needs Accessibility access to paste. Your words are here."
        case .unknownSafety: "Within couldn’t tell whether the field in front is protected, so it didn’t paste. Your words are here."
        default: "The app or window in front changed before paste. Your words are here."
        }
    }

    /// Waits until an app reads the staged words at or after `pressed` (returning true right away) or the wait expires.
    /// Reads observed before `pressed` (such as a clipboard manager polling right after staging) do not count as a paste read.
    private static func waitForReadAfterPress(of offered: OfferedWords, pressed: ContinuousClock.Instant) async -> Bool {
        await Task.detached {
            let deadline = pressed.advanced(by: PasteReadWait.longest)
            while true {
                let reads = offered.readTimes()
                if reads.contains(where: { $0 >= pressed }) { return true }
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(15))
            }
        }.value
    }

    /// Waits until an app has read the words, or the longest wait. A canceled dictation doesn't cut it short: restoring the
    /// clipboard before the app reads it would paste the previous contents instead of the words.
    private static func waitForRead(of offered: OfferedWords, pressed: ContinuousClock.Instant) async {
        await Task.detached {
            while true {
                let reads = offered.readTimes()
                let deadline = PasteReadWait.restoreAt(pressed: pressed, readBeforePress: reads.contains { $0 < pressed },
                                                       readAfterPress: reads.first { $0 >= pressed })
                if ContinuousClock.now >= deadline { return }
                try? await Task.sleep(for: .milliseconds(15))
            }
        }.value
    }
}

/// The staged words, handed to an app only when it asks. Records when each read happened, never which app or what for.
public final class OfferedWords: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let text: String
    private let lock = NSLock()
    private var reads: [ContinuousClock.Instant] = []
    public init(_ text: String) { self.text = text }
    public func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if item.setString(text, forType: type) {
            lock.withLock { reads.append(.now) }
        }
    }
    public func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {}
    public func readTimes() -> [ContinuousClock.Instant] { lock.withLock { reads } }
}
