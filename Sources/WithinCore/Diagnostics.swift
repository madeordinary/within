import Foundation

public struct ShortcutChordState: Encodable, Equatable {
    public let controlHeld: Bool
    public let shiftHeld: Bool
    public let triggerHeld: Bool
    public var isHeld: Bool { controlHeld && shiftHeld && triggerHeld }
    public init(controlHeld: Bool, shiftHeld: Bool, triggerHeld: Bool) {
        self.controlHeld = controlHeld; self.shiftHeld = shiftHeld; self.triggerHeld = triggerHeld
    }
}

public enum RecordingStopCause: String, Encodable {
    case hotKeyRelease = "hot_key_release"
    case holdWatchdog = "hold_watchdog"
    case togglePress = "toggle_press"
    case shortcutInterrupted = "shortcut_interrupted"
    case stopButton = "stop_button"
    case cancelButton = "cancel_button"
    case escape, shutdown
    case inputChanged = "input_changed"
    case noAudio = "no_audio"
    case audioStalled = "audio_stalled"
    case secureInput = "secure_input"
    case microphonePermission = "microphone_permission"
    case durationLimit = "duration_limit"
    case bufferOverflow = "buffer_overflow"
    case streamEnded = "stream_ended"
    case pipelineError = "pipeline_error"
    case systemBoundary = "system_boundary"
}

/// Compare the active input with the capture's starting configuration without exporting identities.
public struct AudioConfigurationObservation: Encodable {
    public let engineRunning: Bool
    public let deviceUnchanged: Bool
    public let deviceAvailable: Bool
    public let inputFormatUnchanged: Bool
    public let tapFormatUnchanged: Bool
    public var requiresStop: Bool {
        !(engineRunning && deviceUnchanged && deviceAvailable && inputFormatUnchanged && tapFormatUnchanged)
    }
    public init(engineRunning: Bool, deviceUnchanged: Bool, deviceAvailable: Bool,
                inputFormatUnchanged: Bool, tapFormatUnchanged: Bool) {
        self.engineRunning = engineRunning; self.deviceUnchanged = deviceUnchanged
        self.deviceAvailable = deviceAvailable; self.inputFormatUnchanged = inputFormatUnchanged
        self.tapFormatUnchanged = tapFormatUnchanged
    }
}

/// One in-memory observation per session. No key history, text, audio, or identities.
public struct RecordingStopDiagnostic: Encodable {
    public let cause: RecordingStopCause
    public let phase: String
    public let hardwareChord: ShortcutChordState
    public let sessionChord: ShortcutChordState
    public let eventListeningAllowed: Bool
    public let audioConfiguration: AudioConfigurationObservation?
    public init(cause: RecordingStopCause, phase: DictationPhase, hardwareChord: ShortcutChordState,
                sessionChord: ShortcutChordState, eventListeningAllowed: Bool,
                audioConfiguration: AudioConfigurationObservation? = nil) {
        self.cause = cause; self.phase = phase.rawValue; self.hardwareChord = hardwareChord
        self.sessionChord = sessionChord; self.eventListeningAllowed = eventListeningAllowed
        self.audioConfiguration = audioConfiguration
    }
}

public struct RecordingStopTracker {
    public private(set) var lastStop: RecordingStopDiagnostic?
    public init() {}
    public mutating func begin() { lastStop = nil }
    public mutating func record(_ observation: RecordingStopDiagnostic) {
        // Cleanup and delayed events must not replace the trigger that stopped capture.
        if lastStop == nil { lastStop = observation }
    }
}

public enum RecordingStartupTrigger: String, Encodable {
    case control, holdShortcut = "hold_shortcut", tapShortcut = "tap_shortcut"
}

public enum RecordingStartupStage: String, CaseIterable {
    case permissionsReady, targetCaptured, feedbackPresented, modelReady, speechReady, targetRechecked
    case audioEngineCreated, audioInputReady, audioDeviceSelected, audioTapInstalled, audioEnginePrepared, audioEngineStarted
    case recordingPublished, firstAudioObserved
}

/// Cumulative milliseconds from an accepted start action, not wall-clock times.
/// Shortcut recognition, including the hold guard, is measured separately.
public struct RecordingStartupDiagnostic: Encodable {
    public let trigger: RecordingStartupTrigger
    public let practice: Bool
    public let shortcutRecognitionMilliseconds: Int?
    public fileprivate(set) var milliseconds: [String: Int] = [:]
}

public struct RecordingStartupTracker {
    private var started: ContinuousClock.Instant?
    /// Capture starts before the per-utterance decoder, so decoder readiness may follow the first audio.
    private var afterFirstAudio = false
    public private(set) var latest: RecordingStartupDiagnostic?
    public init() {}
    public mutating func begin(trigger: RecordingStartupTrigger, practice: Bool, at time: ContinuousClock.Instant = .now,
                               recognitionDelay: TimeInterval? = nil) {
        started = time; afterFirstAudio = false
        var recognition: Int?
        if trigger != .control, let seconds = recognitionDelay, seconds.isFinite, seconds >= 0 {
            recognition = Int(exactly: (seconds * 1000).rounded())
        }
        latest = RecordingStartupDiagnostic(trigger: trigger, practice: practice, shortcutRecognitionMilliseconds: recognition)
    }
    public mutating func mark(_ stage: RecordingStartupStage, at time: ContinuousClock.Instant = .now) {
        guard let started, time >= started, latest?.milliseconds[stage.rawValue] == nil else { return }
        // After the first audio only decoder readiness can still arrive; audio-path stages are frozen.
        guard !afterFirstAudio || stage == .speechReady else { return }
        guard let milliseconds = elapsedMilliseconds(from: started, to: time) else { return }
        latest?.milliseconds[stage.rawValue] = milliseconds
        if stage == .firstAudioObserved { afterFirstAudio = true }
        if afterFirstAudio, latest?.milliseconds[RecordingStartupStage.speechReady.rawValue] != nil { finish() }
    }
    public mutating func finish() { started = nil; afterFirstAudio = false }
    /// The recording stopped: audio-path stages are frozen, but a still-current decoder may report readiness.
    public mutating func recordingStopped() {
        guard started != nil else { return }
        if latest?.milliseconds[RecordingStartupStage.speechReady.rawValue] != nil { finish() } else { afterFirstAudio = true }
    }
}

func elapsedMilliseconds(from start: ContinuousClock.Instant, to time: ContinuousClock.Instant) -> Int? {
    let elapsed = start.duration(to: time).components
    let milliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
    guard milliseconds.isFinite, milliseconds >= 0, milliseconds < Double(Int.max) else { return nil }
    return Int(milliseconds.rounded())
}

/// Stages after a dictation stops, as cumulative milliseconds from the stop request.
public enum RecordingDeliveryStage: String, CaseIterable {
    case captureStopped, speechFinished, targetRechecked, delivered
}

public enum RecordingDeliveryOutcome: String, Encodable {
    case inserted, pasted, recovery, practice
    case noSpeech = "no_speech"
    case canceled, failed
}

/// The stop side of one dictation: closed values only. `audioSeconds` is the captured length rounded to whole
/// seconds; no words, wall-clock times, devices or destinations.
public struct RecordingDeliveryDiagnostic: Encodable {
    public let stopCause: RecordingStopCause
    public fileprivate(set) var outcome: RecordingDeliveryOutcome?
    public fileprivate(set) var audioSeconds: Int?
    public fileprivate(set) var milliseconds: [String: Int] = [:]
}

public struct RecordingDeliveryTracker {
    private var started: ContinuousClock.Instant?
    public private(set) var latest: RecordingDeliveryDiagnostic?
    public var isRunning: Bool { started != nil }
    public init() {}
    /// Starts at the first stop request of a session; later requests in the same session are ignored.
    public mutating func begin(cause: RecordingStopCause, at time: ContinuousClock.Instant = .now) {
        guard started == nil else { return }
        started = time; latest = RecordingDeliveryDiagnostic(stopCause: cause)
    }
    public mutating func mark(_ stage: RecordingDeliveryStage, at time: ContinuousClock.Instant = .now) {
        guard let started, time >= started, latest?.milliseconds[stage.rawValue] == nil,
              let milliseconds = elapsedMilliseconds(from: started, to: time) else { return }
        latest?.milliseconds[stage.rawValue] = milliseconds
    }
    /// Closes the record. Returns it once, then the tracker is ready for the next session.
    public mutating func finish(outcome: RecordingDeliveryOutcome, audioSeconds: Double?) -> RecordingDeliveryDiagnostic? {
        guard started != nil, var record = latest else { return nil }
        record.outcome = outcome
        if let audioSeconds, audioSeconds.isFinite, audioSeconds >= 0, audioSeconds < 86_400 { record.audioSeconds = Int(audioSeconds.rounded()) }
        started = nil; latest = nil
        return record
    }
    public mutating func reset() { started = nil; latest = nil }
}

/// One dictation's startup and stop-side timings.
public struct RecordingTimingRecord: Encodable {
    public let startup: RecordingStartupDiagnostic?
    public let delivery: RecordingDeliveryDiagnostic?
    public init(startup: RecordingStartupDiagnostic?, delivery: RecordingDeliveryDiagnostic?) {
        self.startup = startup; self.delivery = delivery
    }
}

/// The most recent dictations' timings, in memory for this run only (quitting clears them), newest last.
public struct RecordingTimingHistory {
    public static let capacity = 30
    public private(set) var records: [RecordingTimingRecord] = []
    public init() {}
    public mutating func append(_ record: RecordingTimingRecord) {
        records.append(record)
        if records.count > Self.capacity { records.removeFirst(records.count - Self.capacity) }
    }
}

/// The last meeting in this run, as closed values only: no title, words, notes, app name, counts, durations,
/// times or device identities. `lastErrorCode` uses `meeting_start_failed`, `meeting_capture_or_inference`
/// and `meeting_save_failed` for meetings.
public struct MeetingDiagnostic: Encodable, Equatable {
    public enum Sources: String, Encodable, CaseIterable { case microphone, microphoneAndApp = "microphone_and_app" }
    public let lastStretchEnd: MeetingStretchEnd
    public let sources: Sources
    public let youState: MeetingSourceState
    public let othersState: MeetingSourceState
    public let startFailure: MeetingStretchEnd?
    /// macOS 14.2 or later, where an app's sound can be included.
    public let computerAudioSupported: Bool
    public let remindersOn: Bool
    public let lastSaveFailed: Bool
    public init(lastStretchEnd: MeetingStretchEnd, sources: Sources, youState: MeetingSourceState, othersState: MeetingSourceState,
                startFailure: MeetingStretchEnd? = nil, computerAudioSupported: Bool, remindersOn: Bool, lastSaveFailed: Bool) {
        self.lastStretchEnd = lastStretchEnd; self.sources = sources; self.youState = youState; self.othersState = othersState
        self.startFailure = startFailure; self.computerAudioSupported = computerAudioSupported
        self.remindersOn = remindersOn; self.lastSaveFailed = lastSaveFailed
    }
}

/// Closed schema: callers supply categories, never exception descriptions,
/// device names, paths, destination identities, audio, or transcript text.
public struct DiagnosticsReport: Encodable {
    public let schema = 6
    public let appVersion: String
    public let appBuild: String
    public let macOSVersion: String
    public let architecture: String
    public let microphonePermission: String
    public let accessibilityPermission: Bool
    public let shortcutRegistered: Bool
    public let microphoneSelection: String
    public let modelInstalled: Bool
    public let modelRevision: String
    public let modelVerificationPolicy = "Full pinned SHA-256 at load, on metadata changes, and every 5 minutes while idle; metadata checked each session; expired checks run before capture"
    public let lastModelCheck: String
    public let lastErrorCode: String
    public let lastRecordingStop: RecordingStopDiagnostic?
    public let lastRecordingStartup: RecordingStartupDiagnostic?
    public let lastMeeting: MeetingDiagnostic?
    /// Up to the last 30 dictations in this run; omitted when empty.
    public let recentRecordingTimings: [RecordingTimingRecord]?
    public let automaticUpdateChecks: Bool
    public let telemetry = false

    public init(appVersion: String, macOSVersion: String, architecture: String, microphonePermission: String,
                accessibilityPermission: Bool, shortcutRegistered: Bool, microphoneSelection: String,
                modelInstalled: Bool, modelRevision: String, lastModelCheck: String, lastErrorCode: String,
                lastRecordingStop: RecordingStopDiagnostic? = nil,
                appBuild: String = "development", lastRecordingStartup: RecordingStartupDiagnostic? = nil,
                lastMeeting: MeetingDiagnostic? = nil, recentRecordingTimings: [RecordingTimingRecord] = [],
                automaticUpdateChecks: Bool = false) {
        self.appVersion = appVersion; self.macOSVersion = macOSVersion; self.architecture = architecture
        self.appBuild = appBuild
        self.microphonePermission = microphonePermission; self.accessibilityPermission = accessibilityPermission
        self.shortcutRegistered = shortcutRegistered; self.microphoneSelection = microphoneSelection
        self.modelInstalled = modelInstalled; self.modelRevision = modelRevision
        self.lastModelCheck = lastModelCheck; self.lastErrorCode = lastErrorCode
        self.lastRecordingStop = lastRecordingStop
        self.lastRecordingStartup = lastRecordingStartup
        self.lastMeeting = lastMeeting
        self.recentRecordingTimings = recentRecordingTimings.isEmpty ? nil : recentRecordingTimings
        self.automaticUpdateChecks = automaticUpdateChecks
    }
    public func preview() -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) else { return "Diagnostics unavailable" }
        return text
    }
}
