import AppKit
import Carbon
import ApplicationServices
import WithinCore

/// Conservative adapter. Retains AX identities, never field values or window titles.
@MainActor
public final class AccessibilityTarget {
    public let application: NSRunningApplication
    public let appElement: AXUIElement
    public let window: AXUIElement
    public let element: AXUIElement
    private var observer: AXObserver?
    public private(set) var focusChanged = false
    /// Chromium-based apps can report a direct write as done without applying it, so their writes are checked.
    public let checksWrites: Bool
    /// The focused element's role at capture, such as AXTextArea. Not content.
    public let role: String?
    /// A rich-text editor root in the app's top-level page: its own highest editable ancestor, with exactly one web
    /// area above it. A text box inside an embedded frame, such as an interactive artifact, has a second web area.
    public let editorRoot: Bool

    public var appName: String { capturedAppName ?? "Original app" }
    /// The app's name as macOS showed it at capture, kept in case the app quits before the words arrive.
    public let capturedAppName: String?

    /// Message boxes verified live to drop a direct write and accept typed text: Claude's (an AXTextArea in
    /// com.anthropic.claudefordesktop). Typing goes nowhere else until a probe run validates another app.
    public static let typingApps: Set<String> = ["com.anthropic.claudefordesktop"]
    /// Delivery types into this field instead of writing to it directly.
    public var typesInstead: Bool {
        checksWrites && editorRoot && role == kAXTextAreaRole && application.bundleIdentifier.map(Self.typingApps.contains) == true
    }

    private init(application: NSRunningApplication, app: AXUIElement,
                 window: AXUIElement, element: AXUIElement, checksWrites: Bool, role: String?, editorRoot: Bool) {
        self.application = application
        self.appElement = app
        self.window = window
        self.element = element
        self.checksWrites = checksWrites
        self.role = role
        self.editorRoot = editorRoot
        let name = application.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.capturedAppName = name?.isEmpty == false ? name : nil
    }

    /// `expected` is the app that was in front at the shortcut; capture fails if another app is in front now.
    /// `expectedWindow`, when it could be read at the shortcut, must still be that app's focused window: a switch to
    /// another window during the lookup fails the capture rather than moving the words there.
    public static func capture(expected: NSRunningApplication? = nil, expectedWindow: AXUIElement? = nil, allowUnsupported: Bool = false,
                        budget: Duration = .milliseconds(650)) -> Result<(target: AccessibilityTarget, canReplaceSelection: Bool), TargetError> {
        guard !IsSecureEventInputEnabled() else { return .failure(.blocked(.secureField)) }
        guard AXIsProcessTrusted() else { return .failure(.blocked(.permissionRequired)) }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return .failure(.blocked(.noTextField))
        }
        if let expected, expected.processIdentifier != app.processIdentifier { return .failure(.blocked(.focusChanged)) }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        let chromium = ChromiumApps.contains(app)
        if chromium { ChromiumApps.wake(app, element: axApp) }
        let pass = AXReadPass(deadline: .now.advanced(by: budget))
        // Found nothing at the start: say so, rather than that a field went away.
        guard let focus = focusedPair(in: axApp, pass: pass) else {
            return .failure(pass.stalled ? .unresponsive : .noFocus)
        }
        if let expectedWindow, !CFEqual(focus.window, expectedWindow) { return .failure(.blocked(.focusChanged)) }
        let role = pass.role(focus.element)
        // Only a field that could be typed into needs the editor-root walk.
        let typingCandidate = chromium && role == kAXTextAreaRole && app.bundleIdentifier.map(typingApps.contains) == true
        let target = AccessibilityTarget(application: app, app: axApp, window: focus.window, element: focus.element,
                                         checksWrites: chromium, role: role,
                                         editorRoot: typingCandidate && pass.isTopLevelEditorRoot(focus.element))
        let evidence = target.evidence(focus: focus, pass: pass, ignoreFocusHistory: false, forCompatibilityPaste: false)
        guard !pass.stalled else { return .failure(.unresponsive) }
        if let reason = evidence.blockReason, reason != .unsupported || !allowUnsupported {
            return .failure(.blocked(reason == .targetUnavailable ? .noTextField : reason))
        }
        // If an app cannot publish focus changes, Within refuses automatic insertion.
        guard target.startObserving(pass: pass) else { return .failure(pass.stalled ? .unresponsive : .blocked(.unsupported)) }
        guard !pass.stalled else { target.stopObserving(); return .failure(.unresponsive) }
        return .success((target, evidence.canReplaceSelection))
    }

    public func evidence(ignoreFocusHistory: Bool = false, forCompatibilityPaste: Bool = false) -> TargetEvidence {
        guard !IsSecureEventInputEnabled() else { return .init(secure: true) }
        guard AXIsProcessTrusted() else { return .init(permissionGranted: false) }
        let pass = AXReadPass()
        guard let focus = Self.focusedPair(in: appElement, pass: pass) else { return .init(targetAlive: false) }
        let snapshot = evidence(focus: focus, pass: pass, ignoreFocusHistory: ignoreFocusHistory, forCompatibilityPaste: forCompatibilityPaste)
        return pass.stalled ? .init(targetAlive: false) : snapshot
    }

    /// One quick read of the app's focus, right before a paste: still this window and this field, and no focus change
    /// noticed since. False when it can't be read in time.
    public func focusUnchanged() -> Bool {
        guard !focusChanged, !application.isTerminated else { return false }
        let pass = AXReadPass(deadline: .now.advanced(by: .milliseconds(250)))
        guard let focus = Self.focusedPair(in: appElement, pass: pass), !pass.stalled else { return false }
        return CFEqual(focus.window, window) && CFEqual(focus.element, element)
    }

    private typealias Focus = (window: AXUIElement, element: AXUIElement)

    private static func focusedPair(in app: AXUIElement, pass: AXReadPass) -> Focus? {
        let names = [kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute] as CFArray
        var values: CFArray?
        if pass.request(app, { AXUIElementCopyMultipleAttributeValues(app, names, [], &values) }) == .success,
           let pair = values as? [AnyObject], pair.count == 2,
           CFGetTypeID(pair[0]) == AXUIElementGetTypeID(), CFGetTypeID(pair[1]) == AXUIElementGetTypeID() {
            return (pair[0] as! AXUIElement, pair[1] as! AXUIElement)
        }
        // Some accessibility providers implement only the individual attribute queries.
        guard let window = pass.element(app, kAXFocusedWindowAttribute),
              let element = pass.element(app, kAXFocusedUIElementAttribute) else { return nil }
        return (window, element)
    }

    private func evidence(focus: Focus, pass: AXReadPass, ignoreFocusHistory: Bool, forCompatibilityPaste: Bool) -> TargetEvidence {
        guard !application.isTerminated,
              let owningWindow = pass.element(element, kAXWindowAttribute),
              CFEqual(window, owningWindow) else { return .init(targetAlive: false) }
        var settable = DarwinBoolean(false)
        let canWrite = pass.request(element, { AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) }) == .success && settable.boolValue
        return TargetEvidence(
            sameApplication: NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
            sameWindow: CFEqual(focus.window, window),
            sameElement: CFEqual(focus.element, element),
            focusChanged: !ignoreFocusHistory && focusChanged,
            secure: pass.secureStatus(element),
            canReplaceSelection: canWrite || forCompatibilityPaste
        )
    }

    public func replaceSelection(with text: String) -> Bool {
        // Revalidate again as close as possible to the write. AX does not offer an atomic
        // focus-and-write transaction; the remaining race is a Phase 0 test requirement.
        guard evidence().blockReason == nil else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    /// The field's length and selection, never its text. Empty when the app doesn't report them; nil when it didn't
    /// answer in time, which is not the same as not supporting them.
    public func snapshot() -> FieldSnapshot? {
        let pass = AXReadPass(deadline: .now.advanced(by: .milliseconds(250)))
        var snapshot = FieldSnapshot()
        var count: CFTypeRef?
        if pass.request(element, { AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) }) == .success,
           let count, CFGetTypeID(count) == CFNumberGetTypeID() { snapshot.characters = (count as! NSNumber).intValue }
        var selection: CFTypeRef?
        var range = CFRange()
        if pass.request(element, { AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selection) }) == .success,
           let selection, CFGetTypeID(selection) == AXValueGetTypeID(), AXValueGetValue(selection as! AXValue, .cfRange, &range) {
            snapshot.selectionLocation = range.location; snapshot.selectionLength = range.length
        }
        return pass.stalled ? nil : snapshot
    }

    public func restoreOriginalTarget() -> Bool {
        stopObserving()
        let pass = AXReadPass()
        guard AXIsProcessTrusted(), !application.isTerminated,
              pass.secureStatus(element) == false,
              let owningWindow = pass.element(element, kAXWindowAttribute), CFEqual(owningWindow, window) else { return false }
        guard application.activate(options: []),
              AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success,
              AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { return false }
        focusChanged = false
        return true
    }

    public func markFocusChanged() { focusChanged = true }

    /// After an explicit Return has refocused the field, watch it again so typing stops if focus moves.
    @discardableResult public func resumeObserving() -> Bool {
        stopObserving(); focusChanged = false
        return startObserving(pass: AXReadPass(deadline: .now.advanced(by: .milliseconds(250))))
    }

    /// With no checked field: what stops a paste into this app, judged from whatever is focused in it now. Nothing
    /// focused, or an element with no text role, lets it go; a text field must be known not to be protected. An app
    /// that doesn't answer in time stops it, since its focused field can't be checked.
    public static func pasteBlockWithoutField(in app: NSRunningApplication) -> RecoveryReason? {
        let pass = AXReadPass(deadline: .now.advanced(by: .milliseconds(650)))
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        let error = pass.request(axApp) { AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &value) }
        // Only an explicit "no value" means nothing is focused; any other error leaves the focused element unknown.
        if error == .noValue, !pass.stalled { return nil }
        guard error == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID(), !pass.stalled else { return .unknownSafety }
        let element = value as! AXUIElement
        // A focused element whose role can't be read could be a protected field.
        guard let role = pass.role(element), !pass.stalled else { return .unknownSafety }
        // Whatever its role, an element inside a protected field stops the paste: the walk goes up from any element.
        let secure = pass.secureStatus(element, anyRole: true)
        guard !pass.stalled else { return .unknownSafety }
        return PasteFallback.blockForFocus(role: role, secure: secure)
    }

    /// The app's focused window, readable before an Electron app's web content tree is.
    public static func focusedWindow(of app: NSRunningApplication) -> AXUIElement? {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        return AXReadPass(deadline: .now.advanced(by: .milliseconds(150))).element(element, kAXFocusedWindowAttribute)
    }

    /// The observer's callback holds an unretained pointer to this target, so the observer must never outlive it.
    isolated deinit { stopObserving() }

    public func stopObserving() {
        guard let observer else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        self.observer = nil
    }

    private func startObserving(pass: AXReadPass) -> Bool {
        var newObserver: AXObserver?
        let callback: AXObserverCallback = { _, changedElement, notification, context in
            guard let context else { return }
            let name = notification as String
            MainActor.assumeIsolated {
                let target = Unmanaged<AccessibilityTarget>.fromOpaque(context).takeUnretainedValue()
                // Spurious same-element or same-window AX notifications (common in Electron/WebKit) are not focus changes.
                if name == kAXFocusedWindowChangedNotification, CFEqual(changedElement, target.window) { return }
                if name == kAXFocusedUIElementChangedNotification, CFEqual(changedElement, target.element) { return }
                target.markFocusChanged()
            }
        }
        guard AXObserverCreate(application.processIdentifier, callback, &newObserver) == .success,
              let newObserver else { return false }
        let context = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification] {
            guard pass.request(appElement, { AXObserverAddNotification(newObserver, appElement, name as CFString, context) }) == .success else { return false }
        }
        observer = newObserver
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
        return true
    }

}

/// Limit waits on each distinct AX object and across a target inspection. An unresponsive
/// provider ends the pass, including any single-attribute fallback, before capture or insertion.
public final class AXReadPass {
    private let deadline: ContinuousClock.Instant
    private var failedRequest = false
    public var stalled: Bool { failedRequest || ContinuousClock.now >= deadline }

    public init(deadline: ContinuousClock.Instant = .now.advanced(by: .milliseconds(650))) {
        self.deadline = deadline
    }

    public func request(_ object: AXUIElement, _ operation: () -> AXError) -> AXError {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard !failedRequest, remaining > .zero else { return .cannotComplete }
        let parts = remaining.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        guard AXUIElementSetMessagingTimeout(object, Float(min(0.2, seconds))) == .success else {
            failedRequest = true
            return .cannotComplete
        }
        // Reset to the default timeout afterwards so a small remaining budget never leaks onto later writes.
        defer { _ = AXUIElementSetMessagingTimeout(object, 0) }
        let result = operation()
        if result == .cannotComplete { failedRequest = true }
        return result
    }

    /// Whether the element or anything above it is a protected field: nil when unknown. Only text roles are judged,
    /// unless `anyRole`, for an element focused with no field to check.
    public func secureStatus(_ element: AXUIElement, anyRole: Bool = false) -> Bool? {
        guard let role = string(element, kAXRoleAttribute),
              anyRole || [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role) else { return nil }
        var cursor: AXUIElement? = element
        // Inspect non-content ancestors too; never ask for AXValue or AXSelectedText. Web pages nest deeply:
        // Claude's message box sits 34 levels below its window, so the walk allows 64 before giving up as unknown.
        // An element that isn't a text field can only be inside a protected one a few levels up, so its walk stops after
        // 8 levels with none found: a deep page can't make a fieldless paste slow, or refuse it for running out of time.
        let isTextRole = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role)
        for depth in 0..<64 {
            if !isTextRole && depth == 8 { return false }
            guard let node = cursor else { return nil }
            let nodeRole = depth == 0 ? role : string(node, kAXRoleAttribute)
            var value: CFTypeRef?
            let error = request(node) { AXUIElementCopyAttributeValue(node, kAXSubroleAttribute as CFString, &value) }
            if error == .success, let value, CFGetTypeID(value) == CFStringGetTypeID(),
               (value as! String) == kAXSecureTextFieldSubrole { return true }
            guard [.success, .noValue, .attributeUnsupported].contains(error) else { return nil }
            if nodeRole == kAXWindowRole || nodeRole == kAXApplicationRole { return false }
            cursor = self.element(node, kAXParentAttribute)
        }
        return nil
    }

    public func role(_ element: AXUIElement) -> String? { string(element, kAXRoleAttribute) }

    /// The element is its own highest editable ancestor (a rich-text editor root, not a form field inside one) and
    /// exactly one web area sits above it (the top-level page, not an embedded frame), confirmed all the way to the
    /// window or application root. Roles only, never content.
    public func isTopLevelEditorRoot(_ target: AXUIElement) -> Bool {
        guard let highest = element(target, "AXHighestEditableAncestor"), CFEqual(highest, target) else { return false }
        var webAreas = 0, reachedRoot = false, cursor: AXUIElement? = target
        for _ in 0..<80 {
            guard let node = cursor else { break }
            let nodeRole = string(node, kAXRoleAttribute)
            if nodeRole == "AXWebArea" { webAreas += 1 }
            if webAreas > 1 || stalled { return false }
            if nodeRole == kAXWindowRole || nodeRole == kAXApplicationRole { reachedRoot = true; break }
            cursor = element(node, kAXParentAttribute)
        }
        return reachedRoot && webAreas == 1 && !stalled
    }

    public func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard request(element, { AXUIElementCopyAttributeValue(element, attribute as CFString, &value) }) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard request(element, { AXUIElementCopyAttributeValue(element, attribute as CFString, &value) }) == .success,
              let value, CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return value as? String
    }
}

public enum TargetError: Error {
    case blocked(RecoveryReason)
    /// The app answered, and nothing in it is focused.
    case noFocus
    case unresponsive
}

/// Electron apps and Chromium browsers. They build their accessibility tree only once an assistive app asks,
/// so until then they report no focused text field, and they can accept a direct write without applying it.
@MainActor
public enum ChromiumApps {
    private static var known: [URL: Bool] = [:]
    /// When Within first set Electron's switch on each launch, and what the app answered.
    private static var woken: [String: (at: ContinuousClock.Instant, result: AXError)] = [:]

    /// One launch of one app; a relaunch or a reused process ID starts fresh.
    private static func key(_ app: NSRunningApplication) -> String {
        "\(app.processIdentifier)-\(app.launchDate?.timeIntervalSinceReferenceDate ?? 0)"
    }

    /// True only shortly after Within itself switched on an Electron app's tree, while it may still be building.
    /// Chrome answers that the switch is unsupported, so its tree is never expected to appear.
    public static func mayStillBeWaking(_ app: NSRunningApplication, within window: Duration) -> Bool {
        guard let wake = woken[key(app)], wake.result != .attributeUnsupported else { return false }
        return wake.at.duration(to: .now) < window
    }
    public static func wakeResult(_ app: NSRunningApplication) -> AXError? { woken[key(app)]?.result }
    /// When the window for finding a field after this launch's wake-up closes; a later shortcut never extends it.
    public static func wakeDeadline(_ app: NSRunningApplication, window: Duration) -> ContinuousClock.Instant? {
        woken[key(app)].map { $0.at.advanced(by: window) }
    }

    /// Recognized by the renderer helper that every Chromium-based bundle ships, for Electron directly in
    /// Contents/Frameworks and for browsers inside their framework's Helpers folder.
    public static func contains(_ app: NSRunningApplication) -> Bool {
        // A verified app counts whatever its bundle can be read as, so its writes are always checked.
        if app.bundleIdentifier.map(AccessibilityTarget.typingApps.contains) == true { return true }
        guard let bundle = app.bundleURL?.standardizedFileURL else { return false }
        if let answer = known[bundle] { return answer }
        let answer = ChromiumBundle.contains(bundle)
        known[bundle] = answer
        return answer
    }

    /// Pre-warms the Chromium bundle cache off the main actor when an app activates so shortcut press never blocks on disk I/O.
    public static func prewarm(_ app: NSRunningApplication) {
        if app.bundleIdentifier.map(AccessibilityTarget.typingApps.contains) == true { return }
        guard let bundle = app.bundleURL?.standardizedFileURL, known[bundle] == nil else { return }
        Task.detached(priority: .utility) {
            let answer = ChromiumBundle.contains(bundle)
            await MainActor.run { ChromiumApps.known[bundle] = answer }
        }
    }

    /// Sets Electron's documented switch for assistive apps, once per process. Chromium browsers don't
    /// support it and answer that the attribute is unsupported, which changes nothing.
    public static func wake(_ app: NSRunningApplication, element: AXUIElement) {
        let key = key(app)
        guard woken[key] == nil else { return }
        let pass = AXReadPass(deadline: .now.advanced(by: .milliseconds(150)))
        let result = pass.request(element) { AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue) }
        // Some Electron versions report a failure although the switch took effect; only a timeout asks again later.
        if result != .cannotComplete { woken[key] = (.now, result) }
    }
}

/// What a checked delivery into a Chromium-based app achieved.
/// A delivery's result: what happened, the words actually written (with any leading space), and, only when the field's
/// length and caret proved the write, what to remember for spacing the next dictation into the same field.
public struct Delivery {
    public let outcome: CheckedInsert
    public let written: String
    public var memory: InsertionMemory?
    public init(outcome: CheckedInsert, written: String, memory: InsertionMemory? = nil) {
        self.outcome = outcome; self.written = written; self.memory = memory
    }
}

public enum CheckedInsert: Equatable {
    /// The field changed exactly as the words would change it.
    case confirmed
    /// Something was sent, but the field didn't show the expected change. The words may be there.
    case uncertain
    /// Nothing was sent, for this reason.
    case notApplied(RecoveryReason)
}

public extension AccessibilityTarget {
    /// Delivery into a Chromium-based app. A field on the verified typing list gets typed text; any other gets a direct
    /// write checked against its length and selection. A write that isn't confirmed is uncertain, never "nothing
    /// typed", because a renderer may still apply it later.
    /// `started` runs the moment the first write or key event goes out: from then the delivery can't be canceled cleanly.
    func insertChecked(_ words: String, continuing memory: InsertionMemory? = nil,
                       stillCurrent: () -> Bool, started: () -> Void = {}) async -> Delivery {
        if let reason = evidence().blockReason { return Delivery(outcome: .notApplied(reason), written: words) }
        if typesInstead { return await typeChecked(words, continuing: memory, stillCurrent: stillCurrent, started: started) }
        guard let before = snapshot() else { return Delivery(outcome: .notApplied(.unknownSafety), written: words) }
        let text = InsertionSpacing.prefix(for: words, after: memory, now: before) + words
        // The snapshot can take a moment: the destination must still be the same, immediately before the write.
        if let reason = recheck(typing: false, stillCurrent: stillCurrent) { return Delivery(outcome: .notApplied(reason), written: text) }
        started()
        guard setSelectedTextBounded(text) == .success else {
            return Delivery(outcome: .uncertain, written: text)
        }
        guard !before.isEmpty else { return Delivery(outcome: .uncertain, written: text) }
        let settled = await settle(before: before, length: text.utf16.count, window: .milliseconds(600), stillCurrent: stillCurrent)
        guard settled.check == .confirmed else { return Delivery(outcome: .uncertain, written: text) }
        return Delivery(outcome: .confirmed, written: text, memory: settled.after.flatMap { InsertionMemory.proven(inserted: text, before: before, after: $0) })
    }

    /// A direct write into a field outside Chromium. If the field exposes comparable length/selection metadata,
    /// requires positive confirmation (with a brief 150 ms settle window for async native views like WKWebView/Safari)
    /// and returns `.uncertain` on any unchanged, truncated, unreadable, or canceled verification.
    /// Only fields that expose no length/selection metadata at all keep the trusted AX-success path.
    func writeDirect(_ words: String, continuing memory: InsertionMemory? = nil,
                     stillCurrent: () -> Bool = { true }, started: () -> Void = {}) async -> Delivery {
        if let reason = evidence().blockReason { return Delivery(outcome: .notApplied(reason), written: words) }
        // `snapshot()` returns `nil` on AX stall/timeout, and an empty `FieldSnapshot` when the control cleanly
        // reports no length/selection attributes. Never treat a stalled pre-write read as trusted confirmation.
        guard let before = snapshot() else { return Delivery(outcome: .notApplied(.targetUnavailable), written: words) }
        let text = InsertionSpacing.prefix(for: words, after: memory, now: before) + words
        if let reason = recheck(typing: false, stillCurrent: stillCurrent) { return Delivery(outcome: .notApplied(reason), written: text) }
        started()
        guard setSelectedTextBounded(text) == .success else {
            return Delivery(outcome: .uncertain, written: text)
        }
        guard !before.isEmpty else {
            return Delivery(outcome: .confirmed, written: text)
        }
        if let after = snapshot() {
            let check = WriteVerification.check(before: before, after: after, insertedLength: text.utf16.count)
            switch check {
            case .confirmed:
                return Delivery(outcome: .confirmed, written: text, memory: InsertionMemory.proven(inserted: text, before: before, after: after))
            case .unchanged, .uncertain:
                // Give asynchronous native views (e.g. WKWebView/Safari) a brief chance to finish updating before surfacing uncertainty.
                let settled = await settle(before: before, length: text.utf16.count, window: .milliseconds(150), stillCurrent: stillCurrent)
                if settled.check == .confirmed {
                    return Delivery(outcome: .confirmed, written: text, memory: settled.after.flatMap { InsertionMemory.proven(inserted: text, before: before, after: $0) })
                }
                return Delivery(outcome: .uncertain, written: text)
            }
        }
        // Snapshot after write failed even though the field exposed metadata before: treat as uncertain.
        return Delivery(outcome: .uncertain, written: text)
    }

    /// Types the words as keyboard text posted to this app alone. No clipboard. Never Return, Tab or Escape: text
    /// with a line break or any other control code isn't typed, nor while the keyboard isn't a plain layout.
    func typeChecked(_ words: String, continuing memory: InsertionMemory? = nil,
                     stillCurrent: () -> Bool, started: () -> Void = {}) async -> Delivery {
        func notTyped(_ reason: RecoveryReason) -> Delivery { Delivery(outcome: .notApplied(reason), written: words) }
        guard Self.typeable(words) else { return notTyped(.notAccepted) }
        // A shortcut key still held would turn letters into commands; wait up to a second for release.
        for _ in 0..<100 where Self.modifiersDown {
            try? await Task.sleep(for: .milliseconds(10))
            guard stillCurrent(), !Task.isCancelled else { return notTyped(.notAccepted) }
        }
        guard !Self.modifiersDown, Self.plainKeyboardLayout else { return notTyped(.notAccepted) }
        if let reason = evidence().blockReason { return notTyped(reason) }
        guard let before = snapshot(), !before.isEmpty else { return notTyped(.notAccepted) }
        // Spacing is decided from this snapshot, after the wait, right before the first key event.
        let text = InsertionSpacing.prefix(for: words, after: memory, now: before) + words
        // Claude's empty message box counts its empty paragraph as one character; only this field gets that allowance.
        let emptyParagraph = typesInstead
        // A private event source keeps the keyboard's live modifier state out of the typed events. Virtual key 0
        // carries the characters; in Claude's message box Chromium inserts the Unicode string, as the live probe showed.
        let source = CGEventSource(stateID: .privateState)
        let pid = application.processIdentifier
        var typed = 0
        for chunk in Self.chunks(text) {
            if let reason = recheck(typing: true, stillCurrent: stillCurrent) {
                return Delivery(outcome: typed == 0 ? .notApplied(reason) : .uncertain, written: text)
            }
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                return Delivery(outcome: typed == 0 ? .notApplied(.notAccepted) : .uncertain, written: text)
            }
            if typed == 0 { started() }
            let units = Array(chunk.utf16)
            down.flags = []; up.flags = []
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            down.postToPid(pid); up.postToPid(pid)
            typed += units.count
            try? await Task.sleep(for: .milliseconds(4))
        }
        // Keystrokes were sent; if the field doesn't show them, it may still be catching up. Never "nothing typed".
        let settled = await settle(before: before, length: typed, window: .milliseconds(450), emptyParagraph: emptyParagraph,
                                   stillCurrent: stillCurrent)
        guard settled.check == .confirmed else { return Delivery(outcome: .uncertain, written: text) }
        return Delivery(outcome: .confirmed, written: text, memory: settled.after.flatMap { InsertionMemory.proven(inserted: text, before: before, after: $0) })
    }

    /// Checks made immediately before each write or key event, slowest first so the quick ones are freshest:
    /// the app's own focused element (a renderer's focus notification can lag), then the session, protected
    /// input, modifiers and keyboard layout, the focus observer and the frontmost app.
    /// Modifiers and the keyboard layout matter only to typed keys, not to a direct write.
    private func recheck(typing: Bool, stillCurrent: () -> Bool) -> RecoveryReason? {
        let focused = stillFocused()
        if !stillCurrent() || Task.isCancelled { return .notAccepted }
        if IsSecureEventInputEnabled() { return .secureField }
        if typing && (Self.modifiersDown || !Self.plainKeyboardLayout) { return .notAccepted }
        if !focused || focusChanged || application.isTerminated
            || NSWorkspace.shared.frontmostApplication?.processIdentifier != application.processIdentifier { return .focusChanged }
        return nil
    }

    /// Content-free snapshot read off the main actor so polling an app's AX tree during a paste can never AB-BA
    /// deadlock with that app waiting for Within's main thread to serve lazy `NSPasteboard` data.
    nonisolated private static func readSnapshotOffMain(_ element: AXUIElement) -> FieldSnapshot? {
        let pass = AXReadPass(deadline: .now.advanced(by: .milliseconds(250)))
        var snapshot = FieldSnapshot()
        var count: CFTypeRef?
        if pass.request(element, { AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) }) == .success,
           let count, CFGetTypeID(count) == CFNumberGetTypeID() { snapshot.characters = (count as! NSNumber).intValue }
        var selection: CFTypeRef?
        var range = CFRange()
        if pass.request(element, { AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selection) }) == .success,
           let selection, CFGetTypeID(selection) == AXValueGetTypeID(), AXValueGetValue(selection as! AXValue, .cfRange, &range) {
            snapshot.selectionLocation = range.location; snapshot.selectionLength = range.length
        }
        return pass.stalled ? nil : snapshot
    }

    /// Watches the field's length and selection until they show the words arrived or `window` passes. A Chromium
    /// renderer applies a change a little after the event or write that caused it.
    /// AX reads run off `@MainActor` so the main run loop stays free to fulfill lazy clipboard requests during paste.
    func settle(before: FieldSnapshot, length: Int, window: Duration, emptyParagraph: Bool = false,
                        stillCurrent: () -> Bool) async -> (check: WriteCheck, after: FieldSnapshot?) {
        let deadline = ContinuousClock.now.advanced(by: window)
        let targetElement = element
        var latest = WriteCheck.unchanged
        repeat {
            try? await Task.sleep(for: .milliseconds(25))
            guard stillCurrent(), !Task.isCancelled else { return (.uncertain, nil) }
            let after = await Task.detached(priority: .userInitiated) {
                Self.readSnapshotOffMain(targetElement)
            }.value ?? FieldSnapshot()
            guard stillCurrent(), !Task.isCancelled else { return (.uncertain, nil) }
            latest = WriteVerification.check(before: before, after: after, insertedLength: length, emptyParagraphCountsAsOne: emptyParagraph)
            if latest == .confirmed { return (.confirmed, after) }
        } while ContinuousClock.now < deadline
        return (latest, nil)
    }

    /// Bounds AX write latency so a hung target app cannot stall the main thread for the 6 s system default.
    private func setSelectedTextBounded(_ text: String) -> AXError {
        _ = AXUIElementSetMessagingTimeout(element, 0.5)
        defer { _ = AXUIElementSetMessagingTimeout(element, 0) }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
    }

    /// The app still reports this element as focused. One quick request; a slow answer counts as moved.
    private func stillFocused() -> Bool {
        AXReadPass(deadline: .now.advanced(by: .milliseconds(100))).element(appElement, kAXFocusedUIElementAttribute).map { CFEqual($0, element) } ?? false
    }

    private static var modifiersDown: Bool {
        !CGEventSource.flagsState(.combinedSessionState).intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]).isEmpty
    }

    /// The current input source is positively a plain keyboard layout. An input method (Chinese, Japanese, Korean
    /// and the like) may compose typed keys instead of inserting them, and an unreadable source counts as one.
    static var plainKeyboardLayout: Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return false }
        return (Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String) == (kTISTypeKeyboardLayout as String)
    }

    /// The app's focused element right now, or the AX error that came back instead. One quick request.
    static func focusError(of app: NSRunningApplication) -> AXError {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, 0.15)
        return AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &value)
    }

    /// Plain text only: no line breaks, tabs or other control codes, which a field may treat as Send or Next.
    /// Format characters stay allowed (CharacterSet.controlCharacters would also refuse the joiner inside 👩🏽‍💻).
    /// A character longer than one key event can carry isn't typed.
    static func typeable(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control && !CharacterSet.newlines.contains($0) }
            && text.allSatisfy { String($0).utf16.count <= 16 }
    }

    /// Whole characters, at most 16 UTF-16 units per key event.
    static func chunks(_ text: String) -> [String] {
        var chunks: [String] = [], current = ""
        for character in text {
            if !current.isEmpty, current.utf16.count + String(character).utf16.count > 16 { chunks.append(current); current = "" }
            current.append(character)
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
