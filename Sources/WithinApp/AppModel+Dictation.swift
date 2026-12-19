import AppKit
import AVFoundation
import Carbon
import Combine
import WithinAppKit
import WithinCore

@MainActor
extension AppModel {
    /// The dictation shortcut went down. Another capture refuses it with its own reason.
    func shortcutPressed(at eventUptime: TimeInterval? = nil, fromTap: Bool = false) {
        guard !isQuitting, !editingShortcut, !insertingLast else { return }
        guard !isRecordingNote else { refuseDictationDuringNote(); return }
        guard !meetings.isOpen else { refuseDictationDuringMeeting(); return }
        // A modifier tap in hybrid mode acts as toggle so a quick tap starts hands-free or stops an active session.
        let effectiveMode: ActivationMode = fromTap ? .toggle : mode
        switch gesture.down(mode: effectiveMode, isActive: isActive) {
        case .start:
            start(practice: startsInPractice, fromShortcut: true, fromTap: fromTap, eventUptime: eventUptime)
            if isActive {
                shortcutActivationID = session.id
            } else {
                // Start was refused (setup, busy, protected field, etc.): reset gesture so a dropped release can't latch it.
                gesture.reset(); shortcutActivationID = nil; shortcutDownAt = nil
            }
        case .stop:
            shortcutActivationID = nil; shortcutDownAt = nil
            stop(cause: .togglePress)
        case nil: break
        }
    }
    func startFromCurrentWindow() {
        start(practice: startsInPractice)
    }
    func start(practice: Bool, fromShortcut: Bool = false, fromTap: Bool = false, eventUptime: TimeInterval? = nil) {
        stopMicrophoneTest()
        guard !isQuitting, !editingShortcut, !insertingLast else { return }
        guard !isRecordingNote else { refuseDictationDuringNote(); return }
        guard !meetings.isOpen else { refuseDictationDuringMeeting(); return }
        let requestedAt = ContinuousClock.now
        // The destination is the app in front at the shortcut itself, before permission or device checks take time.
        let frontAtShortcut = NSWorkspace.shared.frontmostApplication
        let recognitionDelay = eventUptime.map { ProcessInfo.processInfo.systemUptime - $0 }
        if !previewMode {
            refreshCapturePermissions(mayRegisterShortcut: !fromShortcut)
            // A newly connected input may not have reached Settings yet. The capture
            // engine resolves and validates the actual route immediately before use.
            if !selectedInputAvailable { refreshInputList() }
        }
        // Words waiting for review don't block a dictation into another app or Practice: they move to Earlier words, in
        // memory only, once the new start is certain. With Within's own window in front there's no field to type into,
        // so the review page shows instead.
        let holding = canHoldPendingWords && (practice || frontAtShortcut?.processIdentifier != ProcessInfo.processInfo.processIdentifier)
        guard canStart || holding else {
            if phase == .recovery { showRecovery?() }
            else if phase != .ready { announce(message) }
            else if modelBusy || workerBusy { message = readinessWaitMessage; announce(message) }
            else if !modelInstalled || !microphoneAllowed { message = "Finish setup before you dictate."; showMain?() }
            else if !selectedInputAvailable { message = "Your selected microphone is unavailable. Reconnect it or choose another in Settings."; showMain?() }
            else if !modelVerified { message = "Check the local speech model in Settings."; showModelSettings?() }
            notify()
            return
        }
        // A new dictation replaces the last one's result on the pill.
        clearPillOutcome()
        memoryWarningUnloadTask?.cancel(); memoryWarningUnloadTask = nil
        trailingStopTask?.cancel(); trailingStopTask = nil
        let holdTrigger = fromShortcut && !fromTap && (mode == .hold || mode == .hybrid)
        startupDiagnostics.begin(trigger: fromShortcut ? (holdTrigger ? .holdShortcut : .tapShortcut) : .control,
            practice: practice, at: requestedAt, recognitionDelay: recognitionDelay)
        startupDiagnostics.mark(.permissionsReady)
        // Begin model readiness off-main immediately so it overlaps with AX inspection (zero audio capture APIs).
        let modelPrewarm = Task { [speech, store, manifest] in
            try await speech.prepare(directory: await store.directory, manifest: manifest)
        }
        // The pending words' field stays watched until they move, so a start that stops short still offers Return.
        let pendingTarget = holding ? target : nil
        if !holding { target?.stopObserving() }
        target = nil; initialBlock = nil; pendingCapture = nil; pasteWithoutField = nil; blockedAppName = nil; forcedRecovery = nil
        stoppedEarly = false
        pasteChosenForSession = false; pasteWithoutFieldLeft = false; pasteWouldHelp = false
        sessionPasteFallback = pasteFallbackAuthorized
        fromHoldShortcut = holdTrigger
        audioFlowing = false; inputVeryQuiet = false
        if !practice {
            let front = frontAtShortcut
            let chromium = front.map { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && ChromiumApps.contains($0) } ?? false
            // Watch for clicks and focus keys from before the first AX query, so a move during capture is seen too.
            let watching = chromium && startInputWatch()
            // With the paste setting on, the window in front is read before the field lookup, so a switch to another
            // window during it can't become the paste's destination.
            let windowAtShortcut = front.map { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier } == true
                ? front.flatMap(AccessibilityTarget.focusedWindow(of:)) : nil
            let result = AccessibilityTarget.capture(expected: front, expectedWindow: windowAtShortcut, allowUnsupported: sessionPasteFallback)
            // Only an Electron app Within has just woken, still building its tree, may answer slowly or with no focus.
            let waking = chromium && front.map { ChromiumApps.mayStillBeWaking($0, within: Self.chromiumCaptureWindow) } == true
            switch result {
            case .success(let destination):
                target = destination.target
                pasteChosenForSession = choosesPaste(destination); pasteWouldHelp = Self.pasteFits(destination)
            case .failure(.unresponsive) where !waking:
                modelPrewarm.cancel()
                target = pendingTarget; stopInputWatch()
                message = "The app took too long to check the text field. Try again or use Practice in Within."
                startupDiagnostics.finish()
                announce(message); notify(); showMain?(); return
            case .failure(.blocked(.secureField)):
                modelPrewarm.cancel()
                target = pendingTarget; stopInputWatch()
                startupDiagnostics.finish()
                message = "Dictation is unavailable in protected fields."; announce(message); return
            case .failure(let failure):
                if case .blocked(let reason) = failure { initialBlock = reason } else { initialBlock = .noTextField }
                let frontName = front?.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
                blockedAppName = front?.processIdentifier != ProcessInfo.processInfo.processIdentifier && frontName?.isEmpty == false ? frontName : nil
                // Wait for a field only while an Electron app that Within has just woken is still building its tree: it
                // answers "no value" for focus, explicitly, and its focused window is known. Otherwise never wait.
                // A timeout never starts it: only the capture's own "nothing focused" answer does.
                if case .noFocus = failure, waking, watching, !focusMayHaveMoved, let front,
                   AccessibilityTarget.focusError(of: front) == .noValue, let window = AccessibilityTarget.focusedWindow(of: front),
                   windowAtShortcut.map({ CFEqual($0, window) }) ?? true,
                   let deadline = ChromiumApps.wakeDeadline(front, window: Self.chromiumCaptureWindow), deadline > .now {
                    pendingCapture = PendingCapture(app: front, window: window, deadline: deadline)
                }
                // With the paste fallback on, the app in front can still get the words by paste, unless a field turns up:
                // never after a timeout, only with its focused window known, and not while a protected field is focused.
                if case .blocked(.unsupported) = failure { pasteWouldHelp = true }
                let timedOut: Bool = if case .unresponsive = failure { true } else { false }
                if !timedOut, let front, front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                   let reason = initialBlock, PasteFallback.allowsPasteWithoutField(after: reason) {
                    // Only with the setting on is what's focused checked; an unchecked text field isn't offered a paste.
                    if sessionPasteFallback {
                        if let window = windowAtShortcut, pendingCapture.map({ CFEqual($0.window, window) }) ?? true,
                           AccessibilityTarget.pasteBlockWithoutField(in: front) == nil {
                            pasteWithoutField = .init(app: front, window: window); pasteWouldHelp = true
                        }
                    } else if reason != .unknownSafety, (pendingCapture?.window ?? AccessibilityTarget.focusedWindow(of: front)) != nil {
                        pasteWouldHelp = true
                    }
                }
            }
            if pendingCapture == nil { stopInputWatch() }
        }
        startupDiagnostics.mark(.targetCaptured)
        if holding { holdPending(releasing: pendingTarget) }
        guard let id = session.begin() else {
            modelPrewarm.cancel()
            releaseTarget(); if phase == .recovery { target = pendingTarget }
            startupDiagnostics.finish(); return
        }
        meetingWatcher.captureStarted()
        isPracticeSession = practice
        stopDiagnostics.begin()
        deliveryDiagnostics.reset()
        capture.resetDiagnostics()
        trial.discard(); workerBusy = true; message = "Preparing local speech…"; elapsed = 0; level = 0
        notify()
        resumeEscapeShortcut()
        startupDiagnostics.mark(.feedbackPresented)
        // Dictionary edits during this recording apply to the next one.
        let matcher = dictionaryMatcher, vocabularyTerms = activeVocabularyBiasTerms, cleanupOn = cleanupEnabled
        worker = Task { [weak self] in
            guard let self else { return }
            var outcome = RecordingDeliveryOutcome.failed
            var capturedSeconds: Double?
            var activeRing: AudioRing?, activeRate = 0.0
            do {
                try await modelPrewarm.value
                lastModelCheck = "passed"
                try Task.checkCancellation()
                guard session.isCurrent(id) else { throw CancellationError() }
                startupDiagnostics.mark(.modelReady)
                guard !IsSecureEventInputEnabled() else { throw CaptureFailure.protectedInput }
                if let target, target.evidence(forCompatibilityPaste: pasteChosenForSession).blockReason != nil { throw CaptureFailure.targetChanged }
                if let plan = pasteWithoutField, pasteWithoutFieldLeft || plan.quickBlockReason() != nil { throw CaptureFailure.targetChanged }
                startupDiagnostics.mark(.targetRechecked)
                // Final check before opening the microphone: if a Hold shortcut was already released during model prep, don't start capture.
                if fromHoldShortcut && mode == .hold && !previewMode && !shortcut.isHeld(dictationShortcut) {
                    gesture.reset(); shortcutActivationID = nil; shortcutDownAt = nil
                    throw CancellationError()
                }
                // Mute before capture starts so initial buffers don't pick up playing media.
                if !practice { muteOutputIfNeeded() }
                let ring = try capture.start(deviceUID: microphoneUID, channelIndex: microphoneChannel) { self.startupDiagnostics.mark($0) }
                let rate = capture.sampleRate
                activeRing = ring; activeRate = rate
                guard session.recording(id) else { capture.stop(); restoreOutputIfNeeded(); throw CancellationError() }
                message = "Starting microphone…"; notify()
                startupDiagnostics.mark(.recordingPublished)
                startPulse(ring: ring, sampleRate: rate, id: id)
                // The verified model is ready. Keep the first words in the bounded ring
                // while the recognizer creates this utterance's decoder state.
                try await speech.begin(vocabularyTerms: vocabularyTerms)
                try Task.checkCancellation()
                guard session.isCurrent(id) else { throw CancellationError() }
                startupDiagnostics.mark(.speechReady)
                let text = try await speech.consume(ring, sampleRate: rate)
                capturedSeconds = Double(ring.samplesCaptured) / rate
                try Task.checkCancellation()
                guard session.isCurrent(id) else { throw CancellationError() }
                // A stop the stream itself caused (limit, overflow, end) that the pulse didn't see first starts the
                // record only now: it has no speechFinished, and its delivered time excludes draining and transcription.
                if deliveryDiagnostics.isRunning { deliveryDiagnostics.mark(.speechFinished) }
                else { deliveryDiagnostics.begin(cause: ring.status == 2 ? .bufferOverflow : ring.status == 3 ? .durationLimit : .streamEnded) }
                capture.stop(); pulse?.cancel(); pulse = nil
                restoreOutputIfNeeded()
                deliveryDiagnostics.mark(.captureStopped)
                if phase == .recording {
                    recordStop(ring.status == 2 ? .bufferOverflow : ring.status == 3 ? .durationLimit : .streamEnded)
                }
                if ring.status == 2 { forcedRecovery = "Recording stopped because speech processing fell behind. These are the words captured before the stop." }
                if phase == .recording { _ = session.stopped(id) }
                // A recording cut short (a stall, an input change, the limit, an overflow) may end mid-sentence: cleanup
                // never corrects its unfinished last sentence.
                let cutShort = stoppedEarly || forcedRecovery != nil || ring.status == 2 || ring.status == 3
                let result = DictionaryResult.finished(text, cleanup: cleanupOn, matcher: matcher, complete: !cutShort)
                // Only fillers ("Um.") leaves nothing to insert, the same as silence.
                if result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    outcome = .noSpeech
                    session.finish(id)
                    message = forcedRecovery == nil ? "No speech detected. Try again when you’re ready." : "Recording stopped before any words were captured. Check the microphone and try again."
                    releaseTarget(); announce(message)
                    if !practice { flashOutcome(forcedRecovery == nil ? .noSpeech : .failed) }
                }
                else if practice {
                    outcome = .practice
                    completeSetup()
                    appendPractice(result)
                    deliveryDiagnostics.mark(.delivered)
                    session.finish(id); message = "Your words arrived. Try the shortcut in another app."; releaseTarget()
                    announce(result.changed ? "Practice dictation finished. \(Self.changeSummary(result.changes))." : "Practice dictation finished")
                } else { outcome = await deliver(result, id: id) }
            } catch {
                if session.isCurrent(id) { deliveryDiagnostics.begin(cause: .pipelineError) }
                if case SpeechFailure.partial = error { deliveryDiagnostics.mark(.speechFinished) }
                if let activeRing, activeRate > 0 { capturedSeconds = Double(activeRing.samplesCaptured) / activeRate }
                capture.stop(reusingStoppedEngine: false); pulse?.cancel(); pulse = nil; shortcut.stopEscapeMonitor()
                // Only a capture that started can report stopping.
                if activeRing != nil { deliveryDiagnostics.mark(.captureStopped) }
                restoreOutputIfNeeded()
                if session.isCurrent(id) { recordStop(.pipelineError) }
                await speech.cancel()
                // Resolved after the awaited cleanup, so a cancel that arrived meanwhile is counted as one.
                outcome = error is CancellationError || Task.isCancelled || !session.isCurrent(id) ? .canceled : .failed
                // Model integrity is independent of whether the user canceled this session.
                if error is IntegrityError { invalidateModelVerification() }
                if session.isCurrent(id), case SpeechFailure.partial(let text) = error {
                    // The recording stopped early, so cleanup can't treat its last words as a finished sentence.
                    let recovered = DictionaryResult.finished(text, cleanup: cleanupOn, matcher: matcher, complete: false)
                    if recovered.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        // Only fillers survived the error: nothing to review, and the session still ends.
                        session.finish(id); releaseTarget(); outcome = .noSpeech
                        message = "Recording stopped before any words were captured. Check the microphone and try again."
                        announce(message); if !practice { flashOutcome(.failed) }
                    } else {
                        forcedRecovery = "Transcription stopped early. These are the words recovered before the error; part of your dictation may be missing."
                        outcome = await deliver(recovered, id: id)
                    }
                } else if session.isCurrent(id) {
                    session.finish(id); releaseTarget()
                    lastErrorCode = error is IntegrityError ? "model_integrity" : "capture_or_inference"
                    message = error is CancellationError ? "Canceled. Microphone off." : "Dictation stopped. Audio was discarded. Check the microphone and local model, then try again."
                    if case CaptureFailure.protectedInput = error { message = "Protected input is active. Microphone off." }
                    if case CaptureFailure.targetChanged = error { message = "The destination changed before recording. Choose your text field and try again." }
                    if case CaptureFailure.device = error {
                        refreshInputList()
                        message = "Your selected microphone is unavailable. Reconnect it or choose another in Settings."
                    }
                    announce(message)
                    if !(error is CancellationError), !practice { flashOutcome(.failed) }
                }
            }
            recordTiming(outcome, audioSeconds: capturedSeconds)
            if unloadAfterSession { await speech.unload(); capture.preventReuse(); unloadAfterSession = false }
            shortcut.stopEscapeMonitor()
            if !previewMode && !shortcut.isHeld(dictationShortcut) { gesture.reset(); shortcutActivationID = nil; shortcutDownAt = nil }
            workerBusy = false; worker = nil; notify()
        }
    }
    /// Closes this dictation's timing record; content-free and memory-only.
    func recordTiming(_ outcome: RecordingDeliveryOutcome, audioSeconds: Double?) {
        let delivery = deliveryDiagnostics.finish(outcome: outcome, audioSeconds: audioSeconds ?? elapsed)
        recordingTimings.append(RecordingTimingRecord(startup: startupDiagnostics.latest, delivery: delivery))
    }

    func suspendEscapeShortcut() { if !previewMode { shortcut.stopEscapeMonitor() } }
    /// Command-V has gone: from here Escape belongs to the app again, and Cancel is off until the dictation finishes.
    func pasteWentOut() {
        pasteSending = true; suspendEscapeShortcut(); notify()
    }
    /// Direct write or chunked typing has begun: Escape and Cancel can no longer undo or claim nothing was typed.
    func typingWentOut() {
        typingSending = true; suspendEscapeShortcut(); notify()
    }
    func resumeEscapeShortcut() {
        guard !deliveryIrreversible else { return }
        // A long note recording or a meeting is never canceled by a global Escape.
        guard !previewMode, activeCapture == .dictation else { return }
        shortcut.monitorEscape { [weak self] in self?.cancel(cause: .escape) }
    }

    func startPulse(ring: AudioRing, sampleRate: Double, id: UUID) {
        pulse?.cancel()
        let started = ContinuousClock.now
        let deadline = started.advanced(by: .seconds(CaptureLimits.dictation.totalSeconds))
        pulse = Task { [weak self] in
            var lastSampleCount: UInt64 = 0
            var lastAudioProgress = started
            var lastAudible = started
            var nextSafetyCheck = started.advanced(by: .milliseconds(50))
            while !Task.isCancelled {
                guard let self, session.isCurrent(id), phase == .recording else { return }
                let sampleCount = ring.samplesCaptured
                if sampleCount != lastSampleCount {
                    lastSampleCount = sampleCount; lastAudioProgress = .now
                    level = min(1, ring.level * 7); elapsed = Double(sampleCount) / sampleRate
                    if ring.level >= 0.004 {
                        lastAudible = .now
                        if inputVeryQuiet { inputVeryQuiet = false }
                    } else if audioFlowing, ContinuousClock.now >= lastAudible.advanced(by: .seconds(3)), !inputVeryQuiet {
                        inputVeryQuiet = true
                    }
                }
                if audioFlowing, ContinuousClock.now >= lastAudioProgress.advanced(by: .seconds(5)) {
                    forcedRecovery = "The microphone stopped sending audio. Review the words captured before it stopped."; stop(cause: .audioStalled); return
                }
                if !audioFlowing, sampleCount > 0 {
                    startupDiagnostics.mark(.firstAudioObserved)
                    lastAudible = .now
                    audioFlowing = true; message = "Listening"; playCue(start: true)
                    announce(typingHint == nil ? "Recording started" : "Recording started. \(Self.typingHintSpoken)")
                }
                if !audioFlowing, ContinuousClock.now >= started.advanced(by: .seconds(5)) { cancel(reason: "No audio arrived from the microphone. Check the selected input and try again.", cause: .noAudio); return }
                if ContinuousClock.now >= nextSafetyCheck {
                    nextSafetyCheck = .now.advanced(by: .milliseconds(50))
                    if retryPendingCapture(duringRecording: true) { return }
                    if fromHoldShortcut && trailingStopTask == nil {
                        // In hybrid chord mode, wait past the 250 ms tap threshold before polling as a missed hold release.
                        let readyForHoldWatchdog = mode == .hold || dictationShortcut.isModifierOnly
                            || (shortcutDownAt.map { ProcessInfo.processInfo.systemUptime - $0 >= 0.25 } ?? true)
                        if readyForHoldWatchdog {
                            let chord = shortcut.chordState(dictationShortcut)
                            if gesture.poll(chordHeld: shortcut.isHeld(dictationShortcut)) == .stop {
                                // Keep the pulse loop running through the 150 ms tail so secure-input and permission checks stay live.
                                stop(cause: .holdWatchdog, hardwareChord: chord)
                            }
                        }
                    } else if !fromHoldShortcut {
                        // A toggle press whose release never arrived would swallow the press meant to stop.
                        gesture.clearMissedToggleRelease(chordHeld: shortcut.isHeld(dictationShortcut))
                    }
                    if IsSecureEventInputEnabled() { cancel(reason: "Protected input became active. Recording canceled.", cause: .secureInput); return }
                    if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized { cancel(reason: "Microphone access changed. Recording canceled.", cause: .microphonePermission); return }
                }
                if ring.status != 0 || ContinuousClock.now >= deadline {
                    if ring.status == 2 { forcedRecovery = "Recording stopped because speech processing fell behind. Review the captured words before using them." }
                    else { message = "Five-minute limit reached. Finishing your words…"; announce("Five-minute limit reached. Recording stopped") }
                    stop(cause: ring.status == 2 ? .bufferOverflow : .durationLimit); return
                }
                let pollInterval = Duration.milliseconds(audioFlowing ? 50 : 10)
                let untilSafetyCheck = ContinuousClock.now.duration(to: nextSafetyCheck)
                try? await Task.sleep(for: min(pollInterval, max(.zero, untilSafetyCheck)))
            }
        }
    }
    func stop() { stop(cause: .stopButton) }
    func stop(cause: RecordingStopCause, hardwareChord: ShortcutChordState? = nil) {
        // A meeting holds the session as well; only its own controls end it.
        guard activeCapture != .meeting, let id = session.id else { return }
        if phase == .preparing {
            // Nothing has been heard yet; call the private path directly so a note's cancel→stop routing cannot loop.
            cancel(reason: isRecordingNote ? "Note recording canceled before it started." : "Canceled. Microphone off.", cause: cause); return
        }
        guard phase == .recording else { return }
        // On normal user-initiated dictation stops, keep capture, safety pulse, and the live Recording indication
        // active for 150 ms so final syllables in the hardware buffer land cleanly BEFORE announcing stopped or
        // playing the stop cue. Any safety stop or cancel interrupts the tail immediately.
        let useTail = !previewMode && !isRecordingNote && audioFlowing
            && [.hotKeyRelease, .togglePress, .stopButton, .holdWatchdog].contains(cause)
        if useTail {
            guard trailingStopTask == nil else { return }
            trailingStopTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled else { return }
                self.trailingStopTask = nil
                guard self.phase == .recording, self.session.isCurrent(id) else { return }
                self.completeStop(id: id, cause: cause, hardwareChord: hardwareChord)
            }
            return
        }
        trailingStopTask?.cancel(); trailingStopTask = nil
        completeStop(id: id, cause: cause, hardwareChord: hardwareChord)
    }
    func completeStop(id: UUID, cause: RecordingStopCause, hardwareChord: ShortcutChordState?) {
        stoppedEarly = [.audioStalled, .bufferOverflow, .durationLimit, .inputChanged].contains(cause)
        if !isRecordingNote { deliveryDiagnostics.begin(cause: cause) }
        pulse?.cancel(); pulse = nil; inputVeryQuiet = false
        let mutedForThisSession = outputMutedForSession
        if !isRecordingNote { recordStop(cause, hardwareChord: hardwareChord) }
        // Stop the hardware BEFORE transitioning state, playing the stop cue, or announcing stopped so zero audio
        // is ever captured after Within says recording ended.
        capture.stop()
        if !isRecordingNote { deliveryDiagnostics.mark(.captureStopped) }
        restoreOutputIfNeeded()
        _ = session.stopped(id)
        if !mutedForThisSession { playCue(start: false) }
        level = 0; message = "Finishing on this Mac…"; notify(); announce("Recording stopped. Transcribing")
    }
    func cancel() { cancel(cause: .cancelButton) }
    func cancel(cause: RecordingStopCause) {
        guard activeCapture != .meeting || cause == .shutdown else { return }
        // Once Command-V or typing/direct write has started, Escape or Cancel can't take the words back.
        if deliveryIrreversible, cause == .escape || cause == .cancelButton { return }
        // Canceling a note recording keeps what was heard: it stops and saves instead.
        if isRecordingNote, cause != .shutdown { stop(cause: cause); return }
        cancel(reason: "Canceled. Microphone off.", cause: cause)
    }
    func cancel(reason: String, cause: RecordingStopCause) {
        let hadCapture = phase == .recording && !isRecordingNote
        if !isRecordingNote { deliveryDiagnostics.begin(cause: cause) }
        trailingStopTask?.cancel(); trailingStopTask = nil; inputVeryQuiet = false
        capture.stop(reusingStoppedEngine: false); pulse?.cancel(); pulse = nil; shortcut.stopEscapeMonitor()
        if hadCapture { deliveryDiagnostics.mark(.captureStopped) }
        restoreOutputIfNeeded()
        if !isRecordingNote { recordStop(cause) }
        worker?.cancel(); session.cancel(); trial.discard(); releaseTarget()
        gesture.reset(); shortcutActivationID = nil; shortcutDownAt = nil
        recoveryReason = nil; recoveryDetail = ""; recoveryAppName = nil; level = 0; message = reason
        dismissRecovery?(); notify(); announce(message)
        // A fault, not a choice: the pill says so, as it does for other failures.
        if !isRecordingNote, !isPracticeSession, [.noAudio, .microphonePermission, .secureInput].contains(cause) { flashOutcome(.failed) }
    }
    func recordStop(_ cause: RecordingStopCause, hardwareChord: ShortcutChordState? = nil) {
        guard isActive || phase == .transcribing, stopDiagnostics.lastStop == nil else { return }
        startupDiagnostics.recordingStopped()
        stopDiagnostics.record(RecordingStopDiagnostic(cause: cause, phase: phase,
            hardwareChord: hardwareChord ?? shortcut.chordState(dictationShortcut),
            sessionChord: shortcut.chordState(dictationShortcut, source: .combinedSessionState),
            eventListeningAllowed: CGPreflightListenEventAccess(),
            audioConfiguration: capture.lastConfigurationChange))
    }
    @discardableResult func deliver(_ result: DictionaryResult, id: UUID) async -> RecordingDeliveryOutcome {
        let text = result.text
        guard session.isCurrent(id), trial.begin(text: text) else { return .canceled }
        deliveryInFlight = true
        defer { finishDelivery() }
        // A short first dictation can end before a Chromium app's field appears: keep looking until the window closes.
        while forcedRecovery == nil, target == nil, let pending = pendingCapture, ContinuousClock.now < pending.deadline {
            if retryPendingCapture(duringRecording: false) {
                // As during recording: words meant for a protected field are discarded, never shown.
                trial.discard(); session.finish(id); releaseTarget()
                message = "Dictation is unavailable in protected fields. Your words were discarded."; announce(message)
                if !isPracticeSession { flashOutcome(.failed) }
                return .canceled
            }
            if target != nil || pendingCapture == nil { break }
            try? await Task.sleep(for: .milliseconds(50))
            guard session.isCurrent(id), !Task.isCancelled else { return .canceled }
        }
        pendingCapture = nil
        var proven: InsertionMemory?
        var pasted: (unconfirmed: Bool, memory: InsertionMemory?, restoration: CompatibilityPaste.RestorationState)?
        // A lock or sleep during a slow write or the paste's wait: the words aren't kept in memory afterwards.
        let boundaryAtDelivery = boundaryCount
        let onRestoreFailed: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            message = Self.clipboardNotRestored; notify(); announce(message)
        }
        // Each branch is chosen first and authorized inside it, so a refusal keeps its own reason.
        // Delivery mode is chosen at capture and never silently switched to clipboard paste after transcription.
        if forcedRecovery != nil { trial.recover(.targetUnavailable) }
        else if target == nil, let destination = pasteWithoutField, let reason = initialBlock, PasteFallback.allowsPasteWithoutField(after: reason) {
            if trial.authorize(rechecked(evidence(for: destination))) {
                let outcome = await CompatibilityPaste.perform(text: text, into: destination,
                    stillCurrent: { self.session.isCurrent(id) && !self.pasteWithoutFieldLeft },
                    sent: pasteWentOut, onRestoreFailed: onRestoreFailed)
                pasteSending = false; notify()
                guard session.isCurrent(id), !Task.isCancelled else { return .canceled }
                pasted = apply(outcome)
            }
        }
        else if let initialBlock { trial.recover(initialBlock) }
        else if pasteChosenForSession, let target {
            if trial.authorize(rechecked(target.evidence(forCompatibilityPaste: true))) {
                let outcome = await CompatibilityPaste.perform(text: text, into: .init(target: target), continuing: continuation(for: target),
                    stillCurrent: { self.session.isCurrent(id) }, sent: pasteWentOut, onRestoreFailed: onRestoreFailed)
                pasteSending = false; notify()
                guard session.isCurrent(id), !Task.isCancelled else { return .canceled }
                pasted = apply(outcome); proven = pasted?.memory
            }
        }
        else if let target {
            if trial.authorize(rechecked(target.evidence())) {
                let continuing = continuation(for: target)
                let delivery: Delivery
                if !target.checksWrites {
                    delivery = await target.writeDirect(text, continuing: continuing,
                        stillCurrent: { self.session.isCurrent(id) && self.boundaryCount == boundaryAtDelivery },
                        started: typingWentOut)
                    typingSending = false; notify()
                    guard session.isCurrent(id), !Task.isCancelled else { return .canceled }
                } else {
                    delivery = await target.insertChecked(text, continuing: continuing,
                        stillCurrent: { self.session.isCurrent(id) && self.boundaryCount == boundaryAtDelivery },
                        started: typingWentOut)
                    typingSending = false; notify()
                    guard session.isCurrent(id), !Task.isCancelled else { return .canceled }
                }
                proven = delivery.memory
                apply(delivery.outcome)
            }
        } else { trial.recover(.targetUnavailable) }
        // Stamped before history or recovery presentation, so it measures the write or the decision not to write.
        deliveryDiagnostics.mark(.delivered)
        if trial.phase == .inserted {
            // With no field, the app in front when the paste went is the one named.
            let app = target?.capturedAppName ?? blockedAppName
            let unconfirmed = pasted?.unconfirmed == true
            // A lock or sleep during the write or the paste's wait: the words went and History, if on, says so, but
            // nothing is kept in memory, shown or announced afterwards.
            let boundaryPassed = boundaryCount != boundaryAtDelivery
            remember(boundaryPassed ? nil : proven, in: target)
            session.finish(id); releaseTarget()
            let note = pasted?.restoration == .failed ? Self.clipboardNotRestored : nil
            message = unconfirmed ? Self.pastedMessage(app: app, changes: result.changes, note: note) : Self.insertedMessage(changes: result.changes, note: note)
            let verb = unconfirmed ? "pasted" : "inserted"
            if !boundaryPassed {
                announce((result.changed ? "Dictation \(verb). \(Self.changeSummary(result.changes))." : "Dictation \(verb).") + (note.map { " \($0)" } ?? ""))
            }
            let place: HistoryOutcome = unconfirmed ? .pasted : .inserted
            recordHistory(text, practice: isPracticeSession, app: app, outcome: place, dictation: id)
            if result.changed, !boundaryPassed { keepLastDictationChange(original: result.original, changes: result.changes, sessionID: id) }
            if !isPracticeSession, !boundaryPassed {
                setRecentDictation(text, sessionID: id, app: app, outcome: place)
                flashOutcome(unconfirmed ? .pasted : .inserted)
            }
            return unconfirmed ? .pasted : .inserted
        } else {
            lastInsertion = nil
            // The newest dictation is now the one waiting; Insert Last Dictation uses it until it's resolved.
            if !isPracticeSession { clearRecentDictation() }
            suspendEscapeShortcut()
            _ = session.recover(result, id: id)
            keepPendingForReview(text, id: id)
            if case .recovery(let reason) = trial.phase { recoveryReason = reason }
            else { recoveryReason = .uncertainWrite }
            lastErrorCode = recoveryReason?.rawValue ?? "insertion_unconfirmed"
            recoveryDetail = forcedRecovery ?? recoveryReason.map(recoveryExplanation) ?? "Your words are ready for review."
            recoverySuggestsPaste = pasteWouldHelp && !isPracticeSession && forcedRecovery == nil
                && [.noTextField, .unsupported, .notAccepted, .unknownSafety, .uncertainWrite].contains(recoveryReason)
            // Return writes directly, so a dictation planned as a paste doesn't offer it: Copy and Insert Last Dictation remain.
            if pasteChosenForSession { target?.stopObserving(); target = nil }
            message = "Your words are here."; notify()
            // Like other dictation apps, a dictation into another app never pulls Within's window forward:
            // the pill says the words weren't inserted, and a click on it (or Review in the menu bar) opens them.
            // A write that may have landed says so instead, so the words aren't inserted twice.
            if boundaryCount != boundaryAtDelivery {
                dismissRecovery?()
            } else if isPracticeSession { showRecovery?(); announce("Your dictation is ready for review") }
            else if recoveryReason == .uncertainWrite {
                flashOutcome(.uncertain); announce("Within couldn’t confirm your words arrived. Check the field before inserting them again.")
            } else { flashOutcome(.review); announce("Not inserted. Your words are waiting in Within.") }
            return .recovery
        }
    }
    /// Stamps the destination recheck when its result arrives, whether or not it allows the write.
    func rechecked<Evidence>(_ evidence: Evidence) -> Evidence {
        deliveryDiagnostics.mark(.targetRechecked); return evidence
    }
    func returnToOriginal() {
        guard canReturn, !workerBusy, !insertingLast, let target, let id = session.id else { return }
        // The earlier "Not inserted" would outlive this attempt's own result.
        if pillOpensReview { clearPillOutcome() }
        returning = true
        recoveryActionEpoch += 1
        let epoch = recoveryActionEpoch
        let historyEpoch = historyRemovalEpoch
        Task { [weak self] in
            guard let self else { return }
            defer { returning = false }
            let restored = target.restoreOriginalTarget()
            try? await Task.sleep(for: .milliseconds(180))
            guard session.isCurrent(id), phase == .recovery, recoveryActionEpoch == epoch else { return }
            var proven: InsertionMemory?
            if restored, trial.authorize(target.evidence(ignoreFocusHistory: true), explicitReturn: true) {
                let delivery: Delivery
                if !target.checksWrites {
                    delivery = await target.writeDirect(pendingText, stillCurrent: { self.session.isCurrent(id) && self.recoveryActionEpoch == epoch })
                } else if !target.resumeObserving() {
                    delivery = Delivery(outcome: .notApplied(.targetUnavailable), written: pendingText)
                } else {
                    delivery = await target.insertChecked(pendingText, stillCurrent: { self.session.isCurrent(id) && self.recoveryActionEpoch == epoch })
                }
                let outcome = delivery.outcome; proven = delivery.memory
                guard session.isCurrent(id) else { return }
                // A lock or sleep meanwhile stopped it: nothing sent offers Return again; anything sent is uncertain.
                if recoveryActionEpoch != epoch, case .notApplied = outcome { apply(.notApplied(.focusChanged)) } else { apply(outcome) }
                if recoveryActionEpoch != epoch {
                    if case .recovery(let reason) = trial.phase { recoveryReason = reason; recoveryDetail = recoveryExplanation(reason) }
                    if trial.phase == .inserted {
                        let words = pendingText
                        // Lock or sleep cleared what Within remembers; a late confirmation doesn't bring it back.
                        clearResolved()
                        if historyRemovalEpoch == historyEpoch {
                            resolveHistory(id, to: .inserted, text: words, app: target.capturedAppName, practice: isPracticeSession)
                        }
                    }
                    return
                }
            } else { trial.recover(.targetUnavailable) }
            if trial.phase == .inserted {
                let words = pendingText, original = session.originalTranscription, changes = session.dictionaryChanges
                // The next dictation into this field, untouched since, gets a space.
                remember(proven, in: target)
                clearResolved(); message = "Inserted into the original field."; announce(message)
                if historyRemovalEpoch == historyEpoch {
                    resolveHistory(id, to: .inserted, text: words, app: target.capturedAppName, practice: isPracticeSession)
                    if let original { keepLastDictationChange(original: original, changes: changes, sessionID: id) }
                    if !isPracticeSession { setRecentDictation(words, sessionID: id, app: target.capturedAppName, outcome: .inserted) }
                }
                flashOutcome(.inserted)
            }
            else {
                if case .recovery(let reason) = trial.phase { recoveryReason = reason; recoveryDetail = recoveryExplanation(reason) }
                showRecovery?()
            }
        }
    }
    func copyPending(pasteboard: NSPasteboard = .general) {
        guard phase == .recovery, !workerBusy, !returning, !insertingLast, !pendingText.isEmpty, let id = session.id else { return }
        pasteboard.clearContents()
        let words = pendingText, original = session.originalTranscription, changes = session.dictionaryChanges, app = recoveryAppName
        if pasteboard.setString(words, forType: .string) {
            clearResolved(); message = "Copied. Your clipboard may sync through macOS."; announce("Copied to clipboard")
            resolveHistory(id, to: .copied, text: words, app: app, practice: isPracticeSession)
            if !isPracticeSession {
                if let original { keepLastDictationChange(original: original, changes: changes, sessionID: id) }
                setRecentDictation(words, sessionID: id, app: app, outcome: .copied)
            }
        }
        else { recoveryDetail = "Copy failed. Your words are still here." }
    }
    /// Shows the other version of the pending words; Return and Copy use whichever is showing.
    func switchPendingWords() {
        guard phase == .recovery, !workerBusy, !returning, !insertingLast, session.switchPendingWords() else { return }
        announce(session.showingOriginal ? "Showing original transcription" : "Showing \(Self.editedName(session.dictionaryChanges))")
    }
    func discard() {
        guard !workerBusy else { return }
        clearResolved()
    }
    /// Ends pending words once they're copied, inserted or discarded. A model unloading meanwhile doesn't touch the
    /// session, so a confirmed Copy or Return always finishes, and the words can't be used twice.
    func clearResolved() {
        session.cancel(); trial.discard(); releaseTarget(); recoveryReason = nil; recoveryDetail = ""; recoveryAppName = nil; recoverySuggestsPaste = false
        pendingCaution = nil
        // "Words waiting for review" would no longer be true.
        if pillOutcome == .review || pillOutcome == .uncertain { clearPillOutcome() }
        // Earlier words keep the review page open.
        if heldWords.isEmpty { dismissRecovery?() }
        message = "Ready when you are."; notify()
    }
    /// With History on, words waiting for review are kept there at once, marked with the app they were meant for, so a
    /// quit can't lose them.
    func keepPendingForReview(_ text: String, id: UUID) {
        pendingCaution = nil
        recoveryAppName = target?.capturedAppName ?? blockedAppName
        recordHistory(text, practice: isPracticeSession, app: recoveryAppName, outcome: .review, dictation: id)
    }
    /// Discard on the review page: the words go, and so does the entry History kept while they waited.
    func discardPendingWords() {
        // A model unloading meanwhile doesn't touch these words, so a confirmed Discard still goes through.
        guard phase == .recovery, !returning, !insertingLast, !workerBusy || unloading else { return }
        // The History entry goes first: if it can't be removed, the words stay here rather than coming back later.
        if let id = session.id, !forgetReview(of: id) {
            recoveryDetail = "Within couldn’t remove these words from History, so they’re still here. Try again."
            announce(recoveryDetail); return
        }
        clearResolved()
    }
    /// Moves the words waiting for review to Earlier words, so a new dictation can start. Return isn't offered for them:
    /// the original field is released. Copy and Discard work as for pending words.
    func holdPendingWords() {
        holdPending(releasing: target); releaseTarget()
    }
    /// Keeps both versions of words the dictionary changed, and the warning when they may already be in the field.
    func holdPending(releasing pendingTarget: AccessibilityTarget?) {
        guard canHoldPendingWords, !pendingText.isEmpty else { return }
        // The caution comes from why the words are pending, not from text on the page that a failed Copy may have replaced.
        heldWords.append(HeldWords(text: pendingText, alternate: session.alternateTranscript, showingOriginal: session.showingOriginal,
                                   changes: session.dictionaryChanges, sessionID: session.id ?? UUID(), appName: recoveryAppName,
                                   caution: recoveryReason == .uncertainWrite ? pendingCaution ?? RecoveryReason.uncertainWrite.explanation : nil,
                                   practice: isPracticeSession, date: Date()))
        pendingCaution = nil
        heldMessage = ""
        recoveryActionEpoch += 1
        pendingTarget?.stopObserving()
        session.cancel(); trial.discard(); recoveryReason = nil; recoveryDetail = ""; forcedRecovery = nil; recoveryAppName = nil
        notify()
    }
    func copyHeld(_ id: HeldWords.ID, pasteboard: NSPasteboard = .general) {
        guard let index = heldWords.firstIndex(where: { $0.id == id }) else { return }
        let held = heldWords[index]
        pasteboard.clearContents()
        guard pasteboard.setString(held.text, forType: .string) else {
            heldMessage = "Copy failed. Your earlier words are still here."; announce(heldMessage); return
        }
        heldWords.remove(at: index)
        heldMessage = ""
        message = "Copied. Your clipboard may sync through macOS."; announce("Copied to clipboard")
        resolveHistory(held.sessionID, to: .copied, text: held.text, app: held.appName, practice: held.practice)
        // Insert Last Dictation keeps any newer dictation; these words are older than one started after they moved here.
        if !held.practice, recentDictation.map({ $0.isExpired(at: Date()) }) ?? true || (recentDictatedAt ?? .distantFuture) < held.date {
            setRecentDictation(held.text, sessionID: held.sessionID, dictatedAt: held.date, app: held.appName, outcome: .copied)
        }
        // A newer dictation's original stays: these words are older than any change kept after they moved here.
        if !held.practice, let original = held.original, (lastDictationChange?.time ?? .distantPast) <= held.date {
            keepLastDictationChange(original: original, changes: held.changes, sessionID: held.sessionID)
        }
        if !hasWordsToReview { dismissRecovery?() }
        notify()
    }
    /// Shows the other version of earlier words the dictionary changed; Copy uses whichever is showing.
    func switchHeldWords(_ id: HeldWords.ID) {
        guard let index = heldWords.firstIndex(where: { $0.id == id }), let other = heldWords[index].alternate else { return }
        heldWords[index].alternate = heldWords[index].text; heldWords[index].text = other; heldWords[index].showingOriginal.toggle()
        announce(heldWords[index].showingOriginal ? "Showing original transcription" : "Showing \(Self.editedName(heldWords[index].changes))")
    }
    func discardHeld(_ id: HeldWords.ID) {
        guard heldWords.contains(where: { $0.id == id }) else { return }
        if let held = heldWords.first(where: { $0.id == id }), !forgetReview(of: held.sessionID) {
            heldMessage = "Within couldn’t remove these words from History, so they’re still here. Try again."
            announce(heldMessage); return
        }
        heldWords.removeAll { $0.id == id }; heldMessage = ""
        announce("Earlier words discarded")
        if !hasWordsToReview { dismissRecovery?() }
        notify()
    }
    /// Within's last insertion, when it went into this same field; the write decides spacing from its own snapshot.
    func continuation(for target: AccessibilityTarget) -> InsertionMemory? {
        guard let last = lastInsertion, last.pid == target.application.processIdentifier, CFEqual(last.element, target.element) else { return nil }
        return last.memory
    }
    /// Remembers a field only when its length and caret proved the insertion; anything else forgets.
    func remember(_ memory: InsertionMemory?, in target: AccessibilityTarget?) {
        guard let memory, let target else { lastInsertion = nil; return }
        lastInsertion = (target.application.processIdentifier, target.element, memory)
    }
    func releaseTarget() {
        // The reason goes first, so clearing the wait can't briefly show or announce a warning.
        initialBlock = nil; blockedAppName = nil; target?.stopObserving(); target = nil; pasteWithoutField = nil; pasteWithoutFieldLeft = false
        pendingCapture = nil
    }

    /// Whether a field Within found gets a paste rather than a direct write, with the paste fallback on.
    func choosesPaste(_ found: (target: AccessibilityTarget, canReplaceSelection: Bool)) -> Bool {
        sessionPasteFallback && Self.pasteFits(found)
    }
    static func pasteFits(_ found: (target: AccessibilityTarget, canReplaceSelection: Bool)) -> Bool {
        PasteFallback.pastesIntoField(canReplaceSelection: found.canReplaceSelection, checksWrites: found.target.checksWrites,
                                      typesInstead: found.target.typesInstead)
    }

    /// The trial's view of a paste with no field: permission, no secure input, the same app and window in front.
    func evidence(for destination: CompatibilityPaste.Destination) -> TargetEvidence {
        if pasteWithoutFieldLeft { return TargetEvidence(focusChanged: true) }
        return switch destination.blockReason() {
        case nil: TargetEvidence()
        case .permissionRequired?: TargetEvidence(permissionGranted: false)
        case .secureField?: TargetEvidence(secure: true)
        case .unknownSafety?: TargetEvidence(secure: nil)
        default: TargetEvidence(focusChanged: true)
        }
    }

    /// Maps a paste onto the trial. If zero apps read the staged clipboard item at or after Command-V and the field
    /// didn't confirm, surface `.uncertainWrite` ("Check the field") because Command-V was already sent, keeping the
    /// words available for review with a duplicate warning rather than falsely claiming "Pasted" or "Not inserted".
    func apply(_ outcome: CompatibilityPaste.Outcome) -> (unconfirmed: Bool, memory: InsertionMemory?, restoration: CompatibilityPaste.RestorationState) {
        switch outcome {
        case .pasted(_, let confirmed, let readObserved, let memory, let restoration):
            if !confirmed && !readObserved {
                trial.completeWrite(confirmed: false)
                let note = restoration == .failed ? " " + Self.clipboardNotRestored : ""
                forcedRecovery = "Within pressed Command-V, but couldn’t see the app read your words. Check the field before using them again.\(note)"
                return (true, nil, restoration)
            }
            trial.completeWrite(confirmed: true)
            return (!confirmed, memory, restoration)
        case .notSent(let reason, let detail):
            trial.writeNotApplied(reason); forcedRecovery = detail
            return (false, nil, .restored)
        }
    }

    /// Maps a checked delivery onto the trial. Nothing written keeps the specific reason, so a focus change still offers Return.
    func apply(_ outcome: CheckedInsert) {
        switch outcome {
        case .confirmed: trial.completeWrite(confirmed: true)
        case .uncertain: trial.completeWrite(confirmed: false)
        case .notApplied(let reason): trial.writeNotApplied(reason)
        }
    }

    /// Keys that move focus in a web page or form: Tab, Return, Enter, the arrows, Page Up and Page Down.
    static let focusMovingKeys: Set<UInt16> = [48, 36, 76, 123, 124, 125, 126, 116, 121]

    /// Returns whether the watch is in place; a wait for a field needs it.
    @discardableResult func startInputWatch() -> Bool {
        focusMayHaveMoved = false
        guard !previewMode else { return false }
        if inputWatch != nil { return true }
        inputWatch = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
            // Only whether a click happened or which key code was pressed; never the characters.
            guard event.type != .keyDown || Self.focusMovingKeys.contains(event.keyCode) else { return }
            MainActor.assumeIsolated { self?.focusMayHaveMoved = true; self?.pendingCapture = nil }
        }
        return inputWatch != nil
    }
    func stopInputWatch() {
        if let inputWatch { NSEvent.removeMonitor(inputWatch) }
        inputWatch = nil
    }

    /// Long enough for an Electron app to build its accessibility tree after Within first asks.
    static let chromiumCaptureWindow = Duration.seconds(4)

    /// Looks again for a Chromium app's field while dictation runs: only the app that was in front at the start,
    /// still in front, and only before the deadline. The field found is watched for focus changes from then on.
    /// Returns true when a protected field turned up: during recording it has already canceled the recording.
    @discardableResult
    func retryPendingCapture(duringRecording: Bool, now: Bool = false) -> Bool {
        guard let pending = pendingCapture, now || ContinuousClock.now >= nextCaptureAttempt else { return false }
        guard target == nil, !focusMayHaveMoved, ContinuousClock.now < pending.deadline,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pending.app.processIdentifier else { pendingCapture = nil; return false }
        let result = AccessibilityTarget.capture(expected: pending.app, allowUnsupported: sessionPasteFallback, budget: .milliseconds(200))
        // Spaced from when this attempt ended, so a slow app can't keep the main thread busy back to back.
        nextCaptureAttempt = .now.advanced(by: .milliseconds(150))
        switch result {
        case .success(let destination):
            guard destination.target.application.processIdentifier == pending.app.processIdentifier,
                  CFEqual(pending.window, destination.target.window), !focusMayHaveMoved, ContinuousClock.now < pending.deadline else {
                destination.target.stopObserving(); pendingCapture = nil; return false
            }
            target = destination.target
            pasteChosenForSession = choosesPaste(destination); pasteWouldHelp = Self.pasteFits(destination)
            pendingCapture = nil; pasteWithoutField = nil; initialBlock = nil
        case .failure(.blocked(.secureField)):
            // As at the start: a protected field is never dictated into, so the recording stops.
            pasteWithoutField = nil
            if duringRecording { cancel(reason: "Dictation is unavailable in protected fields. Recording canceled.", cause: .secureInput); return true }
            pendingCapture = nil
            return true
        case .failure(.blocked(.permissionRequired)):
            initialBlock = .permissionRequired; pendingCapture = nil; pasteWithoutField = nil
        case .failure(.blocked(let reason)):
            // The tree is up and focus is on something else: the user's focus isn't in a text field.
            if reason != .noTextField {
                initialBlock = reason; pendingCapture = nil
                if !PasteFallback.allowsPasteWithoutField(after: reason) { pasteWithoutField = nil }
            }
        case .failure(.noFocus):
            break
        case .failure(.unresponsive):
            nextCaptureAttempt = .now.advanced(by: .milliseconds(300))
        }
        return false
    }

    /// The reason in words, naming the app when Within knows it and saying what to do next.
    func recoveryExplanation(_ reason: RecoveryReason) -> String {
        let app = target?.appName ?? blockedAppName
        switch reason {
        case .noTextField:
            return app.map { "Within couldn’t find a text field in \($0) when you started. Click into the text box, then try again." }
                ?? reason.explanation
        case .notAccepted:
            return app.map { "Within couldn’t type into \($0) this time, so nothing was typed there." } ?? reason.explanation
        default:
            return reason.explanation
        }
    }

    func updateTypingHint() {
        let hint: String?
        if pendingCapture != nil || target != nil || pasteWithoutField != nil { hint = nil }
        else {
            switch initialBlock {
            case nil: hint = nil
            // Says what happens to the words; the review page names the reason, such as missing Accessibility access.
            default: hint = Self.typingHintShown
            }
        }
        guard typingHint != hint else { return }
        typingHint = hint
        // Said once when it appears mid-recording; a hint known at the start is part of "Recording started".
        if hint != nil, phase == .recording, audioFlowing { announce(Self.typingHintSpoken) }
    }
    static let typingHintSpoken = "Within can’t type into this app. Your words will wait in Within."
    /// Short enough for the pill beside the level bars and timer; the spoken and hover text says the rest.
    static let typingHintShown = "Can’t type here"

    // MARK: Pill outcome

    /// What the pill shows for a moment after a dictation ends, so the result is clear without opening Within.
    /// `review`: nothing was inserted; `uncertain`: a write may have landed. Both open the words when clicked.
    enum PillOutcome: Equatable { case inserted, pasted, review, uncertain, noSpeech, failed, checkField, notInserted }
    var pillOpensReview: Bool { pillOutcome == .review || pillOutcome == .uncertain }
    /// Long enough to read; a result that needs attention stays a little longer.
    static func pillOutcomeDuration(_ outcome: PillOutcome) -> Duration {
        switch outcome {
        case .inserted, .pasted, .noSpeech: .milliseconds(1400)
        // Long enough to click it.
        case .review, .uncertain: .milliseconds(4000)
        default: .milliseconds(2400)
        }
    }
    func flashOutcome(_ outcome: PillOutcome) {
        pillOutcomeTask?.cancel()
        pillOutcome = outcome; notify()
        schedulePillDismiss(after: Self.pillOutcomeDuration(outcome))
    }
    func setPillHovered(_ hovered: Bool) {
        pillHovered = hovered
        if hovered {
            pillOutcomeTask?.cancel(); pillOutcomeTask = nil
        } else if pillOutcome != nil {
            schedulePillDismiss(after: .milliseconds(1200))
        }
    }
    func schedulePillDismiss(after delay: Duration) {
        guard !pillHovered else { return }
        pillOutcomeTask?.cancel()
        pillOutcomeTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, !pillHovered else { return }
            pillOutcome = nil; pillOutcomeTask = nil; notify()
        }
    }
    func clearPillOutcome() {
        pillHovered = false
        pillOutcomeTask?.cancel(); pillOutcomeTask = nil
        // The panel hides at once, even when the start then stops short without another update.
        if pillOutcome != nil { pillOutcome = nil; notify() }
    }

    // MARK: Insert Last Dictation

    /// `dictatedAt` orders dictations: Earlier words carry when they were set aside, anything else is newer than them.
    /// `app` and `outcome` say where the words went, for Home's Latest card; never anything from the field.
    func setRecentDictation(_ text: String, sessionID: UUID, dictatedAt: Date = Date(), app: String? = nil, outcome: HistoryOutcome? = nil) {
        recentDictationExpiry?.cancel(); recentDictationExpiry = nil
        recentDictation = RecentDictation(text: text, sessionID: sessionID, app: app, outcome: outcome,
                                          keptInHistory: outcome != nil && historyRetention?.keepsHistory == true && !historyUnsaved && !historyUnreadable)
        recentDictatedAt = recentDictation == nil ? nil : dictatedAt
        if recentDictation != nil {
            recentDictationExpiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(RecentDictation.lifetime))
                guard !Task.isCancelled else { return }
                self?.expireRecentDictation(sessionID: sessionID)
            }
        }
        notify()
    }
    /// The five-minute limit. An earlier dictation's timer never clears a later one.
    func expireRecentDictation(sessionID: UUID) {
        guard recentDictation?.sessionID == sessionID else { return }
        clearRecentDictation()
    }
    func clearRecentDictation() {
        recentDictationExpiry?.cancel(); recentDictationExpiry = nil
        recentDictatedAt = nil
        if recentDictation != nil { recentDictation = nil; notify() }
    }
    /// Words waiting for review come first; otherwise the newest dictation, if it's under five minutes old.
    var canInsertLast: Bool {
        guard !insertingLast, !editingShortcut, activeCapture == .none else { return false }
        if phase == .recovery { return !workerBusy && !returning && !pendingText.isEmpty && !isPracticeSession }
        // Not while a dictation is still finishing, such as a paste waiting to restore the clipboard.
        return phase == .ready && !workerBusy && recentDictation.map { !$0.isExpired(at: Date()) } == true
    }
    static let insertLastUnavailable = "No recent dictation to insert. Within keeps the last one for 5 minutes."

    /// Home's Copy on the Latest card: the clipboard only when chosen. History, if on, already has these words.
    func copyRecentDictation(pasteboard: NSPasteboard = .general) {
        guard let recent = recentDictation, !recent.isExpired(at: Date()) else {
            clearRecentDictation(); message = "Your last dictation is no longer kept."; announce(message); notify(); return
        }
        pasteboard.clearContents()
        if pasteboard.setString(recent.text, forType: .string) {
            message = "Copied. Your clipboard may sync through macOS."; announce("Copied to clipboard")
        } else { message = "Copy failed. Your last dictation is still here."; announce(message) }
        notify()
    }
    /// The chosen microphone's name for Home's one-line summary, as the picker names it.
    var microphoneName: String { selectedInputName == "System default" ? "System default microphone" : selectedInputName }

    /// Writes the newest dictation into the field in front, through Accessibility as a dictation would. With the paste
    /// fallback on, it pastes where a dictation would. Words waiting for review are resolved once the write or paste is
    /// confirmed; an unconfirmed paste leaves them in review with a caution, and a newest dictation is labeled Pasted.
    func insertLast() {
        guard canInsertLast else {
            if !insertingLast, !editingShortcut, activeCapture == .none, phase == .ready, !workerBusy {
                // A clock set back can expire the words before their timer does.
                if recentDictation?.isExpired(at: Date()) == true { clearRecentDictation() }
                message = Self.insertLastUnavailable; announce(message); flashOutcome(.notInserted)
            }
            return
        }
        let pendingID = phase == .recovery ? session.id : nil
        guard let words = pendingID == nil ? recentDictation?.text : pendingText else { return }
        // The destination is the field in front at the moment of the request, captured and watched from now on, so a
        // later switch to another app or field stops the write. A Within panel holding the keyboard is never a target.
        // The app in front is read once, before the lookup: a switch during it fails the capture rather than moving it.
        let front = NSWorkspace.shared.frontmostApplication
        let mine = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        // Words whose last write may still land are never pasted too: that could double them.
        // Also enforce the same pre-setup paste authorization check as ordinary dictation.
        let mayPaste = pasteFallbackAuthorized && !(pendingID != nil && recoveryReason == .uncertainWrite)
        // Read before the lookup, so a switch to another window during it can't become the paste's destination.
        let windowAtRequest = !mine ? front.flatMap(AccessibilityTarget.focusedWindow(of:)) : nil
        let captured: Result<(target: AccessibilityTarget, canReplaceSelection: Bool), TargetError> =
            NSApp.keyWindow == nil && front != nil && !mine
            ? AccessibilityTarget.capture(expected: front, expectedWindow: windowAtRequest, allowUnsupported: mayPaste, budget: .milliseconds(400))
            : .failure(.blocked(.noTextField))
        let target: AccessibilityTarget?
        var pasteDestination: CompatibilityPaste.Destination?
        switch captured {
        case .success(let found):
            target = found.target
            if mayPaste, PasteFallback.pastesIntoField(canReplaceSelection: found.canReplaceSelection, checksWrites: found.target.checksWrites,
                                                       typesInstead: found.target.typesInstead) {
                pasteDestination = .init(target: found.target)
            }
        case .failure(let failure):
            // With the paste fallback on, the app in front gets a paste where no field could be checked, as a dictation
            // would: never after a timeout, and only with its focused window known.
            let reason: RecoveryReason? = switch failure { case .blocked(let reason): reason; case .noFocus: .noTextField; case .unresponsive: nil }
            guard mayPaste, NSApp.keyWindow == nil, let reason, PasteFallback.allowsPasteWithoutField(after: reason), let front, !mine,
                  let window = windowAtRequest, AccessibilityTarget.pasteBlockWithoutField(in: front) == nil else {
                message = Self.insertLastRefusal(failure); announce(message); flashOutcome(.notInserted); return
            }
            target = nil
            pasteDestination = .init(app: front, window: window)
        }
        guard let destinationApp = target?.application ?? pasteDestination?.app else { return }
        insertingLast = true; insertLastTarget = target; notify()
        // With no field to watch, any switch to another app stops the paste, even one back again.
        insertLastPasteApp = target == nil ? destinationApp.processIdentifier : nil; insertLastPasteLeft = false
        let epoch = insertLastEpoch, historyEpoch = historyRemovalEpoch
        Task { [weak self] in
            defer { target?.stopObserving(); self?.insertLastTarget = nil; self?.insertLastPasteApp = nil }
            guard let self else { return }
            defer { insertingLast = false; notify() }
            let stillValid = { [weak self] () -> Bool in
                guard let self, insertLastEpoch == epoch, activeCapture == .none, !editingShortcut, !insertLastPasteLeft else { return false }
                // The keyboard must still be in that app: not in a Within panel, not in another app.
                guard NSApp.keyWindow == nil,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == destinationApp.processIdentifier else { return false }
                return pendingID.map { self.session.isCurrent($0) && self.phase == .recovery } ?? true
            }
            guard stillValid() else { return }
            let continuing = target.flatMap(continuation(for:))
            let delivery: Delivery
            // A paste the field didn't confirm has gone, but may not have arrived: a newest dictation is labeled Pasted,
            // and words waiting for review stay there with a caution.
            var pastedUnconfirmed = false, clipboardRestoreFailed = false, notSentDetail: String?
            let onRestoreFailed: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                message = Self.clipboardNotRestored; notify(); announce(message)
            }
            if let pasteDestination {
                switch await CompatibilityPaste.perform(text: words, into: pasteDestination, continuing: continuing,
                                                        stillCurrent: stillValid, onRestoreFailed: onRestoreFailed) {
                case .pasted(let written, let confirmed, let readObserved, let memory, let restoration):
                    pastedUnconfirmed = !confirmed; clipboardRestoreFailed = restoration == .failed
                    if !confirmed && !readObserved {
                        let note = clipboardRestoreFailed ? " " + Self.clipboardNotRestored : ""
                        notSentDetail = "Within pressed Command-V, but couldn’t see the app read your words. Check the field before trying again.\(note)"
                        delivery = Delivery(outcome: .uncertain, written: written)
                    } else {
                        delivery = Delivery(outcome: confirmed || pendingID == nil ? .confirmed : .uncertain, written: written, memory: memory)
                    }
                case .notSent(let reason, let detail):
                    notSentDetail = detail
                    delivery = Delivery(outcome: .notApplied(reason), written: words)
                }
            } else if let target {
                delivery = target.checksWrites ? await target.insertChecked(words, continuing: continuing, stillCurrent: stillValid)
                                               : await target.writeDirect(words, continuing: continuing, stillCurrent: stillValid)
            } else { return }
            let place: HistoryOutcome = pastedUnconfirmed ? .pasted : .inserted
            let appName = target?.capturedAppName ?? Self.shownName(of: destinationApp)
            let app = appName ?? "the app in front"
            let caution = notSentDetail ?? (pastedUnconfirmed
                ? "Within pasted these words into \(app) but couldn’t see them arrive. They may already be there, so check before using them again."
                : "Within couldn’t confirm these words arrived in \(app). They may already be there, so check before using them again.")
            // A lock or sleep during the write: what was written still resolves the waiting words, but nothing is
            // remembered, shown or announced afterwards.
            let boundaryPassed = insertLastEpoch != epoch
            let historyKept = historyRemovalEpoch == historyEpoch
            if boundaryPassed {
                guard let id = pendingID, session.isCurrent(id), phase == .recovery else { return }
                if delivery.outcome == .confirmed {
                    clearResolved()
                    if historyKept { resolveHistory(id, to: place, text: words, app: appName, practice: false) }
                } else if delivery.outcome == .uncertain {
                    trial.recover(.uncertainWrite); recoveryReason = .uncertainWrite
                    recoveryDetail = caution; pendingCaution = caution; recoverySuggestsPaste = false
                }
                return
            }
            switch delivery.outcome {
            case .confirmed:
                remember(delivery.memory, in: target)
                if let id = pendingID, session.isCurrent(id), phase == .recovery {
                    let original = session.originalTranscription, changes = session.dictionaryChanges
                    clearResolved()
                    // History deleted or cleared during the write stays that way, and so do the words it removed.
                    if historyKept {
                        resolveHistory(id, to: place, text: words, app: appName, practice: false)
                        if let original { keepLastDictationChange(original: original, changes: changes, sessionID: id) }
                        setRecentDictation(words, sessionID: id, app: appName, outcome: place)
                    }
                }
                let note = clipboardRestoreFailed ? " " + Self.clipboardNotRestored : ""
                if pastedUnconfirmed {
                    message = "Pasted into \(app).\(note)"; announce("Last dictation pasted.\(note)"); flashOutcome(.pasted)
                } else {
                    message = "Inserted into \(app).\(note)"; announce("Last dictation inserted.\(note)"); flashOutcome(.inserted)
                }
            case .uncertain:
                lastInsertion = nil
                message = notSentDetail ?? (pastedUnconfirmed ? "Within pasted into \(app) but couldn’t see the words arrive. Check the field before trying again."
                    : "Within couldn’t confirm the words arrived in \(app). Check the field before trying again.")
                if clipboardRestoreFailed, !message.contains(Self.clipboardNotRestored) { message += " " + Self.clipboardNotRestored }
                if let id = pendingID, session.isCurrent(id), phase == .recovery {
                    trial.recover(.uncertainWrite); recoveryReason = .uncertainWrite
                    recoveryDetail = caution
                    pendingCaution = recoveryDetail; recoverySuggestsPaste = false
                }
                announce(message); flashOutcome(.checkField)
            case .notApplied:
                message = notSentDetail
                    ?? (pasteDestination == nil ? "Within couldn’t type into \(app). Nothing was typed." : "Within couldn’t paste into \(app). Nothing was pasted.")
                announce(message); flashOutcome(.notInserted)
            }
            notify()
        }
    }

    static let clipboardNotRestored = "Within couldn’t put your previous clipboard back."
    /// The app's name as macOS shows it, or nil when it has none.
    static func shownName(of app: NSRunningApplication) -> String? {
        let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }

    /// Why nothing was typed, and what to do next. With the paste fallback on, the reasons a paste could cover never get here.
    static func insertLastRefusal(_ failure: TargetError) -> String {
        switch failure {
        case .blocked(.secureField): "Within doesn’t type into protected fields."
        case .blocked(.permissionRequired): "Allow Accessibility for Within in System Settings to insert your words."
        case .blocked(.noTextField), .blocked(.targetUnavailable), .noFocus: "Click into a text field in another app, then try Insert Last Dictation again."
        case .unresponsive: "The app took too long to answer. Try Insert Last Dictation again."
        case .blocked: "Within can’t type into this field. Nothing was typed."
        }
    }
    func setInsertLastShortcut(_ enabled: Bool) {
        insertLastShortcutEnabled = enabled
        if !previewMode { UserDefaults.standard.set(enabled, forKey: "insertLastShortcut") }
        registerInsertLastShortcut(); notify()
    }
    /// Registers Control–Command and the key that types "v" in the current layout, or says why it can't.
    func registerInsertLastShortcut() {
        guard !previewMode, !editingShortcut else { return }
        defer { notify() }
        insertLastShortcutMessage = ""; insertLastShortcutActive = false
        guard insertLastShortcutEnabled else { shortcut.unregisterInsertLast(); return }
        guard let key = CompatibilityPaste.commandVKeyCode() else {
            shortcut.unregisterInsertLast()
            insertLastShortcutMessage = "Within couldn’t find the V key in this keyboard layout. Use the menu bar item instead."
            return
        }
        if !dictationShortcut.isModifierOnly, dictationShortcut.keyCode == key,
           dictationShortcut.modifiers == DictationShortcut.control | DictationShortcut.command {
            shortcut.unregisterInsertLast()
            insertLastShortcutMessage = "Your dictation shortcut uses Control–Command–V. Choose another dictation shortcut, or use the menu bar item."
            return
        }
        insertLastShortcutActive = shortcut.registerInsertLast(keyCode: key)
        if !insertLastShortcutActive {
            insertLastShortcutMessage = "Another app already uses Control–Command–V. Use the menu bar item, or turn that app’s shortcut off."
        }
    }

    // MARK: Original transcription

    /// Your spellings left Within: keeps the original transcription in memory for Copy original transcription.
    /// Only a later dictation the dictionary changed replaces it.
    func keepLastDictationChange(original: String, changes: [DictionaryChange], sessionID: UUID) {
        setLastDictationChange(LastDictationChange(sessionID: sessionID, original: original, changes: changes, time: Date()))
        lastChangeExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            guard !Task.isCancelled else { return }
            self?.expireLastDictationChange(sessionID: sessionID)
        }
    }
    func setLastDictationChange(_ change: LastDictationChange?) {
        lastChangeExpiry?.cancel(); lastChangeExpiry = nil
        lastDictationChange = change; lastChangeCopyFailed = false; lastChangeExpiredWhileFocused = false
        notify()
    }
    func clearLastDictationChange() {
        if lastDictationChange != nil || lastChangeExpiredWhileFocused { setLastDictationChange(nil) }
    }
    /// The 5-minute limit. An earlier dictation's timer never clears a later one.
    func expireLastDictationChange(sessionID: UUID) {
        guard lastDictationChange?.sessionID == sessionID else { return }
        let focused = lastChangeRowHasFocus
        setLastDictationChange(nil)
        lastChangeExpiredWhileFocused = focused
    }
    func lastChangeRowLostFocus() {
        lastChangeRowHasFocus = false
        if lastChangeExpiredWhileFocused { lastChangeExpiredWhileFocused = false }
    }
    func dismissLastDictationChange() { clearLastDictationChange() }
    func copyLastOriginal(pasteboard: NSPasteboard = .general) {
        guard let change = lastDictationChange else {
            guard lastChangeExpiredWhileFocused else { return }
            clearLastDictationChange(); message = "The original transcription is no longer kept."; announce(message); return
        }
        pasteboard.clearContents()
        guard pasteboard.setString(change.original, forType: .string) else {
            lastChangeCopyFailed = true; announce("Copy failed. The original transcription is still here."); return
        }
        clearLastDictationChange()
        message = "Copied the original transcription. Your clipboard may sync through macOS."; announce("Copied the original transcription")
    }
    /// Previews and native checks only: no timer starts.
    func previewLastDictationChange(_ change: LastDictationChange?) {
        guard previewMode else { return }
        setLastDictationChange(change)
    }
    static func count(_ number: Int, _ noun: String) -> String { "\(number) \(noun)\(number == 1 ? "" : "s")" }
    /// A paste the field couldn't confirm: says where it went, so the person knows where to look.
    static func pastedMessage(app: String?, changes: [DictionaryChange], note: String? = nil) -> String {
        resultMessage(app.map { "Pasted into \($0)" } ?? "Pasted", changes: changes, note: note)
    }
    static func insertedMessage(changes: [DictionaryChange], note: String? = nil) -> String {
        resultMessage("Inserted", changes: changes, note: note)
    }
    /// "Inserted with 2 dictionary changes and cleaned up.", then any note, then "Microphone off.", which stays last.
    static func resultMessage(_ place: String, changes: [DictionaryChange], note: String?) -> String {
        let spelled = changes.filter { !$0.isCleanup }.count, cleaned = changes.contains(where: \.isCleanup)
        let result = switch (spelled, cleaned) {
        case (0, false): "\(place)."
        case (0, true): "\(place) and cleaned up."
        case (_, false): "\(place) with \(count(spelled, "dictionary change"))."
        default: "\(place) with \(count(spelled, "dictionary change")) and cleaned up."
        }
        return result + (note.map { " \($0)" } ?? "") + " Microphone off."
    }
    /// Who changed the words: your dictionary, Clean up my words, or both.
    static func changeSummary(_ changes: [DictionaryChange]) -> String {
        let spelled = changes.contains { !$0.isCleanup }, cleaned = changes.contains(where: \.isCleanup)
        let who = spelled && cleaned ? "Your dictionary and cleanup" : cleaned ? "Cleanup" : "Your dictionary"
        return "\(who) made \(count(changes.count, "change"))"
    }
    /// The changed version's name beside "original transcription".
    static func editedName(_ changes: [DictionaryChange]) -> String {
        let spelled = changes.contains { !$0.isCleanup }, cleaned = changes.contains(where: \.isCleanup)
        return spelled && cleaned ? "your edited words" : cleaned ? "cleaned-up words" : "your spellings"
    }

    // MARK: Practice

    func appendPractice(_ result: DictionaryResult) {
        let separator = practiceText.isEmpty ? "" : "\n"
        appendingPractice = true; practiceText += separator + result.text; appendingPractice = false
        practiceChange = result.changed ? PracticeChange(separator: separator, text: result.text, original: result.original, changes: result.changes) : nil
    }
    /// Only while the practice text is unedited since that result, so exactly the appended words are replaced.
    func useOriginalPracticeText() {
        guard let change = practiceChange, change.restorable else { return }
        let appended = (change.separator + change.text).utf8
        guard practiceText.utf8.suffix(appended.count).elementsEqual(appended) else { return }
        practiceText = String(decoding: practiceText.utf8.dropLast(appended.count), as: UTF8.self) + change.separator + change.original
        practiceChange = nil
        announce("Practice text now uses the original transcription")
    }
    func clearPractice() { practiceText = ""; practiceChange = nil }

}
