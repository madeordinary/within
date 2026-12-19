import AppKit
import Carbon
import WithinCore

@MainActor
public final class ShortcutManager {
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var handlerInstalled = false
    public var onDown: ((TimeInterval) -> Void)?
    public var onUp: ((TimeInterval) -> Void)?
    public var onTap: ((TimeInterval) -> Void)?
    public var onInterrupted: (() -> Void)?
    public var activationMode: (() -> ActivationMode)?
    private var registrationID: UInt32 = 10
    private var modifierGlobalMonitor: Any?
    private var modifierLocalMonitor: Any?
    private var modifierTimer: Timer?
    private var armTimer: Timer?
    private var modifierGesture = ModifierShortcutGesture()
    private var modifierPressed = false
    private var modifierPressedAt: TimeInterval = 0
    private var modifierKeyDownCounter: UInt32 = 0
    private var modifierMode: ActivationMode = .hold
    private var missingReleaseSince: TimeInterval?
    // Hold arms quickly (180 ms); Hybrid gives a slightly wider tap window (250 ms) before switching to hold-to-talk;
    // Toggle accepts a deliberate solo press up to 600 ms so slow taps work without letting long holds act as taps.
    private var modifierArmDelay: TimeInterval {
        switch modifierMode {
        case .hold: 0.18
        case .hybrid: 0.25
        case .toggle: 0.6
        }
    }
    private var escapeMonitor: Any?
    private var escapeReference: EventHotKeyRef?
    private var onEscape: (() -> Void)?
    /// Insert Last Dictation's shortcut, when the user turned it on.
    public var onInsertLast: (() -> Void)?
    private var insertLastReference: EventHotKeyRef?

    public init() {
        var events = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        handlerInstalled = InstallEventHandler(GetApplicationEventTarget(), { _, event, context -> OSStatus in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                  key.signature == 0x57495448 else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                let owner = Unmanaged<ShortcutManager>.fromOpaque(context).takeUnretainedValue()
                if key.id == 2 {
                    if GetEventKind(event) == UInt32(kEventHotKeyPressed) { owner.onEscape?() }
                } else if key.id == 3 {
                    if GetEventKind(event) == UInt32(kEventHotKeyPressed), owner.insertLastReference != nil { owner.onInsertLast?() }
                } else if key.id == owner.registrationID, owner.reference != nil {
                    if GetEventKind(event) == UInt32(kEventHotKeyPressed) { owner.onDown?(GetEventTime(event)) }
                    else { owner.onUp?(GetEventTime(event)) }
                }
            }
            return noErr
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr
    }
    public func unregisterDictation() {
        registrationID &+= 1
        if let reference { UnregisterEventHotKey(reference); self.reference = nil }
        if let modifierGlobalMonitor { NSEvent.removeMonitor(modifierGlobalMonitor) }
        if let modifierLocalMonitor { NSEvent.removeMonitor(modifierLocalMonitor) }
        modifierGlobalMonitor = nil; modifierLocalMonitor = nil
        stopModifierTimers()
        modifierGesture = ModifierShortcutGesture(); modifierPressed = false; missingReleaseSince = nil
    }
    public func register(_ binding: DictationShortcut) -> Bool {
        unregisterDictation()
        guard binding.isValid else { return false }
        if binding.isModifierOnly {
            let generation = registrationID
            // Do not treat a key already held when editing finishes as a new press.
            modifierPressed = CGEventSource.keyState(.hidSystemState, key: binding.keyCode)
            if modifierPressed { modifierGesture.down(isAlone: false) }
            let events: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
            modifierLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                MainActor.assumeIsolated {
                    if self?.registrationID == generation { self?.handleModifier(event, binding: binding) }
                }
                return event
            }
            if AXIsProcessTrusted() {
                modifierGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
                    MainActor.assumeIsolated {
                        if self?.registrationID == generation { self?.handleModifier(event, binding: binding) }
                    }
                }
            }
            if modifierPressed { armModifierTimer(binding) }
            return modifierGlobalMonitor != nil
        }
        guard handlerInstalled else { return false }
        var flags: UInt32 = 0
        if binding.modifiers & DictationShortcut.command != 0 { flags |= UInt32(cmdKey) }
        if binding.modifiers & DictationShortcut.option != 0 { flags |= UInt32(optionKey) }
        if binding.modifiers & DictationShortcut.control != 0 { flags |= UInt32(controlKey) }
        if binding.modifiers & DictationShortcut.shift != 0 { flags |= UInt32(shiftKey) }
        return RegisterEventHotKey(UInt32(binding.keyCode), flags, EventHotKeyID(signature: 0x57495448, id: registrationID), GetApplicationEventTarget(), 0, &reference) == noErr
    }
    private func modifierIsAlone(_ binding: DictationShortcut) -> Bool {
        let modifierCodes: [CGKeyCode] = [54, 55, 56, 60, 58, 61, 59, 62, 63]
        return modifierCodes.filter { $0 != binding.keyCode }.allSatisfy { !CGEventSource.keyState(.hidSystemState, key: $0) }
    }
    private func noNonModifierKeyDown(excluding keyCode: UInt16) -> Bool {
        let modifierCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
        return (UInt16(0)...126).filter { $0 != keyCode && !modifierCodes.contains($0) }
            .allSatisfy { !CGEventSource.keyState(.hidSystemState, key: $0) }
    }
    private static func hidKeyDownCount() -> UInt32 {
        CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)
    }
    // Per-event side bits from IOKit/hidsystem/IOLLEvent.h. The aggregate Control bit cannot distinguish
    // releasing Right Control while Left Control is held; when neither side bit is set (remapped Caps Lock→Control,
    // Karabiner, QMK, KVMs), fall back to the aggregate modifier flag ONLY for `eventKeyCode` (or when `eventKeyCode`
    // is omitted) so the opposite side of the same modifier pair is never misreported as a second held modifier.
    public static func modifierIsDown(keyCode: UInt16, eventFlags: UInt, eventKeyCode: UInt16? = nil) -> Bool {
        let masks: [UInt16: UInt] = [59: 0x1, 56: 0x2, 60: 0x4, 55: 0x8, 54: 0x10, 58: 0x20, 61: 0x40, 62: 0x2000]
        guard let mask = masks[keyCode] else { return false }
        if eventFlags & mask != 0 { return true }
        let pair: (UInt, NSEvent.ModifierFlags) = switch keyCode {
        case 59, 62: (0x1 | 0x2000, .control)
        case 56, 60: (0x2 | 0x4, .shift)
        case 55, 54: (0x8 | 0x10, .command)
        case 58, 61: (0x20 | 0x40, .option)
        default: (0, [])
        }
        guard eventFlags & pair.0 == 0, NSEvent.ModifierFlags(rawValue: eventFlags).contains(pair.1) else { return false }
        return eventKeyCode == nil || eventKeyCode == keyCode
    }

    /// True only for bare Escape with no modifier keys held. Shared across both local and global monitors.
    public static func isBareEscape(_ event: NSEvent) -> Bool {
        event.keyCode == 53 && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
    }
    private func armModifierTimer(_ binding: DictationShortcut) {
        stopModifierTimers()
        // Only polls during the selected key press. No idle keyboard polling.
        let generation = registrationID
        let timer = Timer(timeInterval: modifierMode == .toggle ? 0.05 : 0.03, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.registrationID == generation { self?.pollModifier(binding) }
            }
        }
        modifierTimer = timer; RunLoop.main.add(timer, forMode: .common)
        // One extra check just after the guard ends, so a hold/hybrid starts promptly rather than on the next poll.
        guard modifierGesture.isArmed, modifierMode != .toggle else { return }
        let remaining = max(0, modifierPressedAt + modifierArmDelay - ProcessInfo.processInfo.systemUptime) + 0.002
        let deadline = Timer(fire: Date().addingTimeInterval(remaining), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.registrationID == generation { self?.pollModifier(binding) }
            }
        }
        armTimer = deadline; RunLoop.main.add(deadline, forMode: .common)
    }
    private func stopModifierTimers() {
        modifierTimer?.invalidate(); modifierTimer = nil
        armTimer?.invalidate(); armTimer = nil
    }
    private func handleModifier(_ event: NSEvent, binding: DictationShortcut) {
        guard !IsSecureEventInputEnabled() else { resetModifier(); return }
        if event.type != .flagsChanged {
            // Trackpad scroll momentum from an earlier gesture never counts as an intentional shortcut combo.
            if event.type == .scrollWheel, !event.momentumPhase.isEmpty { return }
            // Clicks and scrolling block a modifier press only while arming (e.g. Option-click, Ctrl-scroll zoom).
            // Once recording is active, scrolling or clicking a document never cancels and discards speech.
            if event.type == .keyDown {
                if modifierGesture.isArmed { modifierGesture.interruptIfArming() }
            } else {
                modifierGesture.interruptIfArming()
            }
            return
        }
        let down = Self.modifierIsDown(keyCode: binding.keyCode, eventFlags: event.modifierFlags.rawValue, eventKeyCode: event.keyCode)
        if event.keyCode != binding.keyCode {
            // Read the event itself: a quick second modifier may already be up
            // in hardware by the time its queued flagsChanged event is delivered.
            let otherHeld = [UInt16(54), 55, 56, 60, 58, 61, 59, 62].contains {
                $0 != binding.keyCode && Self.modifierIsDown(keyCode: $0, eventFlags: event.modifierFlags.rawValue, eventKeyCode: event.keyCode)
            }
            if modifierPressed && (otherHeld || event.modifierFlags.contains(.function)) {
                // While arming, a second modifier turns this into a normal shortcut combo; once active, don't discard speech.
                modifierGesture.interruptIfArming()
            }
            return
        }
        if down && !modifierPressed {
            modifierPressed = true; modifierPressedAt = event.timestamp
            modifierKeyDownCounter = Self.hidKeyDownCount()
            modifierMode = activationMode?() ?? .hold; missingReleaseSince = nil
            // Don't arm if a mouse button is already held (e.g. Option-drag).
            let noMouseHeld = NSEvent.pressedMouseButtons == 0
            let noOtherKey = noNonModifierKeyDown(excluding: binding.keyCode)
            // The event's own flags too: a modifier held when it was pressed may be up in hardware by the time a busy
            // main thread delivers it, and a quick Shift-tap of the key must not count as the key alone.
            let own: NSEvent.ModifierFlags = switch binding.keyCode { case 59, 62: .control; case 58, 61: .option; case 55, 54: .command; default: .shift }
            let otherInEvent = [UInt16(54), 55, 56, 60, 58, 61, 59, 62].contains {
                $0 != binding.keyCode && Self.modifierIsDown(keyCode: $0, eventFlags: event.modifierFlags.rawValue, eventKeyCode: event.keyCode)
            } || event.modifierFlags.contains(.function)
                || !event.modifierFlags.intersection([.shift, .control, .option, .command]).subtracting(own).isEmpty
            modifierGesture.down(isAlone: noMouseHeld && modifierIsAlone(binding) && noOtherKey && !otherInEvent)
            armModifierTimer(binding)
        } else if !down && modifierPressed {
            modifierPressed = false; stopModifierTimers()
            // System hotkeys (⌘Tab, Spotlight, Mission Control) are consumed before AppKit monitors see them,
            // but still increment the HID keyDown counter; block taps/arming if any key was pressed during the hold.
            if modifierGesture.isArmed && (Self.hidKeyDownCount() != modifierKeyDownCounter || !noNonModifierKeyDown(excluding: binding.keyCode)) {
                modifierGesture.interruptIfArming()
            }
            // For hold/hybrid, if the main thread was busy past armDelay, upgrade to hold before releasing.
            // For toggle, any clean solo press up to 600 ms toggles on release.
            if modifierGesture.isArmed && event.timestamp - modifierPressedAt >= modifierArmDelay {
                if modifierMode == .toggle { modifierGesture.interruptIfArming() }
                else { _ = modifierGesture.activateIfStillHeld() }
            }
            emit(modifierGesture.up(), at: event.timestamp)
        }
    }
    private func pollModifier(_ binding: DictationShortcut) {
        guard modifierPressed else { return }
        guard !IsSecureEventInputEnabled() else { resetModifier(); return }
        if !CGEventSource.keyState(.hidSystemState, key: binding.keyCode) {
            // Give the already-queued release event a bounded chance to deliver a tap.
            if modifierGesture.isArmed {
                if missingReleaseSince == nil { missingReleaseSince = ProcessInfo.processInfo.systemUptime }
                if ProcessInfo.processInfo.systemUptime - missingReleaseSince! < 0.3 { return }
            }
            modifierPressed = false; stopModifierTimers()
            // A missed release can stop a hold, but cannot start a new toggle recording.
            emit(modifierGesture.up(observed: false))
        } else if modifierGesture.isArmed && (!modifierIsAlone(binding) || Self.hidKeyDownCount() != modifierKeyDownCounter || !noNonModifierKeyDown(excluding: binding.keyCode)) {
            modifierGesture.interruptIfArming()
        } else if modifierMode != .toggle, ProcessInfo.processInfo.systemUptime - modifierPressedAt >= modifierArmDelay {
            emit(modifierGesture.activateIfStillHeld())
        }
    }
    private func resetModifier() {
        stopModifierTimers()
        emit(modifierGesture.interrupt()); modifierGesture = ModifierShortcutGesture(); modifierPressed = false
    }
    private func emit(_ action: ModifierShortcutAction?, at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        switch action {
        case .press: if modifierMode == .hold || modifierMode == .hybrid { onDown?(modifierPressedAt) }
        case .release: onUp?(timestamp)
        case .tap: if modifierMode == .toggle || modifierMode == .hybrid { onTap?(modifierPressedAt) }
        case .cancel: onInterrupted?()
        case nil: break
        }
    }
    public func isHeld(_ binding: DictationShortcut) -> Bool {
        guard CGEventSource.keyState(.hidSystemState, key: binding.keyCode) else { return false }
        // Only this manager owns modifier interruption/cancellation. The hold
        // watchdog must not race it by transcribing on an extra modifier.
        if binding.isModifierOnly { return true }
        let flags = Self.modifiers(CGEventSource.flagsState(.hidSystemState))
        return flags & binding.modifiers == binding.modifiers
    }
    public static func modifiers(_ flags: CGEventFlags) -> UInt8 {
        var value: UInt8 = 0
        if flags.contains(.maskCommand) { value |= DictationShortcut.command }
        if flags.contains(.maskAlternate) { value |= DictationShortcut.option }
        if flags.contains(.maskControl) { value |= DictationShortcut.control }
        if flags.contains(.maskShift) { value |= DictationShortcut.shift }
        return value
    }
    public func chordState(_ binding: DictationShortcut, source: CGEventSourceStateID = .hidSystemState) -> ShortcutChordState {
        // The release watchdog needs hardware state, not the session table
        // that also combines events posted by software.
        let flags = CGEventSource.flagsState(source)
        return ShortcutChordState(controlHeld: flags.contains(.maskControl), shiftHeld: flags.contains(.maskShift),
            triggerHeld: CGEventSource.keyState(source, key: binding.keyCode))
    }
    public func monitorEscape(_ action: @escaping () -> Void) {
        stopEscapeMonitor()
        onEscape = action
        if RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: 0x57495448, id: 2), GetApplicationEventTarget(), 0, &escapeReference) == noErr { return }
        guard AXIsProcessTrusted() else { return }
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            // Only bare Escape cancels dictation; ignore Cmd+Opt+Esc and other modified Escapes.
            if Self.isBareEscape(event) {
                MainActor.assumeIsolated { action() }
            }
        }
    }
    public func stopEscapeMonitor() {
        if let escapeReference { UnregisterEventHotKey(escapeReference); self.escapeReference = nil }
        onEscape = nil
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }
    /// Control–Command and the key that types "v" in the current layout, registered exclusively: it fails when another
    /// app already owns the key, and no app can share it afterwards, so one press never reaches two apps.
    public func registerInsertLast(keyCode: CGKeyCode) -> Bool {
        unregisterInsertLast()
        guard RegisterEventHotKey(UInt32(keyCode), UInt32(controlKey | cmdKey), EventHotKeyID(signature: 0x57495448, id: 3),
                                  GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &insertLastReference) == noErr else {
            insertLastReference = nil; return false
        }
        return true
    }
    public func unregisterInsertLast() {
        if let insertLastReference { UnregisterEventHotKey(insertLastReference); self.insertLastReference = nil }
    }
    /// The Carbon event handler holds an unretained pointer to this manager, so it must never outlive it.
    isolated deinit { shutdown() }
    public func shutdown() {
        stopEscapeMonitor(); unregisterInsertLast()
        unregisterDictation()
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }
}
