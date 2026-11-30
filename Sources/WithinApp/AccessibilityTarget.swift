import AppKit
import Carbon
import ApplicationServices
import WithinCore

/// Conservative adapter. Retains AX identities, never field values or window titles.
@MainActor
final class AccessibilityTarget {
    let application: NSRunningApplication
    let appElement: AXUIElement
    let window: AXUIElement
    let element: AXUIElement
    private var observer: AXObserver?
    private(set) var focusChanged = false

    var appName: String { application.localizedName ?? "Original app" }

    private init(application: NSRunningApplication, app: AXUIElement,
                 window: AXUIElement, element: AXUIElement) {
        self.application = application
        self.appElement = app
        self.window = window
        self.element = element
    }

    static func capture(allowUnsupported: Bool = false) -> Result<(target: AccessibilityTarget, canReplaceSelection: Bool), TargetError> {
        guard !IsSecureEventInputEnabled() else { return .failure(.blocked(.secureField)) }
        guard AXIsProcessTrusted() else { return .failure(.blocked(.permissionRequired)) }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return .failure(.blocked(.targetUnavailable))
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        let pass = AXReadPass()
        guard let focus = focusedPair(in: axApp, pass: pass) else {
            return .failure(pass.stalled ? .unresponsive : .blocked(.targetUnavailable))
        }
        let target = AccessibilityTarget(application: app, app: axApp, window: focus.window, element: focus.element)
        let evidence = target.evidence(focus: focus, pass: pass, ignoreFocusHistory: false, forCompatibilityPaste: false)
        guard !pass.stalled else { return .failure(.unresponsive) }
        if let reason = evidence.blockReason, reason != .unsupported || !allowUnsupported { return .failure(.blocked(reason)) }
        // If an app cannot publish focus changes, Within refuses automatic insertion.
        guard target.startObserving(pass: pass) else { return .failure(pass.stalled ? .unresponsive : .blocked(.unsupported)) }
        guard !pass.stalled else { target.stopObserving(); return .failure(.unresponsive) }
        return .success((target, evidence.canReplaceSelection))
    }

    func evidence(ignoreFocusHistory: Bool = false, forCompatibilityPaste: Bool = false) -> TargetEvidence {
        guard !IsSecureEventInputEnabled() else { return .init(secure: true) }
        guard AXIsProcessTrusted() else { return .init(permissionGranted: false) }
        let pass = AXReadPass()
        guard let focus = Self.focusedPair(in: appElement, pass: pass) else { return .init(targetAlive: false) }
        let snapshot = evidence(focus: focus, pass: pass, ignoreFocusHistory: ignoreFocusHistory, forCompatibilityPaste: forCompatibilityPaste)
        return pass.stalled ? .init(targetAlive: false) : snapshot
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

    func replaceSelection(with text: String) -> Bool {
        // Revalidate again as close as possible to the write. AX does not offer an atomic
        // focus-and-write transaction; the remaining race is a Phase 0 test requirement.
        guard evidence().blockReason == nil else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    func restoreOriginalTarget() -> Bool {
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

    func markFocusChanged() { focusChanged = true }

    func stopObserving() {
        guard let observer else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        self.observer = nil
    }

    private func startObserving(pass: AXReadPass) -> Bool {
        var newObserver: AXObserver?
        let callback: AXObserverCallback = { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<AccessibilityTarget>.fromOpaque(context).takeUnretainedValue().markFocusChanged()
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
final class AXReadPass {
    private let deadline: ContinuousClock.Instant
    private var failedRequest = false
    var stalled: Bool { failedRequest || ContinuousClock.now >= deadline }

    init(deadline: ContinuousClock.Instant = .now.advanced(by: .milliseconds(650))) {
        self.deadline = deadline
    }

    func request(_ object: AXUIElement, _ operation: () -> AXError) -> AXError {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard !failedRequest, remaining > .zero else { return .cannotComplete }
        let parts = remaining.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        guard AXUIElementSetMessagingTimeout(object, Float(min(0.2, seconds))) == .success else {
            failedRequest = true
            return .cannotComplete
        }
        let result = operation()
        if result == .cannotComplete { failedRequest = true }
        return result
    }

    func secureStatus(_ element: AXUIElement) -> Bool? {
        guard let role = string(element, kAXRoleAttribute),
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role) else { return nil }
        var cursor: AXUIElement? = element
        // Inspect non-content ancestors too; never ask for AXValue or AXSelectedText.
        for depth in 0..<16 {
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

    func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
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

enum TargetError: Error {
    case blocked(RecoveryReason)
    case unresponsive
}
