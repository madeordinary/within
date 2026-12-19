import XCTest
@testable import WithinCore

final class WorkflowTests: XCTestCase {
    func testCancellationInvalidatesEveryLateResult() {
        var state = SessionState()
        let first = state.begin()!
        XCTAssertTrue(state.recording(first))
        state.cancel()
        let second = state.begin()!
        XCTAssertFalse(state.stopped(first))
        XCTAssertFalse(state.recover("Late words", id: first))
        state.finish(first)
        XCTAssertTrue(state.isCurrent(second))
        XCTAssertEqual(state.phase, .preparing)
    }
    func testRecoveryCannotBeReplaced() {
        var state = SessionState()
        let id = state.begin()!
        _ = state.recording(id); _ = state.stopped(id)
        XCTAssertTrue(state.recover("Keep", id: id))
        XCTAssertNil(state.begin())
        XCTAssertEqual(state.transcript, "Keep")
        state.finish(id)
        XCTAssertNil(state.transcript)
    }
    func testRecoveryKeepsBothVersionsAndSwitches() {
        var state = SessionState()
        let id = state.begin()!
        _ = state.recording(id); _ = state.stopped(id)
        let change = DictionaryChange(transcribed: "gira", written: "Jira", outputUTF8Range: 14..<18)
        XCTAssertTrue(state.recover(DictionaryResult(original: "I filed it in gira.", text: "I filed it in Jira.", changes: [change]), id: id))
        XCTAssertEqual(state.transcript, "I filed it in Jira.")
        XCTAssertEqual(state.alternateTranscript, "I filed it in gira.")
        XCTAssertFalse(state.showingOriginal)
        XCTAssertEqual(state.originalTranscription, "I filed it in gira.")
        XCTAssertEqual(state.dictionaryChanges, [change])
        XCTAssertTrue(state.switchPendingWords())
        XCTAssertEqual(state.transcript, "I filed it in gira.")
        XCTAssertEqual(state.alternateTranscript, "I filed it in Jira.")
        XCTAssertTrue(state.showingOriginal)
        XCTAssertNil(state.originalTranscription)
        XCTAssertEqual(state.dictionaryChanges, [change])
        XCTAssertTrue(state.switchPendingWords())
        XCTAssertEqual(state.transcript, "I filed it in Jira.")
        XCTAssertEqual(state.alternateTranscript, "I filed it in gira.")
        XCTAssertFalse(state.showingOriginal)
        XCTAssertEqual(state.originalTranscription, "I filed it in gira.")
        XCTAssertTrue(state.switchPendingWords())
        state.cancel()
        XCTAssertEqual(state.phase, .ready)
        XCTAssertNil(state.transcript)
        XCTAssertNil(state.alternateTranscript)
        XCTAssertFalse(state.showingOriginal)
        XCTAssertNil(state.originalTranscription)
        XCTAssertTrue(state.dictionaryChanges.isEmpty)
    }
    func testUnchangedResultOffersNoSwitch() {
        var state = SessionState()
        let id = state.begin()!
        _ = state.recording(id); _ = state.stopped(id)
        XCTAssertTrue(state.recover("Keep my words.", id: id))
        XCTAssertFalse(state.switchPendingWords())
        XCTAssertEqual(state.transcript, "Keep my words.")
        XCTAssertNil(state.alternateTranscript)
        XCTAssertFalse(state.showingOriginal)
        XCTAssertNil(state.originalTranscription)
        XCTAssertTrue(state.dictionaryChanges.isEmpty)
        XCTAssertTrue(state.recover(DictionaryResult(unchanged: "Keep my words."), id: id))
        XCTAssertFalse(state.switchPendingWords())
        XCTAssertNil(state.alternateTranscript)
    }
    func testLateSwitchAfterFinishIsRejected() {
        var state = SessionState()
        let id = state.begin()!
        _ = state.recording(id); _ = state.stopped(id)
        let change = DictionaryChange(transcribed: "gira", written: "Jira", outputUTF8Range: 14..<18)
        XCTAssertTrue(state.recover(DictionaryResult(original: "I filed it in gira.", text: "I filed it in Jira.", changes: [change]), id: id))
        state.finish(id)
        XCTAssertFalse(state.switchPendingWords())
        XCTAssertNil(state.transcript)
        XCTAssertNil(state.alternateTranscript)
        XCTAssertNil(state.originalTranscription)
        XCTAssertTrue(state.dictionaryChanges.isEmpty)
        let next = state.begin()!
        XCTAssertFalse(state.switchPendingWords())
        XCTAssertTrue(state.isCurrent(next))
        XCTAssertEqual(state.phase, .preparing)
        XCTAssertNil(state.transcript)
    }
    func testFormattingIsDeterministicAndRejectsNonSpeech() {
        XCTAssertEqual(TranscriptFormatting.clean("<|nospeech|> . \n"), "")
        XCTAssertEqual(TranscriptFormatting.clean("  Hello\t  world.  "), "Hello world.")
        XCTAssertEqual(TranscriptFormatting.clean("Keep my words, exactly!"), "Keep my words, exactly!")
    }
    func testRingWrapPreservesOrderAndRejectsOverflow() {
        let ring = AudioRing(capacity: 4, sampleLimit: 20)
        [Float(1),2,3].withUnsafeBufferPointer { XCTAssertEqual(ring.push($0.baseAddress!, count: 3), 0) }
        XCTAssertEqual(ring.drain(upTo: 2), [1,2])
        [Float(4),5,6].withUnsafeBufferPointer { XCTAssertEqual(ring.push($0.baseAddress!, count: 3), 0) }
        XCTAssertEqual(ring.pending, 4)
        [Float(7)].withUnsafeBufferPointer { XCTAssertEqual(ring.push($0.baseAddress!, count: 1), 2) }
        XCTAssertEqual(ring.drain(upTo: 10), [3,4,5,6])
        XCTAssertEqual(ring.samplesCaptured, 6)
    }
    func testDurationLimitIsMeasuredInSamples() {
        let ring = AudioRing(capacity: 10, sampleLimit: 3)
        [Float(1),2,3,4,5].withUnsafeBufferPointer { XCTAssertEqual(ring.push($0.baseAddress!, count: 5), 3) }
        XCTAssertEqual(ring.samplesCaptured, 3)
        XCTAssertEqual(ring.drain(upTo: 10), [1,2,3])
        ring.close()
        XCTAssertEqual(ring.status, 3)
    }
    func testShortQuietPhraseInALongCaptureCountsAsSoundButClicksDoNot() {
        // A minute at 48 kHz in 100 ms callbacks, as a slow input device might deliver it.
        let rate = 48_000.0, block = 4800
        func capture(_ fill: (Int) -> Float) -> AudioRing {
            let ring = AudioRing(capacity: 2_880_000, sampleLimit: 2_880_000, sampleRate: rate)
            var samples = [Float](repeating: 0, count: block)
            for start in stride(from: 0, to: 2_880_000, by: block) {
                for i in 0..<block { samples[i] = fill(start + i) }
                samples.withUnsafeBufferPointer { _ = ring.push($0.baseAddress!, count: block) }
            }
            return ring
        }
        // 0.3 s at about -47 dBFS in a minute at about -80 dBFS.
        let phrase = capture { $0 < 14_400 ? 0.0045 : 0.0001 }
        XCTAssertLessThan(phrase.meanEnergy, 0.0000002, "the old whole-session gate would have discarded this")
        XCTAssertTrue(phrase.heardSound(sampleRate: rate))
        XCTAssertFalse(capture { _ in 0.0001 }.heardSound(sampleRate: rate))
        // Two loud clicks in otherwise silent callbacks light two 10 ms windows, not 200 ms.
        let clicks = capture { $0 == 100 || $0 == 24_100 ? 0.1 : 0 }
        XCTAssertEqual(clicks.audibleSamples, 960)
        XCTAssertFalse(clicks.heardSound(sampleRate: rate))
        // A 0.1 s burst is still too short to count as speech.
        XCTAssertFalse(capture { $0 < 4800 ? 0.0045 : 0.0001 }.heardSound(sampleRate: rate))
        // A single 0.1-amplitude click in a 1-second 48 kHz clip exceeds meanEnergy (2.08e-7 >= 2.0e-7)
        // but lights only one 10 ms window (< 50 ms), so it must NOT pass as speech.
        let oneSecondClick = AudioRing(capacity: 48_000, sampleLimit: 48_000, sampleRate: rate)
        var clickBuf = [Float](repeating: 0, count: 48_000)
        clickBuf[1000] = 0.1
        clickBuf.withUnsafeBufferPointer { _ = oneSecondClick.push($0.baseAddress!, count: 48_000) }
        XCTAssertGreaterThan(oneSecondClick.meanEnergy, 0.0000002)
        XCTAssertFalse(oneSecondClick.heardSound(sampleRate: rate))
        // A single click in a trailing incomplete 10 ms window (48,128 samples = 100 full + 128 trailing)
        // must also register in audibleSamples (> 0, < 50 ms) and be rejected rather than hitting the zero-audible path.
        let trailingClick = AudioRing(capacity: 48_128, sampleLimit: 48_128, sampleRate: rate)
        var trailingBuf = [Float](repeating: 0, count: 48_128)
        trailingBuf[48_127] = 0.1
        trailingBuf.withUnsafeBufferPointer { _ = trailingClick.push($0.baseAddress!, count: 48_128) }
        XCTAssertGreaterThan(trailingClick.meanEnergy, 0.0000002)
        XCTAssertEqual(trailingClick.audibleSamples, 128)
        XCTAssertFalse(trailingClick.heardSound(sampleRate: rate))
        // A short 100 ms spoken syllable in a 1-second clip has both energy and >= 50 ms audible windows.
        let shortWord = AudioRing(capacity: 48_000, sampleLimit: 48_000, sampleRate: rate)
        var wordBuf = [Float](repeating: 0, count: 48_000)
        for i in 0..<4800 { wordBuf[i] = 0.01 }
        wordBuf.withUnsafeBufferPointer { _ = shortWord.push($0.baseAddress!, count: 48_000) }
        XCTAssertTrue(shortWord.heardSound(sampleRate: rate))
        // Steady very-quiet distant speech (-64 dBFS, rms=0.00063 -> energy=4e-7 >= 2e-7, audibleSamples=0) still passes.
        let quietVoice = AudioRing(capacity: 48_000, sampleLimit: 48_000, sampleRate: rate)
        let quietBuf = [Float](repeating: 0.00063, count: 48_000)
        quietBuf.withUnsafeBufferPointer { _ = quietVoice.push($0.baseAddress!, count: 48_000) }
        XCTAssertEqual(quietVoice.audibleSamples, 0)
        XCTAssertGreaterThan(quietVoice.meanEnergy, 0.0000002)
        XCTAssertTrue(quietVoice.heardSound(sampleRate: rate))
    }
    func testClicksStraddlingWindowsAtALowRateStillDoNotCountAsSpeech() {
        // At 8 kHz, two 2-sample clicks each straddling a window boundary light four 10 ms windows: 40 ms.
        let rate = 8000.0
        let ring = AudioRing(capacity: 480_000, sampleLimit: 480_000, sampleRate: rate)
        var samples = [Float](repeating: 0, count: 800)
        for start in stride(from: 0, to: 480_000, by: 800) {
            for i in 0..<800 { let n = start + i; samples[i] = [79, 80, 240_079, 240_080].contains(n) ? 0.1 : 0 }
            samples.withUnsafeBufferPointer { _ = ring.push($0.baseAddress!, count: 800) }
        }
        XCTAssertEqual(ring.audibleSamples, 320)
        XCTAssertFalse(ring.heardSound(sampleRate: rate))
    }
    func testClosedRingRejectsNewAudio() {
        let ring = AudioRing(capacity: 8, sampleLimit: 20)
        ring.close()
        [Float(1)].withUnsafeBufferPointer { XCTAssertEqual(ring.push($0.baseAddress!, count: 1), 1) }
        XCTAssertEqual(ring.pending, 0)
    }
    func testStopDiagnosticsPreserveFirstCauseUntilNextSession() {
        let held = ShortcutChordState(controlHeld: true, shiftHeld: true, triggerHeld: true)
        var tracker = RecordingStopTracker()
        tracker.record(RecordingStopDiagnostic(cause: .hotKeyRelease, phase: .preparing,
            hardwareChord: held, sessionChord: held, eventListeningAllowed: true))
        tracker.record(RecordingStopDiagnostic(cause: .pipelineError, phase: .transcribing,
            hardwareChord: held, sessionChord: held, eventListeningAllowed: true))
        XCTAssertEqual(tracker.lastStop?.cause, .hotKeyRelease)
        XCTAssertEqual(tracker.lastStop?.phase, "preparing")
        tracker.begin()
        XCTAssertNil(tracker.lastStop)
        tracker.record(RecordingStopDiagnostic(cause: .holdWatchdog, phase: .recording,
            hardwareChord: held, sessionChord: held, eventListeningAllowed: false))
        XCTAssertEqual(tracker.lastStop?.cause, .holdWatchdog)
    }
    func testStopDiagnosticExportContainsOnlyClosedNonContentFields() throws {
        let held = ShortcutChordState(controlHeld: true, shiftHeld: true, triggerHeld: true)
        let released = ShortcutChordState(controlHeld: true, shiftHeld: true, triggerHeld: false)
        let observation = RecordingStopDiagnostic(cause: .holdWatchdog, phase: .recording,
            hardwareChord: released, sessionChord: held, eventListeningAllowed: false,
            audioConfiguration: AudioConfigurationObservation(engineRunning: true,
                deviceUnchanged: true, deviceAvailable: true, inputFormatUnchanged: true, tapFormatUnchanged: true))
        let report = DiagnosticsReport(appVersion: "test", macOSVersion: "test", architecture: "arm64",
            microphonePermission: "allowed", accessibilityPermission: true, shortcutRegistered: true,
            microphoneSelection: "system_default", modelInstalled: true, modelRevision: "test",
            lastModelCheck: "passed", lastErrorCode: "none", lastRecordingStop: observation)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.preview().utf8)) as? [String: Any])
        XCTAssertEqual(json["schema"] as? Int, 6)
        XCTAssertEqual(json["telemetry"] as? Bool, false)
        XCTAssertEqual(Set(json.keys), Self.reportKeys.union(["lastRecordingStop"]))
        let stop = try XCTUnwrap(json["lastRecordingStop"] as? [String: Any])
        XCTAssertEqual(Set(stop.keys), ["cause", "phase", "hardwareChord", "sessionChord", "eventListeningAllowed", "audioConfiguration"])
        let configuration = try XCTUnwrap(stop["audioConfiguration"] as? [String: Any])
        XCTAssertEqual(Set(configuration.keys), ["engineRunning", "deviceUnchanged", "deviceAvailable", "inputFormatUnchanged", "tapFormatUnchanged"])
        XCTAssertTrue(configuration.values.allSatisfy { $0 is Bool })
        for field in ["hardwareChord", "sessionChord"] {
            let chord = try XCTUnwrap(stop[field] as? [String: Any])
            XCTAssertEqual(Set(chord.keys), ["controlHeld", "shiftHeld", "triggerHeld"])
            XCTAssertTrue(chord.values.allSatisfy { $0 is Bool })
        }
    }
    func testStartupTimingsUseOneMonotonicSessionAndFreezeAtFirstAudio() throws {
        var tracker = RecordingStartupTracker()
        let start = ContinuousClock.now
        tracker.mark(.modelReady, at: start)
        XCTAssertNil(tracker.latest)
        tracker.begin(trigger: .holdShortcut, practice: false, at: start)
        tracker.mark(.permissionsReady, at: start.advanced(by: .milliseconds(-1)))
        XCTAssertTrue(try XCTUnwrap(tracker.latest).milliseconds.isEmpty)
        tracker.mark(.modelReady, at: start.advanced(by: .milliseconds(300)))
        tracker.mark(.modelReady, at: start.advanced(by: .milliseconds(800)))
        tracker.mark(.firstAudioObserved, at: start.advanced(by: .milliseconds(2400)))
        tracker.mark(.audioEngineStarted, at: start.advanced(by: .milliseconds(2500)))
        XCTAssertEqual(tracker.latest?.milliseconds, ["modelReady": 300, "firstAudioObserved": 2400])
        tracker.begin(trigger: .tapShortcut, practice: true, at: start)
        XCTAssertTrue(try XCTUnwrap(tracker.latest).milliseconds.isEmpty)
        tracker.mark(.modelReady, at: start.advanced(by: .milliseconds(275)))
        tracker.finish() // Canceled preparation must not acquire later milestones.
        tracker.mark(.firstAudioObserved, at: start.advanced(by: .seconds(2)))
        XCTAssertEqual(tracker.latest?.milliseconds, ["modelReady": 275])
    }
    func testDecoderReadinessAfterFirstAudioIsKeptAndClosesTheStartup() {
        var tracker = RecordingStartupTracker()
        let start = ContinuousClock.now
        tracker.begin(trigger: .holdShortcut, practice: false, at: start)
        tracker.mark(.audioEngineStarted, at: start.advanced(by: .milliseconds(60)))
        tracker.mark(.firstAudioObserved, at: start.advanced(by: .milliseconds(90)))
        tracker.mark(.recordingPublished, at: start.advanced(by: .milliseconds(95))) // audio-path stages are frozen
        tracker.mark(.speechReady, at: start.advanced(by: .milliseconds(110)))
        tracker.mark(.targetRechecked, at: start.advanced(by: .milliseconds(120)))
        XCTAssertEqual(tracker.latest?.milliseconds, ["audioEngineStarted": 60, "firstAudioObserved": 90, "speechReady": 110])
    }
    func testDecoderMayStillReportReadinessAfterTheRecordingStops() {
        var tracker = RecordingStartupTracker()
        let start = ContinuousClock.now
        tracker.begin(trigger: .holdShortcut, practice: false, at: start)
        tracker.mark(.audioEngineStarted, at: start.advanced(by: .milliseconds(40)))
        tracker.recordingStopped()
        tracker.mark(.firstAudioObserved, at: start.advanced(by: .milliseconds(60))) // frozen after the stop
        tracker.mark(.speechReady, at: start.advanced(by: .milliseconds(70)))
        tracker.mark(.speechReady, at: start.advanced(by: .milliseconds(90)))
        XCTAssertEqual(tracker.latest?.milliseconds, ["audioEngineStarted": 40, "speechReady": 70])
        var delivery = RecordingDeliveryTracker()
        XCTAssertFalse(delivery.isRunning)
        delivery.begin(cause: .systemBoundary)
        XCTAssertTrue(delivery.isRunning)
    }
    func testDeliveryTimingsStartAtTheFirstStopAndCloseOnceWithAnOutcome() throws {
        var tracker = RecordingDeliveryTracker()
        let stop = ContinuousClock.now
        tracker.mark(.captureStopped, at: stop)
        XCTAssertNil(tracker.latest, "nothing is recorded before a stop")
        tracker.begin(cause: .hotKeyRelease, at: stop)
        tracker.begin(cause: .streamEnded, at: stop.advanced(by: .milliseconds(5))) // a later stop keeps the first cause and clock
        tracker.mark(.captureStopped, at: stop.advanced(by: .milliseconds(4)))
        tracker.mark(.speechFinished, at: stop.advanced(by: .milliseconds(240)))
        tracker.mark(.speechFinished, at: stop.advanced(by: .milliseconds(900)))
        tracker.mark(.targetRechecked, at: stop.advanced(by: .milliseconds(-1)))
        tracker.mark(.delivered, at: stop.advanced(by: .milliseconds(262)))
        let record = try XCTUnwrap(tracker.finish(outcome: .inserted, audioSeconds: 6.66))
        XCTAssertEqual(record.stopCause, .hotKeyRelease)
        XCTAssertEqual(record.outcome, .inserted)
        XCTAssertEqual(record.audioSeconds, 7)
        XCTAssertEqual(record.milliseconds, ["captureStopped": 4, "speechFinished": 240, "delivered": 262])
        XCTAssertNil(tracker.finish(outcome: .failed, audioSeconds: 1), "a record closes once")
        XCTAssertNil(tracker.latest)
        tracker.begin(cause: .cancelButton)
        XCTAssertNil(try XCTUnwrap(tracker.finish(outcome: .canceled, audioSeconds: .nan)).audioSeconds)
    }
    func testTimingHistoryKeepsOnlyTheLatestThirtyDictations() {
        var history = RecordingTimingHistory()
        var tracker = RecordingDeliveryTracker()
        for index in 0..<35 {
            tracker.begin(cause: .togglePress)
            history.append(RecordingTimingRecord(startup: nil, delivery: tracker.finish(outcome: .practice, audioSeconds: Double(index))))
        }
        XCTAssertEqual(history.records.count, RecordingTimingHistory.capacity)
        XCTAssertEqual(history.records.first?.delivery?.audioSeconds, 5)
        XCTAssertEqual(history.records.last?.delivery?.audioSeconds, 34)
    }
    func testRecentTimingsExportOnlyClosedValuesAndUpdateChoiceIsReal() throws {
        var startup = RecordingStartupTracker()
        let start = ContinuousClock.now
        startup.begin(trigger: .tapShortcut, practice: false, at: start)
        startup.mark(.firstAudioObserved, at: start.advanced(by: .milliseconds(80)))
        var delivery = RecordingDeliveryTracker()
        delivery.begin(cause: .togglePress, at: start)
        delivery.mark(.delivered, at: start.advanced(by: .milliseconds(300)))
        let record = RecordingTimingRecord(startup: startup.latest, delivery: delivery.finish(outcome: .recovery, audioSeconds: 12.4))
        let report = DiagnosticsReport(appVersion: "test", macOSVersion: "test", architecture: "arm64",
            microphonePermission: "allowed", accessibilityPermission: true, shortcutRegistered: true,
            microphoneSelection: "system_default", modelInstalled: true, modelRevision: "test",
            lastModelCheck: "passed", lastErrorCode: "none", recentRecordingTimings: [record], automaticUpdateChecks: true)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.preview().utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), Self.reportKeys.union(["recentRecordingTimings"]))
        XCTAssertEqual(json["automaticUpdateChecks"] as? Bool, true)
        let recent = try XCTUnwrap(json["recentRecordingTimings"] as? [[String: Any]])
        XCTAssertEqual(recent.count, 1)
        XCTAssertEqual(Set(recent[0].keys), ["startup", "delivery"])
        let stop = try XCTUnwrap(recent[0]["delivery"] as? [String: Any])
        XCTAssertEqual(Set(stop.keys), ["stopCause", "outcome", "audioSeconds", "milliseconds"])
        XCTAssertEqual(stop["outcome"] as? String, "recovery")
        XCTAssertEqual(stop["audioSeconds"] as? Int, 12)
        XCTAssertEqual(stop["milliseconds"] as? [String: Int], ["delivered": 300])
    }
    func testShortcutRecognitionTimingIsSeparateFromAcceptedStart() {
        var tracker = RecordingStartupTracker()
        let start = ContinuousClock.now
        tracker.begin(trigger: .holdShortcut, practice: false, at: start, recognitionDelay: 0.354)
        tracker.mark(.firstAudioObserved, at: start.advanced(by: .milliseconds(120)))
        XCTAssertEqual(tracker.latest?.shortcutRecognitionMilliseconds, 354)
        XCTAssertEqual(tracker.latest?.milliseconds["firstAudioObserved"], 120)
        tracker.begin(trigger: .control, practice: true, recognitionDelay: 1)
        XCTAssertNil(tracker.latest?.shortcutRecognitionMilliseconds)
        tracker.begin(trigger: .tapShortcut, practice: false, recognitionDelay: -1)
        XCTAssertNil(tracker.latest?.shortcutRecognitionMilliseconds)
    }

    func testStartupExportContainsOnlyClosedTimingsAndNoClockOrIdentity() throws {
        var tracker = RecordingStartupTracker()
        let start = ContinuousClock.now
        tracker.begin(trigger: .control, practice: true, at: start)
        for (index, stage) in RecordingStartupStage.allCases.enumerated() {
            tracker.mark(stage, at: start.advanced(by: .milliseconds(100 * (index + 1))))
        }
        let report = DiagnosticsReport(appVersion: "test", macOSVersion: "test", architecture: "arm64",
            microphonePermission: "allowed", accessibilityPermission: true, shortcutRegistered: true,
            microphoneSelection: "selected_device_identity_omitted", modelInstalled: true, modelRevision: "test",
            lastModelCheck: "passed", lastErrorCode: "none", appBuild: "6", lastRecordingStartup: tracker.latest)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.preview().utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), Self.reportKeys.union(["lastRecordingStartup"]))
        XCTAssertEqual(json["appBuild"] as? String, "6")
        let startup = try XCTUnwrap(json["lastRecordingStartup"] as? [String: Any])
        XCTAssertEqual(Set(startup.keys), ["trigger", "practice", "milliseconds"])
        XCTAssertEqual(startup["trigger"] as? String, "control")
        XCTAssertEqual(startup["practice"] as? Bool, true)
        let timings = try XCTUnwrap(startup["milliseconds"] as? [String: Int])
        XCTAssertEqual(Set(timings.keys), Set(RecordingStartupStage.allCases.map(\.rawValue)))
        XCTAssertTrue(timings.values.allSatisfy { $0 >= 0 })
    }
    /// Every report has these; the last recording stop, startup and meeting appear only once they exist.
    static let reportKeys: Set<String> = ["schema", "appVersion", "appBuild", "macOSVersion", "architecture", "microphonePermission",
        "accessibilityPermission", "shortcutRegistered", "microphoneSelection", "modelInstalled", "modelRevision", "modelVerificationPolicy",
        "lastModelCheck", "lastErrorCode", "automaticUpdateChecks", "telemetry"]
    private func report(lastMeeting: MeetingDiagnostic?) -> DiagnosticsReport {
        DiagnosticsReport(appVersion: "test", macOSVersion: "test", architecture: "arm64", microphonePermission: "allowed",
            accessibilityPermission: true, shortcutRegistered: true, microphoneSelection: "system_default", modelInstalled: true,
            modelRevision: "test", lastModelCheck: "passed", lastErrorCode: "meeting_save_failed", lastMeeting: lastMeeting)
    }
    func testReportWithoutAMeetingHasNoMeetingField() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report(lastMeeting: nil).preview().utf8)) as? [String: Any])
        XCTAssertEqual(json["schema"] as? Int, 6)
        XCTAssertEqual(Set(json.keys), Self.reportKeys)
    }
    func testMeetingDiagnosticExportsOnlyClosedValues() throws {
        let meeting = MeetingDiagnostic(lastStretchEnd: .lockOrSleep, sources: .microphoneAndApp, youState: .off, othersState: .lost,
            startFailure: .computerAudioStalled, computerAudioSupported: true, remindersOn: false, lastSaveFailed: true)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report(lastMeeting: meeting).preview().utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), Self.reportKeys.union(["lastMeeting"]))
        XCTAssertEqual(json["lastErrorCode"] as? String, "meeting_save_failed")
        let exported = try XCTUnwrap(json["lastMeeting"] as? [String: Any])
        XCTAssertEqual(Set(exported.keys), ["lastStretchEnd", "sources", "youState", "othersState", "startFailure", "computerAudioSupported", "remindersOn", "lastSaveFailed"])
        let ends = Set(MeetingStretchEnd.allCases.map(\.rawValue))
        XCTAssertEqual(exported["lastStretchEnd"] as? String, "lock_or_sleep")
        XCTAssertEqual(exported["startFailure"] as? String, "computer_audio_stalled")
        XCTAssertTrue(ends.isSuperset(of: [exported["lastStretchEnd"], exported["startFailure"]].compactMap { $0 as? String }))
        XCTAssertEqual(exported["sources"] as? String, "microphone_and_app")
        XCTAssertEqual(exported["youState"] as? String, "off")
        XCTAssertEqual(exported["othersState"] as? String, "lost")
        for flag in ["computerAudioSupported", "remindersOn", "lastSaveFailed"] { XCTAssertNotNil(exported[flag] as? Bool, flag) }
    }
    func testMeetingDiagnosticLeavesOutAStartFailureThatNeverHappened() throws {
        let meeting = MeetingDiagnostic(lastStretchEnd: .finished, sources: .microphone, youState: .off, othersState: .off,
            computerAudioSupported: false, remindersOn: false, lastSaveFailed: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report(lastMeeting: meeting).preview().utf8)) as? [String: Any])
        let exported = try XCTUnwrap(json["lastMeeting"] as? [String: Any])
        XCTAssertEqual(Set(exported.keys), ["lastStretchEnd", "sources", "youState", "othersState", "computerAudioSupported", "remindersOn", "lastSaveFailed"])
        XCTAssertEqual(exported["sources"] as? String, "microphone")
        XCTAssertEqual(Set(MeetingDiagnostic.Sources.allCases.map(\.rawValue)), ["microphone", "microphone_and_app"])
    }
    func testUnchangedRunningInputSurvivesConfigurationNotification() {
        let unchanged = AudioConfigurationObservation(engineRunning: true, deviceUnchanged: true,
            deviceAvailable: true, inputFormatUnchanged: true, tapFormatUnchanged: true)
        XCTAssertFalse(unchanged.requiresStop)
    }
    func testConfigurationChangesAndUnknownDeviceFailClosed() {
        // Each independent loss must stop capture, even when every other property still matches.
        for failingProperty in 0..<5 {
            let change = AudioConfigurationObservation(engineRunning: failingProperty != 0,
                deviceUnchanged: failingProperty != 1, deviceAvailable: failingProperty != 2,
                inputFormatUnchanged: failingProperty != 3, tapFormatUnchanged: failingProperty != 4)
            XCTAssertTrue(change.requiresStop, "Property \(failingProperty) must stop recording")
        }
    }
    func testDictationCaptureLimitsStayFiveMinutesAndTwentySecondBacklog() {
        XCTAssertEqual(CaptureLimits.dictation, CaptureLimits(totalSeconds: 300, backlogSeconds: 20))
        XCTAssertEqual(CaptureLimits.dictation.ringCapacity(sampleRate: 48_000), 960_000)
        XCTAssertEqual(CaptureLimits.dictation.sampleLimit(sampleRate: 48_000), 14_400_000)
    }

    func testMeetingStretchLimitsAreThreeHoursWithTheProvenBacklog() {
        XCTAssertEqual(CaptureLimits.meeting, CaptureLimits(totalSeconds: 3 * 3600, backlogSeconds: 20))
        XCTAssertEqual(CaptureLimits.meeting.ringCapacity(sampleRate: 48_000), 960_000)
        XCTAssertEqual(CaptureLimits.meeting.sampleLimit(sampleRate: 48_000), 518_400_000)
    }
}
