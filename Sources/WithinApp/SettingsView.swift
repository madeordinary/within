import AppKit
import SwiftUI
import WithinAppKit
import WithinCore

struct MicrophoneControls: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meter: RecordingMeter
    init(model: AppModel) { self.model = model; self.meter = model.meter }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Picker("Microphone", selection: $model.microphoneUID) {
                    Text(model.defaultInputDevice.map { "System default (\($0.name))" } ?? "System default").tag("")
                    ForEach(model.devices) { Text($0.name).tag($0.id) }
                    if !model.microphoneUID.isEmpty && !model.selectedInputAvailable {
                        Text("Selected microphone unavailable").tag(model.microphoneUID)
                    }
                }.disabled(model.workerBusy || model.phase != .ready || model.isTestingMicrophone)
                Button(action: model.refreshPermissions) {
                    Image(systemName: "arrow.clockwise")
                }.disabled(model.isTestingMicrophone)
                    .help("Refresh microphones and permissions")
                    .accessibilityLabel("Refresh microphones and permissions")
            }
            if model.activeInputChannelCount > 1 || !model.selectedInputChannelAvailable {
                Picker("Input channel", selection: $model.microphoneChannel) {
                    ForEach(0..<max(model.activeInputChannelCount, model.microphoneChannel + 1), id: \.self) { ch in
                        Text(ch < model.activeInputChannelCount ? "Channel \(ch + 1)" : "Channel \(ch + 1) (unavailable)").tag(ch)
                    }
                }.disabled(model.workerBusy || model.phase != .ready || model.isTestingMicrophone)
            }
            if model.selectedInputAvailable && !model.selectedInputChannelAvailable {
                Label("Channel \(model.microphoneChannel + 1) isn’t available on this microphone. Choose an available channel before dictating.", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11)).foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.activeInputIsBluetooth {
                HStack(alignment: .top, spacing: 10) {
                    Label("Bluetooth microphones switch headphones to lower-quality call audio and start slower. Keeping your Mac’s built-in microphone avoids that while keeping Bluetooth headphones for output.", systemImage: "wave.3.right")
                        .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let builtIn = model.builtInInputDevice {
                        Button("Use \(builtIn.name)") { model.useBuiltInMicrophone() }.quietAction()
                            .disabled(model.workerBusy || model.phase != .ready || model.isTestingMicrophone)
                    }
                }
            }
            if model.microphoneAllowed && model.selectedInputAvailable {
                HStack(spacing: 10) {
                    Button(model.isTestingMicrophone ? "Stop test" : "Test microphone", action: model.toggleMicrophoneTest)
                        .quietAction()
                        .disabled(!model.isTestingMicrophone && (model.workerBusy || model.phase != .ready || model.isRecordingNote || model.meetings.isOpen))
                    if model.isTestingMicrophone {
                        LevelBars(levels: LevelBars.seed(Double(meter.micTestLevel)), color: Palette.accent)
                            .accessibilityElement().accessibilityLabel("Test microphone level")
                            .accessibilityValue("\(Int(meter.micTestLevel * 100)) percent")
                        Text("Speak to check level · not recorded or saved")
                            .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                    }
                }
            }
            if !model.micTestMessage.isEmpty {
                Text(model.micTestMessage).font(.system(size: 11)).foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.selectedInputAvailable {
                Label(model.devices.isEmpty ? "No microphone found. Connect one, then refresh." : "This microphone is disconnected. Choose another or reconnect it.", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12)).foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.onAppear { model.refreshPermissions() }.onDisappear { model.stopMicrophoneTest() }
    }
}

struct ActivationControls: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                modeOption(.hold, title: "Hold to talk", detail: "Hold while speaking. Release to finish.")
                modeOption(.toggle, title: "Press to start / stop", detail: "Press once to start and again to finish.")
                modeOption(.hybrid, title: "Tap or hold", detail: "Tap to toggle hands-free, or hold while speaking.")
            }.disabled(model.workerBusy || model.phase != .ready)
                .accessibilityElement(children: .contain).accessibilityLabel("Recording gesture")
            ShortcutControl(model: model)
            if model.dictationShortcut.isModifierOnly && !model.accessibilityAllowed {
                HStack(alignment: .top) {
                    Text("Allow Accessibility to use this modifier key outside Within. Practice can still use its Start button.")
                        .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                    Button("Allow…", action: model.requestAccessibility).accessibilityLabel("Allow Accessibility for shortcut")
                }
            } else if !model.shortcutAvailable {
                Label("Shortcut unavailable. Choose another or use the menu bar.", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12)).foregroundStyle(Palette.warning)
            }
            if !model.shortcutMessage.isEmpty { Text(model.shortcutMessage).font(.system(size: 12)).foregroundStyle(Palette.warning) }
            Text("Escape cancels. Recording stops at five minutes.").font(.system(size: 11)).foregroundStyle(Palette.secondary)
        }
    }
    private func modeOption(_ mode: ActivationMode, title: String, detail: String) -> some View {
        let selected = model.mode == mode
        return Button { model.mode = mode } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.system(size: 15))
                    .foregroundStyle(selected ? Palette.accent : Palette.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(detail).font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(selected ? Palette.tint.opacity(0.75) : Palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(selected ? Palette.accent.opacity(0.55) : Palette.line, lineWidth: selected ? 1.5 : 1))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Shared by setup and Settings so each entry point uses the same editing boundary.
struct ShortcutControl: View {
    @ObservedObject var model: AppModel
    @State private var recordingShortcut = false
    var body: some View {
        Group {
            HStack(spacing: 12) {
                // The mode cards above already describe how the shortcut behaves.
                Text("Shortcut").font(.system(size: 13, weight: .medium))
                Spacer(minLength: 8)
                Keycaps(shortcut: model.dictationShortcut)
                Button("Change…") { recordingShortcut = model.beginShortcutEditing() }.quietAction()
                    .accessibilityLabel("Change dictation shortcut")
            }
        }.disabled(model.workerBusy || model.phase != .ready || model.editingShortcut)
        .sheet(isPresented: $recordingShortcut, onDismiss: model.endShortcutEditing) {
            ShortcutRecorderView(model: model)
        }
    }
}

struct ShortcutRecorderView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var candidate: DictationShortcut?
    @State private var keysReleased = true
    @State private var hint = ShortcutCaptureNSView.defaultHint
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Choose your shortcut").font(.system(size: 24, weight: .semibold))
            Text("Try a key on the right side, such as Right Option, or a combination such as Control + Shift + Space. Dictation is paused while you choose.")
                .font(.system(size: 13)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 10) {
                Text(candidate?.displayName ?? "Press your shortcut")
                    .font(.system(size: 22, weight: .medium, design: .monospaced))
                    .accessibilityHidden(true)
                Text(keysReleased || candidate == nil ? hint : "Release all keys to use this shortcut.")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary).multilineTextAlignment(.center)
                    .accessibilityHidden(true)
            }.frame(maxWidth: .infinity, minHeight: 105).padding(16)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.line))
                .overlay(ShortcutCaptureField { binding, released, explanation in
                    candidate = binding; keysReleased = released
                    if let explanation { hint = explanation }
                })
            Text("Pick a key you don’t type with and no other app uses, including other dictation apps. Left and right are separate keys, and most MacBook keyboards have no Right Control. If a key does nothing, hold it for a moment to see why.")
                .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            if !model.shortcutMessage.isEmpty { Text(model.shortcutMessage).font(.system(size: 12)).foregroundStyle(Palette.warning) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Use shortcut") {
                    if let candidate, model.chooseShortcut(candidate) { dismiss() }
                }.primaryAction().disabled(candidate == nil || !keysReleased)
            }
        }.padding(28).frame(width: 430).background(Palette.canvas).foregroundStyle(Palette.text)
            .onDisappear { model.endShortcutEditing() }
    }
}

/// An explicit, window-local recorder. Events are never saved; only its chosen binding is returned.
private struct ShortcutCaptureField: NSViewRepresentable {
    let changed: (DictationShortcut?, Bool, String?) -> Void
    func makeNSView(context: Context) -> ShortcutCaptureNSView { ShortcutCaptureNSView(changed: changed) }
    func updateNSView(_ nsView: ShortcutCaptureNSView, context: Context) {}
}

final class ShortcutCaptureNSView: NSView {
    let changed: (DictationShortcut?, Bool, String?) -> Void
    private var candidate: DictationShortcut?
    private var modifierCandidate: UInt16?
    private var sawKey = false
    private var pressedKeyCodes: Set<UInt16> = []
    private var keyIsDown: Bool { !pressedKeyCodes.isEmpty }
    private var invalidCombination = false
    private var lastAnnouncement: String?
    private var released = true
    /// While this field has keyboard focus in the key window, a timer reads whether each of the eight left and right
    /// Shift, Control, Option and Command keys is held, to explain a key another app takes. Nothing else is read by it.
    private var unseen = UnseenModifierDetector()
    private var unseenTimer: Timer?
    private var reportedUnseen: UInt16?
    /// The key the visible warning names, kept apart from `reportedUnseen`, which only stops repeat announcements.
    private var warningKey: UInt16?
    private var windowObservers: [NSObjectProtocol] = []
    static let defaultHint = "Press a key combination, or press and release one key such as Right Option."
    static let defaultHelp = "Press Left Control, Right Control, Right Option or Right Command alone, or a combination containing Control or Command. Tab moves to the buttons. Click this box to record again."
    init(changed: @escaping (DictationShortcut?, Bool, String?) -> Void) {
        self.changed = changed; super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.group)
        setAccessibilityLabel("Dictation shortcut recorder")
        setAccessibilityValue("Press your shortcut")
        setAccessibilityHelp(Self.defaultHelp)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        // Keys pressed while focus was on a button never reached this field, so don't wait for their release here.
        resetGesture()
        if !released { publish(released: true) }
        DispatchQueue.main.async { [weak self] in self?.updatePolling() }
        return true
    }
    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        // Shift–Tab hands focus over with Shift still down, and its release goes to the button. Keep a finished choice usable.
        resetGesture()
        if !released { publish(released: true) }
        DispatchQueue.main.async { [weak self] in self?.updatePolling() }
        return true
    }
    private func resetGesture() {
        sawKey = false; pressedKeyCodes.removeAll(); modifierCandidate = nil; invalidCombination = false
    }
    override func draw(_ dirtyRect: NSRect) {
        guard window?.firstResponder === self else { return }
        NSColor.keyboardFocusIndicatorColor.setStroke()
        let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 12, yRadius: 12)
        ring.lineWidth = 3; ring.stroke()
    }
    private func publish(released: Bool, explanation: String? = nil) {
        self.released = released
        let detail = released && candidate != nil ? "Shortcut selected. Click here or press another shortcut to change it." : explanation
        // New text replaces a warning on screen, so VoiceOver's help goes back to the instructions too.
        if detail != nil, warningKey != nil { warningKey = nil; setAccessibilityHelp(Self.defaultHelp) }
        changed(candidate, released, detail)
        let value = candidate?.accessibilityName ?? "No shortcut selected"
        setAccessibilityValue(value)
        if released {
            let announcement = candidate.map { "\($0.accessibilityName) selected" } ?? detail
            if let announcement, announcement != lastAnnouncement {
                lastAnnouncement = announcement
                NSAccessibility.post(element: self, notification: .announcementRequested,
                    userInfo: [.announcement: announcement, .priority: NSAccessibilityPriorityLevel.high.rawValue])
            }
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        if let window {
            DispatchQueue.main.async { [weak self, weak window] in if let self { window?.makeFirstResponder(self) } }
            windowObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map {
                NotificationCenter.default.addObserver(forName: $0, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updatePolling() }
                }
            }
        }
        updatePolling()
    }
    /// Reads the keyboard only while this field has focus in the key window; otherwise its events go elsewhere by design.
    private func updatePolling() {
        let focused = window.map { $0.isKeyWindow && $0.firstResponder === self } ?? false
        if focused, unseenTimer == nil {
            unseen = UnseenModifierDetector(); reportedUnseen = nil
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.checkKeyboard() } }
            unseenTimer = timer; RunLoop.main.add(timer, forMode: .common)
        } else if !focused, let timer = unseenTimer {
            timer.invalidate(); unseenTimer = nil
        }
    }
    private func checkKeyboard() {
        guard let window, window.isKeyWindow, window.firstResponder === self else { updatePolling(); return }
        let now = ProcessInfo.processInfo.systemUptime
        let held = Set(UnseenModifierDetector.watchedKeys.filter { CGEventSource.keyState(.hidSystemState, key: $0) })
        guard let key = unseen.poll(held: held, at: now) else {
            if held.isEmpty { reportedUnseen = nil }
            return
        }
        guard key != reportedUnseen, let name = DictationShortcut.modifierName(for: key) else { return }
        reportedUnseen = key; warningKey = key
        // The attempt failed, so nothing from before stays ready to save behind the warning.
        candidate = nil; resetGesture(); released = true
        let message = "Within didn’t receive \(name). Another app, such as another dictation app, may be using it. Choose a different key, or change that app’s shortcut."
        changed(nil, true, message)
        setAccessibilityValue("No shortcut selected")
        setAccessibilityHelp(message)
        lastAnnouncement = message
        NSAccessibility.post(element: self, notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
    private func modifiers(_ event: NSEvent) -> UInt8 {
        ShortcutManager.modifiers(CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)))
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        if event.keyCode == 53 || (event.keyCode == 48 && modifiers(event) & ~DictationShortcut.shift == 0) { return false }
        keyDown(with: event); return true
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { window?.cancelOperation(nil); return }
        if event.keyCode == 48 && modifiers(event) & ~DictationShortcut.shift == 0 {
            if event.modifierFlags.contains(.shift) { window?.selectPreviousKeyView(nil) }
            else { window?.selectNextKeyView(nil) }
            return
        }
        guard !event.isARepeat else { return }
        sawKey = true; pressedKeyCodes.insert(event.keyCode)
        let special: [UInt16: String] = [49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 123: "←", 124: "→", 125: "↓", 126: "↑",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
            105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
            115: "Home", 119: "End", 116: "Page Up", 121: "Page Down", 117: "Forward Delete",
            65: "Keypad .", 67: "Keypad *", 69: "Keypad +", 71: "Clear", 75: "Keypad /", 76: "Keypad Enter", 78: "Keypad -", 81: "Keypad =",
            82: "Keypad 0", 83: "Keypad 1", 84: "Keypad 2", 85: "Keypad 3", 86: "Keypad 4", 87: "Keypad 5", 88: "Keypad 6", 89: "Keypad 7", 91: "Keypad 8", 92: "Keypad 9"]
        let label = special[event.keyCode] ?? event.charactersIgnoringModifiers?.uppercased() ?? ""
        let binding = DictationShortcut(keyCode: event.keyCode, modifiers: modifiers(event), keyLabel: label)
        candidate = binding.isValid ? binding : nil
        invalidCombination = !binding.isValid
        publish(released: false, explanation: binding.isValid ? "Release all keys to use this shortcut." : "Use Control or Command with a non-reserved key, Option + Space, F13–F19, or a single modifier key. Escape cancels.")
    }
    override func keyUp(with event: NSEvent) {
        pressedKeyCodes.remove(event.keyCode)
        let released = modifiers(event) == 0 && !keyIsDown
        publish(released: released)
        if released { sawKey = false; modifierCandidate = nil; invalidCombination = false }
    }
    override func flagsChanged(with event: NSEvent) {
        unseen.received(event.keyCode, down: ShortcutManager.modifierIsDown(keyCode: event.keyCode, eventFlags: event.modifierFlags.rawValue, eventKeyCode: event.keyCode))
        if event.keyCode == warningKey {
            // The key arrived after all, so the warning no longer applies.
            warningKey = nil; reportedUnseen = nil
            setAccessibilityHelp(Self.defaultHelp)
            changed(candidate, released, Self.defaultHint)
        }
        if event.keyCode == 63 || event.keyCode == 57 {
            candidate = nil; modifierCandidate = nil; invalidCombination = true
            let allUp = modifiers(event) == 0 && !keyIsDown && !event.modifierFlags.contains(.function)
            publish(released: allUp, explanation: "Fn/Globe and Caps Lock aren’t supported here. Try Right Option, Right Command, Option + Space, or Control + Shift + Space.")
            // Once everything is up, the next key starts fresh; the explanation stays until then.
            if allUp { sawKey = false; invalidCombination = false }
            return
        }
        let flags = modifiers(event)
        if !sawKey {
            if flags != 0, DictationShortcut.modifierName(for: event.keyCode) != nil {
                let held: [UInt16] = [54, 55, 56, 60, 58, 61, 59, 62].filter {
                    ShortcutManager.modifierIsDown(keyCode: $0, eventFlags: event.modifierFlags.rawValue, eventKeyCode: event.keyCode)
                }
                if held.count == 1 && modifierCandidate == nil && !invalidCombination {
                    modifierCandidate = event.keyCode
                } else if held.count > 1 { invalidCombination = true; modifierCandidate = nil; candidate = nil }
            }
            if flags == 0, let code = modifierCandidate, !invalidCombination {
                let binding = DictationShortcut(keyCode: code, modifiers: 0, keyLabel: DictationShortcut.modifierName(for: code)!)
                candidate = binding.isValid ? binding : nil
                invalidCombination = !binding.isValid
            }
        }
        publish(released: flags == 0 && !keyIsDown, explanation: invalidCombination ? "Use Control, Right Option or Right Command alone, or a combination containing Control or Command." : nil)
        if flags == 0 && !keyIsDown { modifierCandidate = nil; sawKey = false; invalidCombination = false }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var showingDiagnostics = false
    @State private var confirmingClear = false
    @State private var pendingRetention: HistoryRetention?
    @State private var pendingRemoval = 0
    @State private var historyUnreadable = false
    @State private var confirmingMeetingsDelete = false
    static let sections = [("General", "slider.horizontal.3"), ("Audio", "mic"), ("History", "clock.arrow.circlepath"), ("Privacy", "hand.raised"), ("Model", "internaldrive"), ("About", "info.circle")]
    /// Dictionary sits after Audio and Meetings after History, each only behind its developer default.
    static func sections(showingDictionary: Bool, showingMeetings: Bool = false) -> [(String, String)] {
        var shown = showingDictionary ? Array(sections.prefix(2)) + [("Dictionary", "character.book.closed")] + sections.dropFirst(2) : sections
        if showingMeetings, let history = shown.firstIndex(where: { $0.0 == "History" }) { shown.insert(("Meetings", "person.2.wave.2"), at: history + 1) }
        return shown
    }
    /// The sections the Settings page's tabs list for this model.
    static func sections(for model: AppModel) -> [(String, String)] {
        sections(showingDictionary: model.showsPersonalDictionary, showingMeetings: model.showsMeetingsSpace)
    }
    var body: some View {
            page {
                switch model.settingsSection {
            case "General":
                heading("Your everyday rhythm", detail: "Choose how you start and finish dictation.")
                ActivationControls(model: model).withinSurface()
                VStack(alignment: .leading, spacing: 12) {
                    row("Start Within at login", detail: model.loginMessage.isEmpty ? nil : model.loginMessage) {
                        Toggle("Start Within at login", isOn: Binding(get: { model.loginEnabled }, set: model.setLaunchAtLogin)).labelsHidden().toggleStyle(.switch)
                    }
                    Divider()
                    row("Play start and stop sounds") {
                        Toggle("Play start and stop sounds", isOn: $model.soundsEnabled).labelsHidden().toggleStyle(.switch)
                    }
                    Divider()
                    row("Recording pill position", detail: "You can also drag the pill anywhere on screen while it’s visible.") {
                        HStack(spacing: 8) {
                            Picker("Recording pill position", selection: Binding(
                                get: { model.pillPlacement == .bottom ? AppModel.PillPlacement.bottom : .top },
                                set: { model.resetPillPosition(to: $0) }
                            )) {
                                Text("Top").tag(AppModel.PillPlacement.top)
                                Text("Bottom").tag(AppModel.PillPlacement.bottom)
                            }.pickerStyle(.segmented).labelsHidden().frame(width: 140)
                            if model.pillPlacement == .custom {
                                Button("Reset") { model.resetPillPosition(to: .top) }.quietAction()
                            }
                        }
                    }
                    Divider()
                    row("Clean up my words", detail: "Removes um and uh, stuttered words, and words you clearly take back, like “2, actually 3” or a sentence followed by “scratch that.” It only deletes, never rewrites, and runs on this Mac by fixed rules; when a correction isn’t clear, your words stay as said. The original stays available: Copy original transcription after inserting, for 5 minutes, or Use original transcription on the review page and in Practice.") {
                        Toggle("Clean up my words", isOn: $model.cleanupEnabled).labelsHidden().toggleStyle(.switch)
                    }
                    Divider()
                    row("Insert last dictation with ⌃⌘V", detail: model.compatibilityPaste
                        ? "Puts your newest dictation, or words waiting for review, into the field you’re in, the way a dictation goes in, pasting where Within can’t type. Within keeps the newest dictation in memory for 5 minutes. Also in the menu bar."
                        : "Puts your newest dictation, or words waiting for review, into the field you’re in, typed like a dictation and never through the clipboard. Within keeps the newest dictation in memory for 5 minutes. Also in the menu bar.") {
                        Toggle("Insert last dictation with Control–Command–V", isOn: Binding(get: { model.insertLastShortcutEnabled }, set: model.setInsertLastShortcut))
                            .labelsHidden().toggleStyle(.switch)
                    }
                    if !model.insertLastShortcutMessage.isEmpty {
                        Label(model.insertLastShortcutMessage, systemImage: "exclamationmark.triangle").font(.system(size: 12))
                            .foregroundStyle(Palette.warning).fixedSize(horizontal: false, vertical: true)
                    }
                }.withinSurface(padding: 16)
                Text("Closing Within’s window keeps it available in the Dock and menu bar. Quit Within exits the app completely.")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary)
            case "Audio":
                heading("Your microphone", detail: "Choose an input. Within never silently switches it during dictation.")
                MicrophoneControls(model: model).withinSurface()
                VStack(alignment: .leading, spacing: 18) {
                    PermissionRow(title: "Microphone", detail: model.showsMeetingsSpace ? "Used only after you start dictation, a note recording or meeting notes." : "Used only after you start dictation or a note recording.",
                                  allowed: model.microphoneAllowed, action: model.requestMicrophone)
                    Divider()
                    PermissionRow(title: "Accessibility", detail: "Inserts into your original field and checks focus. Optional for practice and Copy.", allowed: model.accessibilityAllowed, action: model.requestAccessibility)
                }.withinSurface()
                VStack(alignment: .leading, spacing: 12) {
                    row("Mute this Mac’s sound while dictating", detail: "When another app is playing, Within silences your Mac’s sound while you dictate and turns it back on when you stop. Videos and music keep playing silently. Within skips muting when it detects a call using the microphone as dictation starts.") {
                        Toggle("Mute this Mac’s sound while dictating", isOn: $model.muteOutputWhileDictating).labelsHidden().toggleStyle(.switch)
                    }
                    if model.outputMuteRestorePending {
                        HStack(spacing: 8) {
                            Label("Within couldn’t unmute the output device it muted yet.", systemImage: "speaker.slash")
                                .font(.system(size: 11)).foregroundStyle(Palette.warning)
                            Spacer(minLength: 8)
                            Button("Restore sound") { model.retryRestoreOutput() }.quietAction()
                        }
                    }
                }.withinSurface(padding: 16)
            case "History":
                heading("Your dictation history", detail: "Saved only on this Mac, left out of Time Machine backups and never uploaded.")
                VStack(alignment: .leading, spacing: 14) {
                    Text("Keep dictations").font(.system(size: 13, weight: .medium))
                    HistoryRetentionPicker(selection: Binding(get: { model.effectiveRetention }, set: requestRetention))
                    if historyUnreadable {
                        Text(AppModel.unreadableHistory).font(.system(size: 12)).foregroundStyle(Palette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(model.historyRetention == nil ? "You haven’t chosen yet, so nothing is saved." : model.effectiveRetention.keepsHistory ? (model.historyNeedsReconfirmation ? "Within keeps the words you insert or copy. Practice, canceled and discarded words aren’t kept." : "Within keeps the words you insert or copy, and words waiting for review, with the name of the app they were meant for. Discarded, practice and canceled words aren’t kept.") : "Dictations aren’t saved.")
                        .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                }.withinSurface()
                VStack(alignment: .leading, spacing: 12) {
                    row(model.historyDeletionPending ? "Previously saved dictations still on disk" : (model.history.count == 1 ? "1 saved dictation" : "\(model.history.count) saved dictations"),
                        detail: model.historyDeletionPending ? "History is off, but Within couldn’t remove the old history file yet." : "Deleting removes words from Within’s history file. Like other deleted files, it isn’t a secure erase of the disk.") {
                        if model.historyDeletionPending {
                            Button("Try removing again") { model.retryDeletingHistory() }.quietAction()
                        } else {
                            Button("Clear history…", role: .destructive) { confirmingClear = true }.quietAction().disabled(model.history.isEmpty || model.historyUnreadable)
                        }
                    }
                }.withinSurface(padding: 16)
            case "Privacy":
                heading("Your words stay with you", detail: "Nothing crosses a boundary without your choice.")
                VStack(alignment: .leading, spacing: 15) {
                    Label("On-device transcription", systemImage: "desktopcomputer")
                    Label(model.effectiveRetention.keepsHistory ? "No recordings saved · dictation history stays on this Mac" : "No recordings or dictation history saved", systemImage: "clock.badge.xmark")
                    Label("No account, analytics, or cloud fallback", systemImage: "lock.shield")
                    if model.showsPersonalDictionary { Label("Your dictionary is never uploaded", systemImage: "character.book.closed") }
                    if model.showsMeetingsSpace {
                        Label(meetingNotesLine, systemImage: "person.2.wave.2")
                    }
                    Text(model.effectiveRetention.keepsHistory && !model.historyNeedsReconfirmation
                         ? "Audio stays in memory. Words waiting for review stay here until you copy or discard them; History also keeps them for the period you chose, Copy updates that entry and Discard removes it. \(clipboardLine)"
                         : "Audio and pending words stay in memory. \(clipboardLine) Quitting clears pending text.")
                        .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                }.withinSurface()
                    // A file removed in Finder since launch or the last hourly upkeep is reflected here.
                    .onAppear(perform: model.refreshSavedMeetings)
                // Meetings saved by the developer preview stay visible and removable only while the space is hidden.
                if !model.showsMeetingsSpace && (model.savedMeetingCount > 0 || model.meetingsUnlistable) { savedMeetings }
                VStack(alignment: .leading, spacing: 12) {
                    row("Paste when Within can’t type directly",
                        detail: "Within types straight into standard Mac apps and Claude’s message box. Elsewhere it pastes your words instead and puts back what you had copied (a copied password is cleared instead): in apps built on Chrome’s engine, such as ChatGPT, Slack, VS Code and Chrome, in fields that don’t accept typing, and where it can’t find a text field. Protected fields never get dictation.") {
                        // Words waiting for review don't block it: the review page links here.
                        Toggle("Paste when Within can’t type directly", isOn: $model.compatibilityPaste).labelsHidden().toggleStyle(.switch).disabled(model.workerBusy || model.activeCapture != .none || model.insertingLast)
                    }
                    if model.compatibilityPaste {
                        Text("While your words are on the clipboard, briefly, other apps and clipboard managers can read them. They aren’t sent to your other devices.")
                            .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }.withinSurface()
            case "Model":
                heading("One local speech model", detail: "Prepare it once. Dictate without a network connection.")
                ModelPanel(model: model).withinSurface()
            case "Dictionary" where model.showsPersonalDictionary:
                DictionaryPage(model: model)
            case "Meetings" where model.showsMeetingsSpace:
                MeetingSettingsPage(model: model)
            case "About":
                Brand()
                Text("A little more room to think.").font(Typography.display(24))
                Text("Within, by Made Ordinary\nEngineering preview · \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development")\(model.currentBuild > 0 ? " (build \(model.currentBuild))" : "")")
                    .font(.system(size: 13)).foregroundStyle(Palette.secondary)
                Text("A free, open-source Mac app for local English dictation. This engineering preview is still being tested across apps, accessibility settings and supported Macs.")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                Divider()
                Text("Within: MIT · FluidAudio: Apache 2.0\nParakeet TDT v3: CC BY 4.0\nCore ML conversion by Fluid Inference")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                // One row, so About fits the Settings page without scrolling to Review diagnostics.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 18) { aboutLinks; Spacer(minLength: 8); linksNote }
                    VStack(alignment: .leading, spacing: 12) { aboutLinks; linksNote }
                }
                UpdatesPanel(model: model).withinSurface(padding: 16)
                Button("Review diagnostics…") { showingDiagnostics = true }
                Text("Review content-free status, error and timing information, including up to the last 30 dictations since Within opened, before choosing to save a report. Nothing is sent automatically.")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                default: EmptyView()
                }
            }
        .frame(minWidth: 460, minHeight: 420).foregroundStyle(Palette.text).tint(Palette.accent)
            .onAppear { model.refreshPermissions() }
            .sheet(isPresented: $showingDiagnostics) { DiagnosticsView(text: model.diagnostics()) }
            .confirmationDialog("Clear all dictation history?", isPresented: $confirmingClear) {
                Button("Clear history", role: .destructive, action: model.clearHistory)
                Button("Keep history", role: .cancel) {}
            } message: { Text("This deletes every saved dictation from this Mac. It cannot be undone.") }
            .confirmationDialog(retentionPrompt, isPresented: Binding(get: { pendingRetention != nil }, set: { if !$0 { pendingRetention = nil } })) {
                Button(pendingRetention == .off ? "Delete and turn off" : "Delete older dictations", role: .destructive) {
                    guard let choice = pendingRetention else { return }
                    pendingRetention = nil
                    // More dictations crossed the cutoff while deciding: ask again with the new count.
                    if model.historyRemovalCount(for: choice) > pendingRemoval { DispatchQueue.main.async { requestRetention(choice) } }
                    else { model.chooseHistoryRetention(choice) }
                }
                Button("Keep them", role: .cancel) { pendingRetention = nil }
            } message: { Text("Removed dictations cannot be recovered.") }
            .confirmationDialog(model.savedMeetingCount == 1 ? "Delete the saved meeting?" : "Delete all \(model.savedMeetingCount) saved meetings?",
                                isPresented: $confirmingMeetingsDelete) {
                Button("Delete meetings", role: .destructive, action: model.deleteAllMeetings)
                Button("Keep meetings", role: .cancel) {}
            } message: {
                Text("Their transcripts and notes will be removed from this Mac. It cannot be undone. \(meetingBackupCopies)")
            }
    }
    /// When Within uses the clipboard: Copy, and with the paste fallback on, a paste where it can't type.
    private var clipboardLine: String {
        model.compatibilityPaste ? "Within uses your clipboard when you choose Copy, and briefly to paste where it can’t type."
            : "Copy uses your clipboard only when you choose it."
    }
    /// Settings → Privacy's line while the Meetings space is visible; Time Machine is named, since it is what the switch decides.
    private var meetingNotesLine: String {
        switch model.meetingBackupStatus {
        case .included: return "Meeting notes stay on this Mac and its Time Machine backups"
        case .excluded: return "Meeting notes stay on this Mac, out of Time Machine backups"
        case .excludedAfterIncluded: return "Meeting notes stay on this Mac, out of new Time Machine backups"
        // The backup choice couldn't be applied, so nothing is claimed about backups.
        case .unconfirmed: return "Meeting notes stay on this Mac"
        }
    }
    /// What Delete all can't reach.
    private var meetingBackupCopies: String {
        switch model.meetingBackupStatus {
        case .included: return "They were included in Time Machine backups, which may keep copies; other backup apps may too."
        case .excluded: return "Within keeps meetings out of Time Machine backups; other backup apps may still have copies."
        case .excludedAfterIncluded: return "Time Machine backups made while meetings were included may keep copies; other backup apps may too."
        case .unconfirmed: return "Time Machine and other backup apps may keep copies."
        }
    }
    private var savedMeetings: some View {
        let count = model.savedMeetingCount
        let kept = model.meetingRetention == .untilDeleted ? "Kept until you delete them"
            : "Each is deleted \(model.meetingRetention.title) after it was last transcribed"
        let title = model.meetingsUnlistable ? "Saved meetings couldn’t be listed on this Mac."
            : count == 1 ? "1 meeting is saved on this Mac." : "\(count) meetings are saved on this Mac."
        let backups: String = switch model.meetingBackupStatus {
        case .included: ", and included in Time Machine backups."
        case .excluded: ", and left out of Time Machine backups."
        case .excludedAfterIncluded: ", and left out of new Time Machine backups; earlier ones may keep copies."
        // The failure line below says the choice couldn't be applied.
        case .unconfirmed: "."
        }
        let detail = model.meetingsUnlistable ? "From the Meetings developer preview. Show the folder in Finder to check its permissions."
            : "From the Meetings developer preview. \(kept)\(backups)"
        return VStack(alignment: .leading, spacing: 12) {
            row(title, detail: detail) {
                HStack(spacing: 8) {
                    Button("Show in Finder", action: model.showMeetingsInFinder).quietAction()
                    // Only meetings that could be counted can be deleted together.
                    if !model.meetingsUnlistable {
                        Button("Delete all…", role: .destructive) { confirmingMeetingsDelete = true }.quietAction()
                    }
                }
            }
            if !model.meetingsMessage.isEmpty {
                Text(model.meetingsMessage).font(.system(size: 12)).foregroundStyle(Palette.warning)
            }
            if !model.meetingBackupMessage.isEmpty { MeetingBackupFailure(model: model) }
        }.withinSurface(padding: 16)
    }
    /// Shortening retention or turning history off asks before anything is deleted.
    private func requestRetention(_ retention: HistoryRetention) {
        // Re-tapping the value already shown (Off while nothing was chosen) changes nothing, except that re-tapping an
        // unconfirmed 7 days from an earlier setup confirms it.
        guard retention != model.effectiveRetention else {
            if model.historyNeedsReconfirmation, retention == .week { model.confirmHistoryChoice(); model.announce("History kept for 7 days") }
            return
        }
        // An existing history file that can't be read isn't empty: refuse retention changes (including Off) until
        // the user retries or explicitly sets it aside on the History page.
        if model.historyUnreadable {
            historyUnreadable = true
            model.announce(AppModel.unreadableHistory); return
        }
        // A file an earlier install left that can't be read isn't empty: nothing is chosen, so nothing in it is replaced.
        historyUnreadable = !model.prepareFirstHistoryChoice()
        if historyUnreadable { model.announce("Within couldn’t read your earlier history. Nothing changed."); return }
        let removal = model.historyRemovalCount(for: retention)
        if removal > 0 { pendingRemoval = removal; pendingRetention = retention } else { model.chooseHistoryRetention(retention) }
    }
    private var retentionPrompt: String {
        guard let pendingRetention else { return "" }
        let removed = pendingRemoval
        let noun = removed == 1 ? "1 saved dictation" : "\(removed) saved dictations"
        return pendingRetention == .off ? "Turn off history and delete \(noun)?" : "Keep \(pendingRetention.title) and delete \(noun)?"
    }
    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView { VStack(alignment: .leading, spacing: 20, content: content).font(.system(size: 13)).padding(.horizontal, 32).padding(.vertical, 30).frame(maxWidth: .infinity, alignment: .leading) }
    }
    @ViewBuilder private var aboutLinks: some View {
        Link("Source & app license ↗", destination: URL(string: "https://github.com/madeordinary/within")!).foregroundStyle(Palette.accent)
        Link("FluidAudio source & license ↗", destination: URL(string: "https://github.com/FluidInference/FluidAudio")!).foregroundStyle(Palette.accent)
    }
    private var linksNote: some View { Text("Links open in your browser.").font(.system(size: 11)).foregroundStyle(Palette.secondary) }
    private func heading(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Typography.display(26)).accessibilityAddTraits(.isHeader)
            Text(detail).font(.system(size: 12)).foregroundStyle(Palette.secondary)
        }
    }
    private func row<Control: View>(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 12)
            control()
        }
    }
}

struct HelpView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("A little help with Within.").font(Typography.display(30)).accessibilityAddTraits(.isHeader)
                help("Start with your cursor", icon: "cursorarrow", text: "Choose an editable field in another app, then use \(model.shortcutLabel). \(model.mode == .hold ? "Hold while speaking and release to finish." : model.mode == .hybrid ? "Tap to start and stop hands-free, or hold while speaking and release to finish." : "Press once to start and again to finish.") Escape cancels without transcribing.")
                help("Try it here first", icon: "waveform", text: "Expand Try dictation here at the bottom of Home. Opening the practice area does not record; choose Start practice or use the shortcut while the area is open and Within is active. Your practice words stay until you clear them or quit.")
                Button("Try dictation") { model.showPractice?() }.disabled(model.workerBusy)
                help("When words need review", icon: "text.bubble", text: "In apps Within can’t type into, such as ChatGPT, it pastes instead (Settings → Privacy → Paste when Within can’t type directly, on unless you turn it off); the pill says Inserted when Within sees the words arrive and Pasted when it can’t tell. If the destination changes or Within can’t insert at all, it keeps your words without opening its window: the pill says Not inserted, and clicking it opens them. Return rechecks the original field. Copy uses the clipboard only when you choose it. Closing recovery keeps pending words in memory; Discard removes them after confirmation.")
                if model.showsMeetingsSpace {
                    help("Meeting notes", icon: "person.2.wave.2", text: MeetingSettingsPage.help)
                }
                if model.showsPersonalDictionary {
                    help("Your words, your spelling", icon: "character.book.closed", text: "Add names and terms in Settings → Dictionary. After transcription, Within replaces whole words you listed, in any capitalization, with your spelling. It applies to dictation and practice. When your words need review, choose Use original transcription to see what Within first wrote. After an insertion, Home and the menu bar offer the original transcription for a few minutes; copy it and replace the text yourself if you need to.")
                    Button("Open dictionary", action: model.openDictionarySettings)
                }
                help("Check the selected microphone", icon: "mic", text: "If an input disappears, reconnect it or choose another in Settings → Audio. Within does not switch devices or restart capture silently.")
                help("One window, fewer interruptions", icon: "macwindow", text: "Home, History, Notes, Settings and Help share this window’s sidebar. Home shows words waiting for review, your latest dictation and today’s last few; History keeps the rest, if you turn it on. Settings is a page here too, from the sidebar, the Within menu or Command-comma, with its sections as tabs along the top. Closing the window leaves Within in the Dock and menu bar; Quit Within exits completely and asks before discarding active or pending dictation.")
                help("Made to stay local", icon: "lock.shield", text: "The speech model is a separate, explicit download. Dictation itself runs on your Mac. No recordings are saved. Dictation history is kept only if you turn it on, only on this Mac, for as long as you choose. You choose when to check for and install app updates.")
            }.padding(.horizontal, 32).padding(.vertical, 30).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(minWidth: 460, minHeight: 420).foregroundStyle(Palette.text).tint(Palette.accent)
    }
    private func help(_ title: String, icon: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: icon).font(.system(size: 14, weight: .semibold))
            Text(text).font(.system(size: 13)).foregroundStyle(Palette.secondary).lineSpacing(3)
        }
    }
}

/// Checking for a release and installing it are separate user choices.
struct UpdatesPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Updates").font(.system(size: 13, weight: .semibold))
                    Text(model.updateSummary).font(.system(size: 12)).foregroundStyle(Palette.secondary)
                }
                Spacer(minLength: 8)
                if model.checkingForUpdates { ProgressView().controlSize(.small).accessibilityLabel("Checking for updates") }
                Button("Check for Updates") { model.checkForUpdates() }.quietAction().disabled(model.checkingForUpdates)
            }
            if let release = model.availableUpdate {
                let notes = UpdateCheck.displayNotes(release.notes)
                VStack(alignment: .leading, spacing: 8) {
                    if !notes.isEmpty {
                        Text(notes).font(.system(size: 12)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    }
                    if release.appcastURL != nil {
                        HStack {
                            Button("Install Update…", action: model.installUpdate).primaryAction()
                                .disabled(!model.readyToInstallUpdate)
                                .accessibilityHint("Opens the in-app installer")
                            Text(model.readyToInstallUpdate ? "Within verifies the download and restarts when you choose to install." : "Finish your current work before installing.")
                                .font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text("This release is available as a manual download on GitHub.").font(.callout)
                    }
                    Link("Release page ↗", destination: release.pageURL).font(.system(size: 11)).foregroundStyle(Palette.accent)
                }
            }
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Check automatically once a week").font(.system(size: 13, weight: .medium))
                    Text("Sends one request to GitHub (api.github.com). No dictation, \(model.showsPersonalDictionary ? "dictionary, " : "")notes, history or usage data. Off unless you turn it on.")
                        .font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("Check automatically once a week", isOn: Binding(get: { model.automaticUpdateChecks == true }, set: model.setAutomaticUpdateChecks))
                    .labelsHidden().toggleStyle(.switch)
            }
        }
    }
}

/// Settings → Meetings, only while the space is visible: how long meetings are kept, backups, the permissions a meeting
/// uses and the notice. Nothing here starts capture or asks macOS for a permission by itself.
struct MeetingSettingsPage: View {
    /// A shorter retention that would delete saved meetings, waiting for the user's answer.
    private struct PendingRetention { let retention: DocumentRetention; let count: Int; let kept: UUID? }
    static let help = "Open Meetings and choose New meeting. Nothing listens until you confirm that everyone in the meeting knows it’s being transcribed and choose Start meeting. Your microphone is labelled You and, if you include it, Zoom’s sound is labelled Others; labels are sources, not people. Pause, a lock or sleep stops listening, and nothing resumes on its own. Dictation and note recording wait until you finish. The transcript and your notes are saved on this Mac as you go; audio is never kept. Export saves a Markdown copy only where you choose."
    static let reminders = "Zoom only for now. When a Zoom call starts using your microphone, Within shows a small reminder with Start notes. Nothing listens until you choose it. While this is on, Within checks every 2 seconds which apps are using a microphone; it reads no sound."
    static let remindersKept = "Snooze lasts an hour, and Dismiss lasts until that call ends. Both end if Within quits."
    static let remindersUnsupported = "Call reminders need macOS 14.2 or later; they haven’t been tested on earlier versions. You can still start meeting notes from the Meetings space."
    static let systemAudio = "Lets Within hear Zoom’s sound when you include it in a meeting. macOS doesn’t limit this permission to one app: it lets an app record sound from any app on this Mac. Within uses it only for Zoom, and only while meeting notes are on. macOS doesn’t tell Within whether it’s allowed; you can check it in System Settings under Privacy & Security."
    @ObservedObject var model: AppModel
    @State private var pending: PendingRetention?
    @State private var noticeCopied: Bool?
    @State private var counting: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Your meeting notes").font(Typography.display(26)).accessibilityAddTraits(.isHeader)
                Text("Saved on this Mac. Nothing listens until you choose Start meeting, and audio is never kept.")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary)
            }
            MeetingReminderSetting(model: model)
            VStack(alignment: .leading, spacing: 14) {
                Text("Keep meetings").font(.system(size: 13, weight: .medium))
                MeetingRetentionPicker(selection: Binding(get: { model.meetingRetention }, set: request))
                Text(retentionDetail).font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }.withinSurface()
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Include meetings in Time Machine backups").font(.system(size: 13, weight: .medium))
                        Text(backupDetail).font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    Toggle("Include meetings in Time Machine backups", isOn: Binding(get: { model.meetingBackups }, set: model.setMeetingBackups))
                        .labelsHidden().toggleStyle(.switch)
                }
                if !model.meetingBackupMessage.isEmpty { MeetingBackupFailure(model: model) }
            }.withinSurface(padding: 16)
            VStack(alignment: .leading, spacing: 18) {
                PermissionRow(title: "Microphone", detail: "Transcribed as You, only after you choose Start meeting, Resume or Continue.",
                              allowed: model.microphoneAllowed, action: model.requestMicrophone)
                Divider()
                PermissionRow(title: "System Audio Recording", detail: Self.systemAudio, display: .unknown, action: model.openPrivacySettings)
            }.withinSurface()
            VStack(alignment: .leading, spacing: 12) {
                Text("A notice for the call").font(.system(size: 13, weight: .semibold))
                Text("Within never posts anything in a call. To let people know, copy this notice and paste it into the meeting chat yourself.")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                MeetingNoticeButton(model: model, copied: $noticeCopied)
            }.withinSurface()
        }
        .onDisappear { counting?.cancel() }
        .confirmationDialog(prompt, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            Button("Delete older meetings", role: .destructive) {
                if let pending { model.chooseMeetingRetention(pending.retention, alsoKeeping: pending.kept) }
                pending = nil
            }
            Button("Keep them", role: .cancel) { pending = nil }
        } message: { Text("Age counts from when each meeting was last transcribed. This can’t be undone; existing backups may keep earlier copies.") }
    }

    private var retentionDetail: String {
        model.meetingRetention == .untilDeleted ? "Meetings stay until you delete them. Existing backups may keep copies of deleted meetings."
            : "Each meeting is deleted \(model.meetingRetention.title) after it was last transcribed; an open meeting never is. Existing backups may keep copies of deleted meetings."
    }

    private var backupDetail: String {
        model.meetingBackups ? "Meetings hold other people’s words. Turning this off keeps them out of new backups, but doesn’t remove copies already backed up. Other backup apps may not follow this setting."
            : model.meetingBackupsWereIncluded ? "Meetings hold other people’s words, so Within keeps them out of new Time Machine backups. Copies backed up while this was on stay in those backups. Other backup apps may not follow this setting."
            : "Off unless you turn it on. Meetings hold other people’s words, so Within keeps them out of Time Machine. Other backup apps may not follow this setting."
    }

    private var prompt: String {
        guard let pending else { return "" }
        return "Keep \(pending.retention.title) and delete \(pending.count == 1 ? "1 meeting" : "\(pending.count) meetings")?"
    }

    /// A setting that would delete saved meetings asks first, with the count read from the folder.
    private func request(_ retention: DocumentRetention) {
        guard retention != model.meetingRetention else { return }
        counting?.cancel()
        let kept = model.shownMeetingID
        counting = Task {
            let count = await model.meetingsExpiring(under: retention)
            guard !Task.isCancelled else { return }
            if count > 0 { pending = PendingRetention(retention: retention, count: count, kept: kept) }
            else { model.chooseMeetingRetention(retention, alsoKeeping: kept) }
        }
    }
}

/// "Offer to take notes when a call starts": off unless turned on, Zoom only, and offered only where macOS can tell which
/// apps use a microphone. Turning it off hides any reminder at once.
private struct MeetingReminderSetting: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.meetingAppSoundSupported {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Offer to take notes when a call starts").font(.system(size: 13, weight: .medium))
                        Text(MeetingSettingsPage.reminders).font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    Toggle("Offer to take notes when a call starts", isOn: Binding(get: { model.meetingReminders }, set: model.setMeetingReminders))
                        .labelsHidden().toggleStyle(.switch)
                }
                if model.meetingReminders {
                    Text(MeetingSettingsPage.remindersKept).font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Label(MeetingSettingsPage.remindersUnsupported, systemImage: "info.circle").font(.system(size: 12)).foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.withinSurface(padding: 16)
    }
}

/// Keep until deleted, or 30, 90 or 365 days after a meeting was last transcribed.
private struct MeetingRetentionPicker: View {
    @Binding var selection: DocumentRetention
    var body: some View {
        HStack(spacing: 8) {
            ForEach(DocumentRetention.allCases, id: \.self) { option in
                let selected = option == selection
                Button { selection = option } label: {
                    Text(option.title).font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .foregroundStyle(selected ? Palette.onAccent : Palette.text)
                        .background(selected ? Palette.accent : Palette.tint, in: Capsule())
                        .contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.accessibilityElement(children: .contain).accessibilityLabel("Keep meetings")
    }
}

/// The backup choice couldn't reach the meetings folder: said where the choice is shown, with Try again.
private struct MeetingBackupFailure: View {
    @ObservedObject var model: AppModel
    var body: some View {
        HStack(spacing: 10) {
            Label(model.meetingBackupMessage, systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Try again", action: model.applyMeetingBackups).quietAction()
        }
    }
}
