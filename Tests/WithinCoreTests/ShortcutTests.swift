import XCTest
@testable import WithinCore

final class ShortcutTests: XCTestCase {
    func testShortcutRestorationMigratesBothLegacyPresetsAndRejectsInvalidData() throws {
        XCTAssertEqual(DictationShortcut.restored(from: nil, legacyAlternate: true), .controlShiftD)
        XCTAssertEqual(DictationShortcut.restored(from: Data("broken".utf8), legacyAlternate: false), .controlShiftSpace)
        let data = try JSONEncoder().encode(DictationShortcut.rightControl)
        XCTAssertEqual(DictationShortcut.restored(from: data, legacyAlternate: false), .rightControl)
        let invalid = DictationShortcut(keyCode: 2, modifiers: 0, keyLabel: "D")
        XCTAssertEqual(DictationShortcut.restored(from: try JSONEncoder().encode(invalid), legacyAlternate: true), .controlShiftD)
    }
    func testShortcutValidationKeepsTypingAndEscapeAvailable() {
        XCTAssertFalse(DictationShortcut(keyCode: 0, modifiers: 0, keyLabel: "A").isValid)
        XCTAssertFalse(DictationShortcut(keyCode: 0, modifiers: DictationShortcut.shift, keyLabel: "A").isValid)
        XCTAssertFalse(DictationShortcut(keyCode: 53, modifiers: DictationShortcut.control, keyLabel: "Escape").isValid)
        XCTAssertFalse(DictationShortcut(keyCode: 63, modifiers: 0, keyLabel: "Fn").isValid)
        XCTAssertTrue(DictationShortcut(keyCode: 40, modifiers: DictationShortcut.command | DictationShortcut.option, keyLabel: "K").isValid)
        XCTAssertTrue(DictationShortcut.rightControl.isValid)
        let left = DictationShortcut(keyCode: 59, modifiers: 0, keyLabel: "Left Control")
        XCTAssertTrue(left.isValid)
        XCTAssertNotEqual(left, .rightControl)
        XCTAssertEqual(left.displayName, "Left Control")
        XCTAssertEqual(DictationShortcut.rightControl.displayName, "Right Control")
        XCTAssertFalse(DictationShortcut(keyCode: 56, modifiers: 0, keyLabel: "Left Shift").isValid)
        XCTAssertFalse(DictationShortcut(keyCode: 55, modifiers: 0, keyLabel: "Left Command").isValid)
    }
    func testShortcutValidationPreservesEditingSystemAndOptionTyping() {
        for code: UInt16 in [0, 6, 7, 8, 9, 12, 13, 48, 49] {
            XCTAssertFalse(DictationShortcut(keyCode: code, modifiers: DictationShortcut.command, keyLabel: "Key").isValid)
        }
        XCTAssertFalse(DictationShortcut(keyCode: 37, modifiers: DictationShortcut.option, keyLabel: "L").isValid)
        XCTAssertFalse(DictationShortcut(keyCode: 20, modifiers: DictationShortcut.command | DictationShortcut.shift, keyLabel: "3").isValid)
        XCTAssertFalse(DictationShortcut(keyCode: 48, modifiers: DictationShortcut.control, keyLabel: "Tab").isValid)
        XCTAssertTrue(DictationShortcut.controlShiftSpace.isValid)
        XCTAssertTrue(DictationShortcut.controlShiftD.isValid)
        XCTAssertTrue(DictationShortcut(keyCode: 49, modifiers: DictationShortcut.option, keyLabel: "Space").isValid)
        XCTAssertTrue(DictationShortcut(keyCode: 105, modifiers: 0, keyLabel: "F13").isValid)
        XCTAssertEqual(DictationShortcut(keyCode: 105, modifiers: 0, keyLabel: "F13").displayName, "F13")
        XCTAssertEqual(DictationShortcut.controlShiftD.accessibilityName, "Control Shift D")
        XCTAssertEqual(DictationShortcut.restored(from: nil, legacyAlternate: false), .controlShiftSpace)
    }
    func testHoldCannotStopIndependentlyStartedRecording() {
        var gesture = ShortcutGesture()
        // Menu or Practice button already started a recording: pressing and releasing Hold must not stop it.
        XCTAssertNil(gesture.down(mode: .hold, isActive: true))
        XCTAssertNil(gesture.up())
        // Afterwards a normal Hold starts and stops normally.
        XCTAssertEqual(gesture.down(mode: .hold, isActive: false), .start)
        XCTAssertEqual(gesture.up(), .stop)
    }
    func testHybridModeTapsToToggleAndHoldsToTalk() {
        var gesture = ShortcutGesture()
        // Quick tap starts and stays running after release; second press stops.
        XCTAssertEqual(gesture.down(mode: .hybrid, isActive: false), .start)
        XCTAssertNil(gesture.up(heldLongEnough: false))
        XCTAssertEqual(gesture.down(mode: .hybrid, isActive: true), .stop)
        XCTAssertNil(gesture.up(heldLongEnough: false))
        // Deliberate hold starts and stops on release.
        XCTAssertEqual(gesture.down(mode: .hybrid, isActive: false), .start)
        XCTAssertEqual(gesture.up(heldLongEnough: true), .stop)
    }
    func testResetClearsLatchedGestureOutsideActiveRecording() {
        var gesture = ShortcutGesture()
        XCTAssertEqual(gesture.down(mode: .hold, isActive: false), .start)
        gesture.reset()
        // Even without a delivered key-up, next press works cleanly.
        XCTAssertEqual(gesture.down(mode: .hold, isActive: false), .start)
        XCTAssertEqual(gesture.up(), .stop)
    }
    func testInterruptIfArmingDoesNotCancelActiveModifierHold() {
        var gesture = ModifierShortcutGesture()
        gesture.down(isAlone: true)
        gesture.interruptIfArming()
        XCTAssertNil(gesture.activateIfStillHeld())
        XCTAssertNil(gesture.up())
        gesture.down(isAlone: true)
        XCTAssertEqual(gesture.activateIfStillHeld(), .press)
        // Once active, scrolling or clicking calls interruptIfArming and must NOT discard the active hold.
        gesture.interruptIfArming()
        XCTAssertTrue(gesture.isActive)
        XCTAssertEqual(gesture.up(), .release)
    }
    func testModifierHoldAndMissedReleaseRearm() {
        var gesture = ModifierShortcutGesture()
        gesture.down(isAlone: true)
        XCTAssertEqual(gesture.activateIfStillHeld(), .press)
        XCTAssertNil(gesture.activateIfStillHeld())
        XCTAssertEqual(gesture.up(observed: false), .release)
        XCTAssertNil(gesture.up())
        gesture.down(isAlone: true)
        XCTAssertEqual(gesture.activateIfStillHeld(), .press)
        XCTAssertEqual(gesture.up(), .release)
    }
    func testShortModifierTapNeedsAnObservedRelease() {
        var gesture = ModifierShortcutGesture()
        gesture.down(isAlone: true)
        XCTAssertEqual(gesture.up(), .tap)
        gesture.down(isAlone: true)
        XCTAssertNil(gesture.up(observed: false))
    }
    func testOrdinaryModifierKeyCombinationDoesNotActivate() {
        var gesture = ModifierShortcutGesture()
        gesture.down(isAlone: true)
        XCTAssertNil(gesture.interrupt())
        XCTAssertNil(gesture.activateIfStillHeld())
        XCTAssertNil(gesture.up())
        gesture.down(isAlone: false)
        XCTAssertNil(gesture.activateIfStillHeld())
        XCTAssertNil(gesture.up())
    }
    func testAddingAKeyDuringModifierHoldCancelsOnce() {
        var gesture = ModifierShortcutGesture()
        gesture.down(isAlone: true)
        XCTAssertEqual(gesture.activateIfStillHeld(), .press)
        XCTAssertEqual(gesture.interrupt(), .cancel)
        XCTAssertNil(gesture.interrupt())
        XCTAssertNil(gesture.up())
    }
    func testHoldReleaseAndRepeat() {
        var gesture = ShortcutGesture()
        XCTAssertEqual(gesture.down(mode: .hold, isActive: false), .start)
        XCTAssertNil(gesture.down(mode: .hold, isActive: true))
        XCTAssertEqual(gesture.up(), .stop)
        XCTAssertNil(gesture.up())
    }
    func testToggleIgnoresRelease() {
        var gesture = ShortcutGesture()
        XCTAssertEqual(gesture.down(mode: .toggle, isActive: false), .start)
        XCTAssertNil(gesture.up())
        XCTAssertEqual(gesture.down(mode: .toggle, isActive: true), .stop)
        XCTAssertNil(gesture.up())
    }
    func testAMissedToggleReleaseDoesNotSwallowTheStopPress() {
        var gesture = ShortcutGesture()
        XCTAssertEqual(gesture.down(mode: .toggle, isActive: false), .start)
        // Still held: nothing changes.
        gesture.clearMissedToggleRelease(chordHeld: true)
        XCTAssertNil(gesture.down(mode: .toggle, isActive: true))
        // The release never arrived, but the keys are up: the next press stops the recording.
        gesture.clearMissedToggleRelease(chordHeld: false)
        XCTAssertEqual(gesture.down(mode: .toggle, isActive: true), .stop)
        // A held hold-mode press is never cleared this way: its release stops the recording.
        var hold = ShortcutGesture()
        XCTAssertEqual(hold.down(mode: .hold, isActive: false), .start)
        hold.clearMissedToggleRelease(chordHeld: false)
        XCTAssertEqual(hold.up(), .stop)
    }
    func testChangingModeWhileHeldStillStopsHold() {
        var gesture = ShortcutGesture()
        XCTAssertEqual(gesture.down(mode: .hold, isActive: false), .start)
        XCTAssertNil(gesture.down(mode: .toggle, isActive: true))
        XCTAssertEqual(gesture.up(), .stop)
    }
    func testPollingKeepsHeldRecordingActiveThroughRepeats() {
        var gesture = ShortcutGesture()
        XCTAssertEqual(gesture.down(mode: .hold, isActive: false), .start)
        for _ in 0..<100 {
            XCTAssertNil(gesture.poll(chordHeld: true))
            XCTAssertNil(gesture.down(mode: .hold, isActive: true))
        }
        XCTAssertEqual(gesture.up(), .stop)
    }
    func testMissedKeyUpStopsAndRearmsNextHold() {
        var gesture = ShortcutGesture()
        XCTAssertEqual(gesture.down(mode: .hold, isActive: false), .start)
        XCTAssertEqual(gesture.poll(chordHeld: false), .stop)
        XCTAssertNil(gesture.poll(chordHeld: false))
        XCTAssertNil(gesture.up())
        XCTAssertEqual(gesture.down(mode: .hold, isActive: false), .start)
        XCTAssertEqual(gesture.up(), .stop)
    }
    func testPollingAfterDeliveredReleaseDoesNotStopTwice() {
        var gesture = ShortcutGesture()
        XCTAssertEqual(gesture.down(mode: .hold, isActive: false), .start)
        XCTAssertEqual(gesture.up(), .stop)
        XCTAssertNil(gesture.poll(chordHeld: false))
    }
    func testPolledReleasePreservesModeChosenAtPress() {
        var gesture = ShortcutGesture()
        XCTAssertEqual(gesture.down(mode: .hold, isActive: false), .start)
        XCTAssertNil(gesture.down(mode: .toggle, isActive: true))
        XCTAssertEqual(gesture.poll(chordHeld: false), .stop)
        XCTAssertEqual(gesture.down(mode: .toggle, isActive: false), .start)
        XCTAssertNil(gesture.poll(chordHeld: false))
        XCTAssertEqual(gesture.down(mode: .toggle, isActive: true), .stop)
    }

    func testUnseenModifierIsReportedOnlyAfterTheGraceAndWithoutAnEvent() {
        var detector = UnseenModifierDetector()
        XCTAssertNil(detector.poll(held: [], at: 0))
        XCTAssertNil(detector.poll(held: [62], at: 0.05))
        XCTAssertNil(detector.poll(held: [62], at: 0.15))
        XCTAssertNil(detector.poll(held: [62], at: 0.25))
        XCTAssertEqual(detector.poll(held: [62], at: 0.31), 62)
        XCTAssertNil(detector.poll(held: [], at: 0.4))
    }

    func testAGapBetweenReadingsRestartsTheWait() {
        var detector = UnseenModifierDetector()
        XCTAssertNil(detector.poll(held: [], at: 0))
        XCTAssertNil(detector.poll(held: [61], at: 0.05))
        // The main thread stalled: the queued event may still arrive, so the wait starts over.
        XCTAssertNil(detector.poll(held: [61], at: 0.45))
        detector.received(61, down: true)
        XCTAssertNil(detector.poll(held: [61], at: 0.5))
        XCTAssertNil(detector.poll(held: [61], at: 1.0))
    }

    func testASwallowedSecondPressIsReportedEvenWithoutAReadingBetweenPresses() {
        var detector = UnseenModifierDetector()
        XCTAssertNil(detector.poll(held: [], at: 0))
        detector.received(61, down: true)
        detector.received(61, down: false)
        // The second press arrives before any reading saw the key up, and its events never reach the recorder.
        XCTAssertNil(detector.poll(held: [61], at: 0.05))
        XCTAssertNil(detector.poll(held: [61], at: 0.15))
        XCTAssertNil(detector.poll(held: [61], at: 0.25))
        XCTAssertEqual(detector.poll(held: [61], at: 0.35), 61)
    }

    func testDeliveredModifierIsNeverReported() {
        var detector = UnseenModifierDetector()
        XCTAssertNil(detector.poll(held: [], at: 0))
        detector.received(61, down: true)
        for step in 1...20 { XCTAssertNil(detector.poll(held: [61], at: Double(step) * 0.05)) }
        // A later press of the same key starts over.
        XCTAssertNil(detector.poll(held: [], at: 1.05))
        for step in 22...26 { XCTAssertNil(detector.poll(held: [61], at: Double(step) * 0.05)) }
        XCTAssertEqual(detector.poll(held: [61], at: 1.4), 61)
    }

    func testADeliveredReleaseOfAKeyHeldAtOpeningCountsAsSeenUp() {
        var detector = UnseenModifierDetector()
        XCTAssertNil(detector.poll(held: [61], at: 0))
        detector.received(61, down: false)
        // A swallowed second press before any reading saw the key up is still reported.
        XCTAssertNil(detector.poll(held: [61], at: 0.05))
        XCTAssertNil(detector.poll(held: [61], at: 0.15))
        XCTAssertNil(detector.poll(held: [61], at: 0.25))
        XCTAssertEqual(detector.poll(held: [61], at: 0.35), 61)
    }

    func testKeyHeldWhenTheRecorderOpensIsIgnored() {
        var detector = UnseenModifierDetector()
        for step in 0...10 { XCTAssertNil(detector.poll(held: [62], at: Double(step) * 0.05)) }
        XCTAssertNil(detector.poll(held: [], at: 0.55))
        for step in 12...16 { XCTAssertNil(detector.poll(held: [62], at: Double(step) * 0.05)) }
        XCTAssertEqual(detector.poll(held: [62], at: 0.9), 62)
    }
}
