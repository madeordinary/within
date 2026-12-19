import AppKit
import ApplicationServices
import WithinAppKit
import WithinCore

/// Developer probe: after a delay, finds the text field in the app in front the way dictation does and reports
/// content-free facts (roles, error codes, timings, lengths and selections, never text). With `write`, it types a
/// fixed marker into that field and records whether the field changed. Run it as the bundle so Accessibility is
/// Within's and the app in front stays in front:
/// `open -g -W -n Within.app --args --insertion-probe <delay-seconds> <out.json> [write|type|prompt|paste|paste-undo]`
/// `paste` runs the paste fallback's decision and paste as dictation would with the setting on, with a fixed marker;
/// `paste-undo` then presses Command-Z once, only if the field confirmed the paste. The report says whether the
/// clipboard's string and types came back, never what they are.
/// `release-command` posts only a Command press and release, then reports whether Command still looks held: it clears a
/// Command that builds 30–31 left latched in the window server after a paste, on a Mac where no one is at the keyboard.
@MainActor
func insertionProbe() async {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: "--insertion-probe"), args.count > index + 2, let delay = Double(args[index + 1]) else {
        print("Usage: Within --insertion-probe delay-seconds output-json [write|type|prompt]"); exit(2)
    }
    let output = URL(fileURLWithPath: args[index + 2])
    // The paste checks read NSApp; the probe runs before the app's own setup.
    _ = NSApplication.shared
    let write = args.count > index + 3 && args[index + 3] == "write"
    let typeMode = args.count > index + 3 && args[index + 3] == "type"
    let pasteMode = args.count > index + 3 && args[index + 3].hasPrefix("paste")
    let undoPaste = args.count > index + 3 && args[index + 3] == "paste-undo"
    // Without permission, ask macOS to list Within under Accessibility so the owner can switch it on.
    if args.count > index + 3, args[index + 3] == "prompt", !AXIsProcessTrusted() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    try? await Task.sleep(for: .seconds(delay))
    if args.count > index + 3, args[index + 3] == "release-command" {
        func held() -> Bool { CGEventSource.keyState(.hidSystemState, key: 55) || CGEventSource.flagsState(.hidSystemState).contains(.maskCommand) }
        var report: [String: Any] = ["probe": "release-command", "trusted": AXIsProcessTrusted(), "commandHeldBefore": held()]
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: false) {
            down.flags = .maskCommand; up.flags = []
            down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(for: .milliseconds(200))
        report["commandHeldAfter"] = held()
        do { try writeReport(report, to: output); exit(0) } catch { exit(1) }
    }
    let clock = ContinuousClock(), started = clock.now
    func milliseconds() -> Int { Int(started.duration(to: clock.now) / .milliseconds(1)) }
    var report: [String: Any] = ["probe": "insertion", "trusted": AXIsProcessTrusted(), "write": write, "type": typeMode, "paste": pasteMode,
                                 "os": ProcessInfo.processInfo.operatingSystemVersionString]
    guard let app = NSWorkspace.shared.frontmostApplication else {
        report["error"] = "no_front_app"; try? writeReport(report, to: output); exit(1)
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    report["frontBundleID"] = app.bundleIdentifier ?? ""
    report["chromium"] = ChromiumApps.contains(app)
    report["electron"] = app.bundleURL.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path) } ?? false
    report["focusErrorBeforeWake"] = focusError(axApp)

    var attempts: [[String: Any]] = []
    var found: (target: AccessibilityTarget, canReplaceSelection: Bool)?
    // The last reason no field could be used, as dictation would record it.
    var lastBlock: RecoveryReason?
    // As in delivery: a field found after the first attempt must be in the window that was focused at the start.
    let startWindow = AccessibilityTarget.focusedWindow(of: app)
    while found == nil, milliseconds() < 5000 {
        // Only the app that was in front when the probe started; it never writes anywhere else.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { report["error"] = "front_changed"; break }
        switch AccessibilityTarget.capture(expected: app, allowUnsupported: true) {
        case .success(let destination): found = destination; attempts.append(["ms": milliseconds(), "result": "found"])
        case .failure(.blocked(let reason)):
            lastBlock = reason
            var attempt: [String: Any] = ["ms": milliseconds(), "result": reason.rawValue, "focusError": focusError(axApp),
                                          "windowReadable": AccessibilityTarget.focusedWindow(of: app) != nil,
                                          "mayStillBeWaking": ChromiumApps.mayStillBeWaking(app, within: AppModel.chromiumCaptureWindow)]
            if let element = focusedElement(axApp) { attempt.merge(ancestry(element)) { a, _ in a } }
            attempts.append(attempt)
        case .failure(.noFocus):
            lastBlock = .noTextField
            attempts.append(["ms": milliseconds(), "result": "noFocus", "focusError": focusError(axApp),
                             "windowReadable": AccessibilityTarget.focusedWindow(of: app) != nil,
                             "mayStillBeWaking": ChromiumApps.mayStillBeWaking(app, within: AppModel.chromiumCaptureWindow)])
        // As in dictation, a timeout never leads to a paste with no field.
        case .failure(.unresponsive): lastBlock = nil; attempts.append(["ms": milliseconds(), "result": "unresponsive"])
        }
        if found == nil { try? await Task.sleep(for: .milliseconds(100)) }
    }
    report["attempts"] = Array(attempts.prefix(60))
    report["wakeResult"] = ChromiumApps.wakeResult(app).map { Int($0.rawValue) } ?? NSNull()
    report["focusErrorAfter"] = focusError(axApp)
    if let candidate = found, attempts.count > 1, startWindow.map({ !CFEqual($0, candidate.target.window) }) ?? true {
        report["error"] = "window_changed"; candidate.target.stopObserving(); found = nil
    }
    if let found {
        let target = found.target
        report["role"] = string(target.element, kAXRoleAttribute) ?? ""
        report["subrole"] = string(target.element, kAXSubroleAttribute) ?? ""
        report["canReplaceSelection"] = found.canReplaceSelection
        report["checksWrites"] = target.checksWrites
        report["typesInstead"] = target.typesInstead
        report["identity"] = identity(target.element)
        let before = target.snapshot() ?? FieldSnapshot()
        report["before"] = describe(before)
        if typeMode {
            // Exactly what delivery runs in a Chromium-based app.
            let writeStarted = clock.now
            let result = await target.insertChecked("Within probe ") { true }
            report["outcome"] = "\(result.outcome)"
            report["insertMs"] = Int(writeStarted.duration(to: clock.now) / .milliseconds(1))
            report["after"] = describe(target.snapshot() ?? FieldSnapshot())
        } else if write {
            let marker = "Within probe "
            let writeStarted = clock.now
            report["writeAccepted"] = target.replaceSelection(with: marker)
            var timeline: [[String: Any]] = []
            var check = WriteCheck.unchanged
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(25))
                let after = target.snapshot() ?? FieldSnapshot()
                check = WriteVerification.check(before: before, after: after, insertedLength: marker.utf16.count)
                timeline.append(["ms": Int(writeStarted.duration(to: clock.now) / .milliseconds(1)), "check": "\(check)"].merging(describe(after)) { a, _ in a })
            }
            report["timeline"] = timeline
            report["check"] = "\(check)"
            report["firstConfirmedMs"] = timeline.first { $0["check"] as? String == "confirmed" }?["ms"] ?? NSNull()
        }
        target.stopObserving()
    }
    if pasteMode, report["error"] == nil {
        // The same decision as a dictation with the paste fallback on.
        var destination: CompatibilityPaste.Destination?
        if let found {
            let pastes = PasteFallback.pastesIntoField(canReplaceSelection: found.canReplaceSelection, checksWrites: found.target.checksWrites,
                                                       typesInstead: found.target.typesInstead)
            report["pastesIntoField"] = pastes
            if pastes { destination = .init(target: found.target) }
        } else if let lastBlock {
            report["lastBlock"] = lastBlock.rawValue
            if PasteFallback.allowsPasteWithoutField(after: lastBlock), let startWindow { destination = .init(app: app, window: startWindow) }
        }
        report["startWindowReadable"] = startWindow != nil
        if let destination {
            let checkStarted = clock.now
            report["destinationBlock"] = destination.blockReason()?.rawValue ?? NSNull()
            report["destinationCheckMs"] = Int(checkStarted.duration(to: clock.now) / .milliseconds(1))
            let board = NSPasteboard.general
            let typesBefore = board.types ?? [], stringBefore = board.string(forType: .string)
            let pasteStarted = clock.now
            switch await CompatibilityPaste.perform(text: "Within probe ", into: destination, stillCurrent: { true }, waitForRestoration: true) {
            case .pasted(_, let confirmed, let readObserved, let memory, let restoration):
                report["outcome"] = "pasted"; report["confirmed"] = confirmed; report["readObserved"] = readObserved; report["memory"] = memory != nil
                report["clipboardRestoredReported"] = restoration == .restored
                if let timing = CompatibilityPaste.lastTiming {
                    report["readBeforePress"] = timing.readBeforePress
                    report["readAfterPressMs"] = timing.readAfterPressMs ?? NSNull()
                    report["clipboardBackAfterMs"] = timing.restoredAfterMs
                    report["restoration"] = timing.restoration.rawValue
                }
                if undoPaste, confirmed {
                    try? await Task.sleep(for: .milliseconds(150))
                    CompatibilityPaste.commandShortcut(6)?.forEach { $0.post(tap: .cghidEventTap) }
                    report["undoSent"] = true
                }
            case .notSent(let reason, let detail): report["outcome"] = "notSent"; report["notSentReason"] = reason.rawValue; report["notSentDetail"] = detail
            }
            report["pasteMs"] = Int(pasteStarted.duration(to: clock.now) / .milliseconds(1))
            // Compared in memory only; the report never holds clipboard contents.
            report["clipboardStringSame"] = board.string(forType: .string) == stringBefore
            report["clipboardTypesSame"] = (board.types ?? []) == typesBefore
            // Nothing Within posted may leave a modifier looking held.
            report["commandHeldAfter"] = CGEventSource.keyState(.hidSystemState, key: 55) || CGEventSource.flagsState(.hidSystemState).contains(.maskCommand)
            if let target = destination.target { report["after"] = describe(target.snapshot() ?? FieldSnapshot()) }
        } else { report["outcome"] = "noPaste" }
    }
    do { try writeReport(report, to: output); print("Insertion probe written."); exit(0) }
    catch { print("Couldn't write the probe report."); exit(1) }
}

@MainActor
private func focusError(_ app: AXUIElement) -> Int {
    var value: CFTypeRef?
    AXUIElementSetMessagingTimeout(app, 0.25)
    return Int(AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value).rawValue)
}

@MainActor
private func string(_ element: AXUIElement, _ attribute: String) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
          CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
    return value as? String
}

private func describe(_ snapshot: FieldSnapshot) -> [String: Any] {
    ["characters": snapshot.characters ?? NSNull(), "selectionLocation": snapshot.selectionLocation ?? NSNull(),
     "selectionLength": snapshot.selectionLength ?? NSNull()]
}

@MainActor
private func focusedElement(_ app: AXUIElement) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success, let value,
          CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

/// Roles only, from the focused element up to its window: what the secure-field check walks.
@MainActor
private func ancestry(_ element: AXUIElement) -> [String: Any] {
    var roles: [String] = []
    var cursor: AXUIElement? = element
    var settable = DarwinBoolean(false)
    let selectedSettable = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success && settable.boolValue
    while let node = cursor, roles.count < 65 {
        let role = string(node, kAXRoleAttribute) ?? "?"
        let subrole = string(node, kAXSubroleAttribute)
        roles.append(subrole.map { "\(role)/\($0)" } ?? role)
        if role == kAXWindowRole || role == kAXApplicationRole { break }
        var parent: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parent) == .success, let parent,
              CFGetTypeID(parent) == AXUIElementGetTypeID() else { roles.append("<no parent>"); break }
        cursor = (parent as! AXUIElement)
    }
    return ["focusedRole": roles.first ?? "", "depthToWindow": roles.count - 1, "ancestry": roles.joined(separator: " > "),
            "selectedTextSettable": selectedSettable]
}

/// Non-content facts that tell one kind of field from another: DOM classes and id, and how many web areas
/// (pages or embedded frames) sit above the element.
@MainActor
private func identity(_ element: AXUIElement) -> [String: Any] {
    var classes: CFTypeRef?
    let classList = AXUIElementCopyAttributeValue(element, "AXDOMClassList" as CFString, &classes) == .success ? (classes as? [String]) ?? [] : []
    let domID = string(element, "AXDOMIdentifier") ?? ""
    var webAreas = 0, cursor: AXUIElement? = element, depth = 0
    while let node = cursor, depth < 80 {
        if string(node, kAXRoleAttribute) == "AXWebArea" { webAreas += 1 }
        var parent: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parent) == .success, let parent,
              CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
        cursor = (parent as! AXUIElement); depth += 1
    }
    var names: CFArray?
    AXUIElementCopyAttributeNames(element, &names)
    var highest: CFTypeRef?
    let highestIsSelf = AXUIElementCopyAttributeValue(element, "AXHighestEditableAncestor" as CFString, &highest) == .success
        && highest.map { CFGetTypeID($0) == AXUIElementGetTypeID() && CFEqual($0, element) } == true
    return ["domClassList": classList, "domIdentifier": domID, "webAreaAncestors": webAreas, "highestEditableIsSelf": highestIsSelf,
            "attributeNames": (names as? [String]) ?? []]
}
