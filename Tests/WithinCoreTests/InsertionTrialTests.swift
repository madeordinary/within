import XCTest
@testable import WithinCore

final class InsertionTrialTests: XCTestCase {
    func testSuccessfulWriteReleasesPendingText() {
        var trial = InsertionTrial()
        XCTAssertTrue(trial.begin(text: "Synthetic sample"))
        XCTAssertTrue(trial.authorize(TargetEvidence()))
        trial.completeWrite(confirmed: true)
        XCTAssertEqual(trial.phase, .inserted)
        XCTAssertNil(trial.pendingText)
    }

    func testEverySafetyBoundaryPreventsWriteAndPreservesWords() {
        let cases: [(TargetEvidence, RecoveryReason)] = [
            (.init(permissionGranted: false), .permissionRequired),
            (.init(targetAlive: false), .targetUnavailable),
            (.init(sameApplication: false), .focusChanged),
            (.init(sameWindow: false), .focusChanged),
            (.init(sameElement: false), .focusChanged),
            (.init(focusChanged: true), .focusChanged),
            (.init(secure: true), .secureField),
            (.init(secure: nil), .unknownSafety),
            (.init(canReplaceSelection: false), .unsupported)
        ]
        for (evidence, reason) in cases {
            var trial = InsertionTrial()
            trial.begin(text: "Keep these words")
            XCTAssertFalse(trial.authorize(evidence), "\(reason)")
            XCTAssertEqual(trial.phase, .recovery(reason))
            XCTAssertEqual(trial.pendingText, "Keep these words")
        }
    }

    func testSecondActivationCannotReplacePendingRecovery() {
        var trial = InsertionTrial()
        trial.begin(text: "First")
        XCTAssertFalse(trial.begin(text: "During preparation"))
        trial.authorize(.init(sameElement: false))
        XCTAssertFalse(trial.begin(text: "Second"))
        XCTAssertEqual(trial.pendingText, "First")
    }

    func testReturnRequiresUserActionAndFreshMatchingTarget() {
        var trial = InsertionTrial()
        trial.begin(text: "First")
        trial.authorize(.init(sameElement: false))
        XCTAssertFalse(trial.authorize(.init()))
        XCTAssertFalse(trial.authorize(.init(sameWindow: false), explicitReturn: true))
        XCTAssertTrue(trial.authorize(.init(), explicitReturn: true))
    }

    func testUncertainWriteCannotBeRetriedEvenExplicitly() {
        var trial = InsertionTrial()
        trial.begin(text: "Possibly inserted")
        trial.authorize(.init())
        trial.completeWrite(confirmed: false)
        XCTAssertEqual(trial.phase, .recovery(.uncertainWrite))
        XCTAssertFalse(trial.authorize(.init(), explicitReturn: true))
        XCTAssertEqual(trial.pendingText, "Possibly inserted")
    }

    func testSecureFieldCannotBeOverriddenByReturn() {
        var trial = InsertionTrial()
        trial.begin(text: "Private")
        trial.authorize(.init(secure: true))
        XCTAssertFalse(trial.authorize(.init(), explicitReturn: true))
    }

    func testDiscardAndEmptyInput() {
        var trial = InsertionTrial()
        XCTAssertFalse(trial.begin(text: " \n "))
        XCTAssertEqual(trial.phase, .ready)
        trial.begin(text: "Sample")
        trial.discard()
        XCTAssertNil(trial.pendingText)
        XCTAssertFalse(trial.authorize(.init()))
        XCTAssertTrue(trial.begin(text: "Next"))
    }

    func testDuplicateCompletionDoesNotResurrectText() {
        var trial = InsertionTrial()
        trial.begin(text: "Sample")
        trial.authorize(.init())
        trial.completeWrite(confirmed: true)
        trial.completeWrite(confirmed: false)
        XCTAssertEqual(trial.phase, .inserted)
        XCTAssertNil(trial.pendingText)
    }

    // MARK: Checked writes (Chromium-based apps)

    func testWriteThatLeftTheFieldUnchangedKeepsWordsAsNotAccepted() {
        var trial = InsertionTrial()
        trial.begin(text: "Dropped by the app")
        XCTAssertTrue(trial.authorize(.init()))
        trial.writeNotApplied()
        XCTAssertEqual(trial.phase, .recovery(.notAccepted))
        XCTAssertEqual(trial.pendingText, "Dropped by the app")
        XCTAssertFalse(trial.authorize(.init(), explicitReturn: true), "Return would repeat a write the app drops")
    }

    func testNotAppliedOnlyFollowsAnAuthorizedWrite() {
        var trial = InsertionTrial()
        trial.begin(text: "Sample")
        trial.writeNotApplied()
        XCTAssertEqual(trial.phase, .preparing)
        trial.authorize(.init())
        trial.completeWrite(confirmed: true)
        trial.writeNotApplied()
        XCTAssertEqual(trial.phase, .inserted)
    }

    func testNoTextFieldAtStartIsItsOwnReasonAndOffersNoReturn() {
        var trial = InsertionTrial()
        trial.begin(text: "Nowhere to go")
        trial.recover(.noTextField)
        XCTAssertEqual(trial.phase, .recovery(.noTextField))
        XCTAssertFalse(RecoveryReason.noTextField.permitsReturn)
        XCTAssertNotEqual(RecoveryReason.noTextField.explanation, RecoveryReason.targetUnavailable.explanation)
        XCTAssertFalse(RecoveryReason.noTextField.explanation.contains("no longer"))
    }

    func testWriteCheckConfirmsTheExpectedLengthOrCaret() {
        let words = "Hello there".utf16.count
        // Plain field: length grows by the words, caret lands after them.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 5, selectionLocation: 5, selectionLength: 0),
                                               after: .init(characters: 5 + words, selectionLocation: 5 + words, selectionLength: 0),
                                               insertedLength: words), .confirmed)
        // Replacing a 3-character selection.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 10, selectionLocation: 2, selectionLength: 3),
                                               after: .init(characters: 7 + words, selectionLocation: 2 + words, selectionLength: 0),
                                               insertedLength: words), .confirmed)
        // Claude's message box counts its empty paragraph as one character: allowed only for that field.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 1, selectionLocation: 0, selectionLength: 0),
                                               after: .init(characters: words, selectionLocation: words, selectionLength: 0),
                                               insertedLength: words, emptyParagraphCountsAsOne: true), .confirmed)
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 1, selectionLocation: 0, selectionLength: 0),
                                               after: .init(characters: words, selectionLocation: words, selectionLength: 0),
                                               insertedLength: words), .uncertain)
        // Only the length is reported.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 0), after: .init(characters: words), insertedLength: words), .confirmed)
        // Only the selection is reported.
        XCTAssertEqual(WriteVerification.check(before: .init(selectionLocation: 4, selectionLength: 0),
                                               after: .init(selectionLocation: 4 + words, selectionLength: 0), insertedLength: words), .confirmed)
    }

    func testWriteCheckSeparatesDroppedFromUncertain() {
        let before = FieldSnapshot(characters: 12, selectionLocation: 12, selectionLength: 0)
        // Accepted and dropped: nothing moved.
        XCTAssertEqual(WriteVerification.check(before: before, after: before, insertedLength: 6), .unchanged)
        // Something changed, but not as the words would: may be partly there.
        XCTAssertEqual(WriteVerification.check(before: before, after: .init(characters: 13, selectionLocation: 13, selectionLength: 0),
                                               insertedLength: 6), .uncertain)
        // The caret moved but the text shrank.
        XCTAssertEqual(WriteVerification.check(before: before, after: .init(characters: 3, selectionLocation: 18, selectionLength: 0),
                                               insertedLength: 6), .uncertain)
        // Nothing readable before or after.
        XCTAssertEqual(WriteVerification.check(before: .init(), after: before, insertedLength: 6), .uncertain)
        XCTAssertEqual(WriteVerification.check(before: before, after: .init(), insertedLength: 6), .uncertain)
        // A selection that stayed selected is not the caret after the words.
        XCTAssertEqual(WriteVerification.check(before: .init(selectionLocation: 0, selectionLength: 6),
                                               after: .init(selectionLocation: 6, selectionLength: 6), insertedLength: 6), .uncertain)
    }

    func testWriteCheckEdgeCasesFromReview() {
        // The length grew by the words but the caret stayed put: something else changed, so it isn't proof.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 10, selectionLocation: 10, selectionLength: 0),
                                               after: .init(characters: 15, selectionLocation: 10, selectionLength: 0), insertedLength: 5), .uncertain)
        // A one-letter dictation into Claude's empty box, which reports one character before and after.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 1, selectionLocation: 0, selectionLength: 0),
                                               after: .init(characters: 1, selectionLocation: 1, selectionLength: 0), insertedLength: 1,
                                               emptyParagraphCountsAsOne: true), .confirmed)
        // The same numbers in an ordinary one-character field could be a dropped write and a Right arrow press.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 1, selectionLocation: 0, selectionLength: 0),
                                               after: .init(characters: 1, selectionLocation: 1, selectionLength: 0), insertedLength: 1), .uncertain)
        // Only the length is known: replacing an unknown 5-character selection with 5 characters looks identical,
        // so it can't be called "unchanged" (a fallback would duplicate the words).
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 5), after: .init(characters: 5), insertedLength: 5), .uncertain)
        // Codex: a dropped write followed by the caret moving by the words' length, with the length unchanged.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 20, selectionLocation: 2, selectionLength: 0),
                                               after: .init(characters: 20, selectionLocation: 7, selectionLength: 0), insertedLength: 5), .uncertain)
        // Codex: a 5-character selection, a dropped 5-character write, and an unreadable selection afterwards.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 20, selectionLocation: 4, selectionLength: 5),
                                               after: .init(characters: 20), insertedLength: 5), .uncertain)
        // Codex round 2: a same-length replacement looks exactly like a dropped write plus a Right arrow press.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 20, selectionLocation: 4, selectionLength: 5),
                                               after: .init(characters: 20, selectionLocation: 9, selectionLength: 0), insertedLength: 5), .uncertain)
        // A replacement that changes the length, with the caret after the words, is proof.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 20, selectionLocation: 4, selectionLength: 5),
                                               after: .init(characters: 22, selectionLocation: 11, selectionLength: 0), insertedLength: 7), .confirmed)
        // Selection known on both sides and nothing moved: the write was dropped.
        XCTAssertEqual(WriteVerification.check(before: .init(characters: 1, selectionLocation: 0, selectionLength: 0),
                                               after: .init(characters: 1, selectionLocation: 0, selectionLength: 0), insertedLength: 13), .unchanged)
    }

    func testChromiumBundlesAreRecognizedByTheirRendererHelper() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chromium-bundles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func bundle(_ name: String, _ paths: [String]) throws -> URL {
            let url = root.appendingPathComponent(name)
            for path in paths { try FileManager.default.createDirectory(at: url.appendingPathComponent(path), withIntermediateDirectories: true) }
            return url
        }
        let electron = try bundle("Chat.app", ["Contents/Frameworks/Electron Framework.framework", "Contents/Frameworks/Chat Helper (Renderer).app"])
        let browser = try bundle("Browser.app", ["Contents/Frameworks/Browser Framework.framework/Versions/A/Helpers/Browser Helper (Renderer).app"])
        try FileManager.default.createSymbolicLink(atPath: browser.appendingPathComponent("Contents/Frameworks/Browser Framework.framework/Versions/Current").path,
                                                   withDestinationPath: "A")
        // The ChatGPT app names its renderer "Codex (Renderer).app", without "Helper", inside its framework's Helpers.
        let unhelpered = try bundle("ChatGPT.app", ["Contents/Frameworks/Codex Framework.framework/Helpers/Codex (Renderer).app",
                                                    "Contents/Frameworks/Codex Framework.framework/Helpers/Codex (GPU).app"])
        let gpuOnly = try bundle("GPU.app", ["Contents/Frameworks/Other Framework.framework/Helpers/Other (GPU).app"])
        let native = try bundle("Native.app", ["Contents/Frameworks/Sparkle.framework/Versions/B", "Contents/MacOS"])
        let bare = try bundle("Bare.app", ["Contents/MacOS"])
        XCTAssertTrue(ChromiumBundle.contains(electron))
        XCTAssertTrue(ChromiumBundle.contains(browser))
        XCTAssertTrue(ChromiumBundle.contains(unhelpered))
        XCTAssertFalse(ChromiumBundle.contains(gpuOnly))
        XCTAssertFalse(ChromiumBundle.contains(native))
        XCTAssertFalse(ChromiumBundle.contains(bare))
        // A Frameworks folder that can't be read counts as Chromium, so writes are checked rather than trusted.
        let locked = try bundle("Locked.app", ["Contents/Frameworks"])
        let frameworks = locked.appendingPathComponent("Contents/Frameworks").path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: frameworks)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: frameworks) }
        XCTAssertTrue(ChromiumBundle.contains(locked))
    }

    func testASecondDictationIntoAnUntouchedFieldGetsASpace() {
        // "Done." was inserted into an empty field: 5 characters, caret after them.
        let after = FieldSnapshot(characters: 5, selectionLocation: 5, selectionLength: 0)
        let memory = InsertionMemory(inserted: "Done.", after: after)
        XCTAssertNotNil(memory)
        XCTAssertEqual(InsertionSpacing.prefix(for: "Next", after: memory, now: after), " ")
        XCTAssertEqual(InsertionSpacing.prefix(for: "5 apples", after: memory, now: after), " ")
        XCTAssertEqual(InsertionSpacing.prefix(for: "$5 each", after: memory, now: after), " ")
        XCTAssertEqual(InsertionSpacing.prefix(for: "“Quoted”", after: memory, now: after), " ")
        // Words starting with attaching punctuation, or with a space, get none.
        for words in [", then", ". Next", "'s fine", "’s fine", "!", "%", ") and", " next"] {
            XCTAssertEqual(InsertionSpacing.prefix(for: words, after: memory, now: after), "", words)
        }
        XCTAssertEqual(InsertionSpacing.prefix(for: "", after: memory, now: after), "")
    }

    func testSpacingNeverGuessesAboutAFieldThatChanged() {
        let after = FieldSnapshot(characters: 5, selectionLocation: 5, selectionLength: 0)
        let memory = InsertionMemory(inserted: "Done.", after: after)
        // Typed or deleted since (length), caret moved, text selected, or a field that didn't answer.
        XCTAssertEqual(InsertionSpacing.prefix(for: "Next", after: memory, now: .init(characters: 6, selectionLocation: 6, selectionLength: 0)), "")
        XCTAssertEqual(InsertionSpacing.prefix(for: "Next", after: memory, now: .init(characters: 5, selectionLocation: 2, selectionLength: 0)), "")
        XCTAssertEqual(InsertionSpacing.prefix(for: "Next", after: memory, now: .init(characters: 5, selectionLocation: 0, selectionLength: 5)), "")
        XCTAssertEqual(InsertionSpacing.prefix(for: "Next", after: memory, now: .init()), "")
        XCTAssertEqual(InsertionSpacing.prefix(for: "Next", after: memory, now: nil), "")
        XCTAssertEqual(InsertionSpacing.prefix(for: "Next", after: nil, now: after), "")
        // Within's own last character was a space: nothing more to add.
        let spaced = FieldSnapshot(characters: 6, selectionLocation: 6, selectionLength: 0)
        let endsInSpace = InsertionMemory(inserted: "Done. ", after: spaced)
        XCTAssertNotNil(endsInSpace)
        XCTAssertEqual(InsertionSpacing.prefix(for: "Next", after: endsInSpace, now: spaced), "")
    }

    func testSpacingMemoryNeedsTheCaretRightAfterTheWords() {
        let before = FieldSnapshot(characters: 20, selectionLocation: 20, selectionLength: 0)
        XCTAssertNotNil(InsertionMemory.proven(inserted: "Done.", before: before, after: .init(characters: 25, selectionLocation: 25, selectionLength: 0)))
        // The count grew by the words, but the caret went elsewhere, or the starting selection wasn't known.
        XCTAssertNil(InsertionMemory.proven(inserted: "Done.", before: before, after: .init(characters: 25, selectionLocation: 6, selectionLength: 0)))
        XCTAssertNil(InsertionMemory.proven(inserted: "Done.", before: .init(characters: 20), after: .init(characters: 25, selectionLocation: 25, selectionLength: 0)))
        // A replaced selection: the caret lands after the words from the selection's start.
        XCTAssertNotNil(InsertionMemory.proven(inserted: "Done.", before: .init(characters: 20, selectionLocation: 2, selectionLength: 3),
                                               after: .init(characters: 22, selectionLocation: 7, selectionLength: 0)))
        // Claude's empty message box, one empty paragraph: (1, {0,0}) becomes (5, {5,0}).
        XCTAssertNotNil(InsertionMemory.proven(inserted: "Done.", before: .init(characters: 1, selectionLocation: 0, selectionLength: 0),
                                               after: .init(characters: 5, selectionLocation: 5, selectionLength: 0)))
    }

    func testInsertionMemoryNeedsALengthAndACollapsedCaret() {
        XCTAssertNil(InsertionMemory(inserted: "Done.", after: .init(characters: nil, selectionLocation: 5, selectionLength: 0)))
        XCTAssertNil(InsertionMemory(inserted: "Done.", after: .init(characters: 5, selectionLocation: nil, selectionLength: nil)))
        XCTAssertNil(InsertionMemory(inserted: "Done.", after: .init(characters: 5, selectionLocation: 0, selectionLength: 5)))
        XCTAssertNil(InsertionMemory(inserted: "", after: .init(characters: 5, selectionLocation: 5, selectionLength: 0)))
        // A snapshot that can't hold the words just written (stale, or a field reporting placeholder values) is refused.
        XCTAssertNil(InsertionMemory(inserted: "Done.", after: .init(characters: 0, selectionLocation: 0, selectionLength: 0)))
        XCTAssertNil(InsertionMemory(inserted: "Done.", after: .init(characters: 9, selectionLocation: 3, selectionLength: 0)))
        XCTAssertNil(InsertionMemory(inserted: "Done.", after: .init(characters: 5, selectionLocation: 7, selectionLength: 0)))
        XCTAssertNotNil(InsertionMemory(inserted: "Done.", after: .init(characters: 12, selectionLocation: 9, selectionLength: 0)))
    }

    func testPasteFallbackGoesOnlyWhereNoCheckedFieldOrDirectWriteCanBeTrusted() {
        // No field to check: nothing focused, a field that went away, or a focused element that isn't a text role.
        for reason in [RecoveryReason.noTextField, .targetUnavailable, .unknownSafety] {
            XCTAssertTrue(PasteFallback.allowsPasteWithoutField(after: reason), "\(reason)")
        }
        // Never into a protected field, without permission, after a focus change, or after a write was tried.
        for reason in [RecoveryReason.secureField, .permissionRequired, .focusChanged, .unsupported, .uncertainWrite, .notAccepted] {
            XCTAssertFalse(PasteFallback.allowsPasteWithoutField(after: reason), "\(reason)")
        }
        // A native field that takes a direct write keeps it; one that can't, or a Chromium field off the typing list, pastes.
        XCTAssertFalse(PasteFallback.pastesIntoField(canReplaceSelection: true, checksWrites: false, typesInstead: false))
        XCTAssertTrue(PasteFallback.pastesIntoField(canReplaceSelection: false, checksWrites: false, typesInstead: false))
        XCTAssertTrue(PasteFallback.pastesIntoField(canReplaceSelection: true, checksWrites: true, typesInstead: false))
        // Claude's verified message box is typed into, never pasted.
        XCTAssertFalse(PasteFallback.pastesIntoField(canReplaceSelection: true, checksWrites: true, typesInstead: true))
    }

    func testAPasteWithNoCheckedFieldNeverGoesIntoAProtectedOrUncheckedTextField() {
        // Nothing focused, or an element with no text, has nothing to protect.
        XCTAssertNil(PasteFallback.blockForFocus(role: nil, secure: nil))
        XCTAssertNil(PasteFallback.blockForFocus(role: "AXWebArea", secure: nil))
        XCTAssertNil(PasteFallback.blockForFocus(role: "AXGroup", secure: nil))
        // A text field must be known not to be protected.
        for role in ["AXTextField", "AXTextArea", "AXComboBox"] {
            XCTAssertNil(PasteFallback.blockForFocus(role: role, secure: false))
            XCTAssertEqual(PasteFallback.blockForFocus(role: role, secure: true), .secureField)
            XCTAssertEqual(PasteFallback.blockForFocus(role: role, secure: nil), .unknownSafety)
        }
        // Any element inside a protected field stops it, whatever its own role.
        XCTAssertEqual(PasteFallback.blockForFocus(role: "AXGroup", secure: true), .secureField)
        XCTAssertEqual(PasteFallback.blockForFocus(role: nil, secure: true), .secureField)
        XCTAssertNil(PasteFallback.blockForFocus(role: "AXWebArea", secure: false))
    }

    func testAPrivateClipboardIsRecognizedByItsMarkers() {
        XCTAssertTrue(PasteFallback.clipboardIsPrivate(types: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"]))
        XCTAssertTrue(PasteFallback.clipboardIsPrivate(types: ["org.nspasteboard.TransientType"]))
        XCTAssertTrue(PasteFallback.clipboardIsPrivate(types: ["com.agilebits.onepassword", "public.utf8-plain-text"]))
        XCTAssertFalse(PasteFallback.clipboardIsPrivate(types: ["public.utf8-plain-text", "public.html"]))
        XCTAssertFalse(PasteFallback.clipboardIsPrivate(types: []))
    }

    func testThePreviousClipboardGoesBackOnlyOnceTheAppCouldHaveReadTheWords() {
        let pressed = ContinuousClock.now
        // A slow app's read after the press: back just after it.
        let read = pressed.advanced(by: .milliseconds(900))
        XCTAssertEqual(PasteReadWait.restoreAt(pressed: pressed, readBeforePress: false, readAfterPress: read),
                       read.advanced(by: PasteReadWait.afterRead))
        // An early read may be a clipboard manager's, not the paste: never sooner than 700 ms.
        XCTAssertEqual(PasteReadWait.restoreAt(pressed: pressed, readBeforePress: false, readAfterPress: pressed.advanced(by: .milliseconds(10))),
                       pressed.advanced(by: .milliseconds(700)))
        // No read yet: a slow app gets up to two seconds, not 700 ms.
        XCTAssertEqual(PasteReadWait.restoreAt(pressed: pressed, readBeforePress: false, readAfterPress: nil),
                       pressed.advanced(by: .seconds(2)))
        // A read before the press hides the paste's own read: the fixed window applies.
        XCTAssertEqual(PasteReadWait.restoreAt(pressed: pressed, readBeforePress: true, readAfterPress: read),
                       pressed.advanced(by: .milliseconds(700)))
        // Never past the longest wait.
        XCTAssertEqual(PasteReadWait.restoreAt(pressed: pressed, readBeforePress: false, readAfterPress: pressed.advanced(by: .seconds(3))),
                       pressed.advanced(by: .seconds(2)))
    }

    func testOpeningDelimitersAndPrefixesDoNotAddLeadingSpace() {
        let afterParen = FieldSnapshot(characters: 1, selectionLocation: 1, selectionLength: 0)
        let parenMemory = InsertionMemory(inserted: "(", after: afterParen)
        XCTAssertEqual(InsertionSpacing.prefix(for: "hello", after: parenMemory, now: afterParen), "")
        let slashMemory = InsertionMemory(inserted: "/", after: afterParen)
        XCTAssertEqual(InsertionSpacing.prefix(for: "users", after: slashMemory, now: afterParen), "")
        let afterWord = FieldSnapshot(characters: 6, selectionLocation: 6, selectionLength: 0)
        let wordMemory = InsertionMemory(inserted: "Hello.", after: afterWord)
        XCTAssertEqual(InsertionSpacing.prefix(for: "World", after: wordMemory, now: afterWord), " ")
        // Straight closing ASCII quotes must NOT suppress spacing before the next dictation.
        let afterQuote = FieldSnapshot(characters: 13, selectionLocation: 13, selectionLength: 0)
        let quoteMemory = InsertionMemory(inserted: "He said \"yes\"", after: afterQuote)
        XCTAssertEqual(InsertionSpacing.prefix(for: "Next", after: quoteMemory, now: afterQuote), " ")
        // Unambiguous curly opening quote still attaches.
        let curlyMemory = InsertionMemory(inserted: "“", after: afterParen)
        XCTAssertEqual(InsertionSpacing.prefix(for: "hello", after: curlyMemory, now: afterParen), "")
    }
}
