import AppKit
import AVFoundation
import Combine
import Carbon
import ServiceManagement
import WithinCore

/// Isolated high-frequency (20 Hz) audio level and elapsed-time publisher so metering never forces
/// the entire main window (Home, History, Notes, Settings) to re-evaluate on every audio tick.
@MainActor
final class RecordingMeter: ObservableObject {
    @Published var level: Float = 0
    @Published var elapsed: Double = 0
    @Published var micTestLevel: Float = 0
}

@MainActor
final class AppModel: ObservableObject {
    let meter = RecordingMeter()
    @Published private(set) var session = SessionState()
    @Published private(set) var modelInstalled = false
    @Published private(set) var modelVerified = false
    @Published private(set) var modelBusy = false
    @Published private(set) var modelDownloading = false
    @Published private(set) var hasPartialModelDownload = false
    @Published private(set) var downloadProgress: Double = 0
    @Published private(set) var modelMessage = "Checking local model…"
    @Published private(set) var message = ""
    @Published private(set) var audioFlowing = false
    var level: Float {
        get { meter.level }
        set { meter.level = newValue }
    }
    var elapsed: Double {
        get { meter.elapsed }
        set { meter.elapsed = newValue }
    }
    @Published private(set) var workerBusy = false
    @Published private(set) var microphoneAllowed = false
    @Published private(set) var accessibilityAllowed = false
    @Published private(set) var shortcutAvailable = false
    @Published private(set) var devices: [MicrophoneDevice] = []
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginMessage = ""
    @Published var settingsSection = "General"
    @Published private(set) var setupComplete: Bool
    @Published var soundsEnabled: Bool { didSet { guard !previewMode else { return }; UserDefaults.standard.set(soundsEnabled, forKey: "soundsEnabled") } }
    /// Clean up my words: off unless chosen. Deletes fillers, stutters and words taken back, on this Mac, by fixed rules.
    @Published var cleanupEnabled: Bool { didSet { guard !previewMode else { return }; UserDefaults.standard.set(cleanupEnabled, forKey: "cleanupEnabled") } }
    /// Opt-in: silence this Mac's output while dictating; never during a call. Off by default.
    @Published var muteOutputWhileDictating: Bool { didSet { guard !previewMode else { return }; UserDefaults.standard.set(muteOutputWhileDictating, forKey: "muteOutputWhileDictating") } }
    private var lastErrorCode = "none"
    private var lastModelCheck = "not_checked"
    private let readinessWaitMessage = "Local speech is busy. Try again when it’s ready."
    private var stopDiagnostics = RecordingStopTracker()
    private var startupDiagnostics = RecordingStartupTracker()
    private var deliveryDiagnostics = RecordingDeliveryTracker()
    /// Content-free timings for the last 30 dictations, kept only in memory for this run.
    private var recordingTimings = RecordingTimingHistory()
    /// Any edit that didn't come from a dictation ends Use original transcription, even one that retypes the same words.
    @Published var practiceText = "" { didSet { if practiceText != oldValue, !appendingPractice { practiceChange?.restorable = false } } }
    @Published private(set) var practiceChange: PracticeChange?
    private var appendingPractice = false
    @Published private(set) var isPracticeSession = false
    /// "Paste when Within can't type directly". Stored under a new key from build 30: the old `compatibilityPaste`
    /// consent covered a narrower paste, so it doesn't carry over.
    @Published var compatibilityPaste: Bool { didSet { guard !previewMode else { return }; UserDefaults.standard.set(compatibilityPaste, forKey: Self.pasteFallbackKey) } }
    static let pasteFallbackKey = "pasteFallback"
    @Published var mode: ActivationMode { didSet { guard !previewMode else { return }; UserDefaults.standard.set(mode.rawValue, forKey: "activationMode") } }
    /// Insert Last Dictation on Control–Command–V. Off by default: a global shortcut takes that key from every app.
    @Published private(set) var insertLastShortcutEnabled = false
    @Published private(set) var insertLastShortcutMessage = ""
    /// Whether ⌃⌘V is actually registered, for the menu bar's reminder.
    @Published private(set) var insertLastShortcutActive = false
    private var layoutObserver: NSObjectProtocol?
    @Published private(set) var dictationShortcut: DictationShortcut
    @Published private(set) var editingShortcut = false
    @Published private(set) var shortcutMessage = ""
    @Published var microphoneUID: String { didSet {
        guard !previewMode else { return }
        if microphoneUID != oldValue { capture.preventReuse() }
        UserDefaults.standard.set(microphoneUID, forKey: "microphoneUID")
        if microphoneChannel >= activeInputChannelCount { microphoneChannel = 0 }
    } }
    /// Where the floating recording pill sits. Top avoids chat composers; dragging switches to custom.
    enum PillPlacement: String, CaseIterable { case top, bottom, custom }
    @Published var pillPlacement: PillPlacement { didSet {
        guard !previewMode else { return }
        UserDefaults.standard.set(pillPlacement.rawValue, forKey: "pillPlacement")
        notify()
    } }
    private(set) var pillCustomFraction: CGPoint?
    func rememberPillPosition(_ origin: NSPoint, in visibleFrame: NSRect) {
        guard !previewMode, visibleFrame.width > PillView.width, visibleFrame.height > PillView.height else { return }
        let fx = min(1, max(0, (origin.x - visibleFrame.minX) / (visibleFrame.width - PillView.width)))
        let fy = min(1, max(0, (origin.y - visibleFrame.minY) / (visibleFrame.height - PillView.height)))
        pillCustomFraction = CGPoint(x: fx, y: fy)
        UserDefaults.standard.set(Double(fx), forKey: "pillCustomX")
        UserDefaults.standard.set(Double(fy), forKey: "pillCustomY")
        if pillPlacement != .custom { pillPlacement = .custom }
    }
    func resetPillPosition(to placement: PillPlacement = .top) {
        pillCustomFraction = nil
        if !previewMode {
            UserDefaults.standard.removeObject(forKey: "pillCustomX")
            UserDefaults.standard.removeObject(forKey: "pillCustomY")
        }
        pillPlacement = placement
    }
    /// Explicit, user-triggered microphone level check (zero transcription, zero disk writes, auto-stops in 15 s).
    @Published private(set) var isTestingMicrophone = false
    private var micTestOwnsCapture = false
    private(set) var isQuitting = false
    private(set) var deliveryInFlight = false
    private var afterDelivery: [() -> Void] = []
    var micTestLevel: Float {
        get { meter.micTestLevel }
        set { meter.micTestLevel = newValue }
    }
    @Published private(set) var micTestMessage = ""
    private var micTestTask: Task<Void, Never>?
    private var promptedAccessibilityOnce = false
    /// Selected 0-based input channel for multichannel audio interfaces (default 0 = Channel 1).
    @Published var microphoneChannel: Int { didSet {
        guard !previewMode else { return }
        if microphoneChannel != oldValue { capture.preventReuse() }
        UserDefaults.standard.set(microphoneChannel, forKey: "microphoneChannel")
    } }
    /// True during recording when audio is flowing but has remained near silence for >3 seconds.
    @Published private(set) var inputVeryQuiet = false
    /// Resolved current system-default input device (real name, channels, Bluetooth status).
    @Published private(set) var defaultInputDevice: MicrophoneDevice?
    @Published private(set) var recoveryReason: RecoveryReason?
    @Published private(set) var recoveryDetail = ""
    @Published private(set) var returning = false
    /// Optional local dictation history. `nil` retention means the user has not chosen; nothing is saved.
    @Published private(set) var history: [HistoryEntry] = []
    @Published private(set) var historyRetention: HistoryRetention?
    @Published private(set) var historyMessage = ""
    /// Voice notes: saved text documents. Audio is never stored.
    @Published private(set) var notes: [Note] = []
    @Published var selectedNoteID: UUID?
    @Published private(set) var recordingNoteID: UUID?
    @Published private(set) var liveConfirmed = ""
    @Published private(set) var liveVolatile = ""
    @Published private(set) var notesMessage = ""
    /// A 7-day history saved by an earlier setup that may not have been a choice; asked once on Home and the History page.
    @Published private(set) var historyNeedsReconfirmation = false
    /// Notes whose latest write failed. The words stay in memory until a save succeeds.
    @Published private(set) var unsavedNoteIDs: Set<UUID> = []
    static let noteSaveFailure = "This note couldn’t be saved on this Mac."
    var recordingNoteUnsaved: Bool { recordingNoteID.map(unsavedNoteIDs.contains) ?? false }
    /// Personal dictionary, behind the hidden developer default `showPersonalDictionary`. Off: no file is read and nothing changes words.
    @Published private(set) var showsPersonalDictionary: Bool
    @Published private(set) var dictionary = PersonalDictionary()
    @Published private(set) var dictionaryState = DictionaryState.missing
    @Published private(set) var dictionaryIssues: [UUID: [DictionaryIssue]] = [:]
    @Published private(set) var dictionaryHasSetAside = false
    @Published private(set) var dictionaryMessage = ""
    private(set) var dictionaryMatcher = DictionaryMatcher.empty
    /// In memory only: the original transcription after your spellings left Within.
    @Published private(set) var lastDictationChange: LastDictationChange?
    @Published private(set) var lastChangeCopyFailed = false
    /// The 5-minute limit passed while the row had keyboard or VoiceOver focus: the words are gone, the row stays until focus leaves.
    @Published private(set) var lastChangeExpiredWhileFocused = false
    /// Set by the menu bar item; the Dictation row takes focus and resets it.
    @Published var lastChangeFocusRequested = false
    var lastChangeRowHasFocus = false
    private var lastChangeExpiry: Task<Void, Never>?
    /// Meetings, behind the hidden developer default `showMeetingsSpace`, read once at launch. Off: an inert
    /// controller, no store and no Meetings space; only its own Start, Continue and Resume ever start capture.
    @Published private(set) var showsMeetingsSpace: Bool
    /// Views observe it directly; a nested object doesn't republish through this one.
    private(set) var meetings = MeetingController(preview: true)
    /// Meeting files in `Meetings.noindex`, kept by upkeep whatever the default says.
    @Published private(set) var savedMeetingCount = 0
    /// That folder exists but couldn't be listed, so the count can't be trusted.
    @Published private(set) var meetingsUnlistable = false
    @Published private(set) var meetingsMessage = ""
    /// The stored `meetingRetention`; unset keeps meetings until deleted. Written only by a choice in Settings → Meetings.
    @Published private(set) var meetingRetention: DocumentRetention
    /// The stored `meetingBackups`: meetings stay out of Time Machine unless the user turns this on (absent is off).
    /// Applied to the folder at every launch, whatever the developer default says.
    @Published private(set) var meetingBackups: Bool
    /// The switch was on before it was turned off, so Time Machine may still hold copies. Only the switch writes
    /// `meetingBackups`, and its first write is `true`, so a stored `false` means exactly this.
    @Published private(set) var meetingBackupsWereIncluded: Bool
    /// Why the backup choice couldn't be applied to the meetings folder; empty once it was.
    @Published private(set) var meetingBackupMessage = ""
    private var meetingBackupApply: Task<Void, Never>?
    /// A quit, logout, restart or shutdown saving the meeting; one at a time.
    private var meetingQuit: Task<Bool, Never>?
    /// Where the Meetings space is. An open meeting is always shown, whatever this says.
    @Published var meetingsRoute = MeetingsRoute.library
    /// Saved meetings for the library, newest first: read only while the space is visible, synthetic in previews.
    @Published private(set) var meetingLibrary: [Meeting] = []
    @Published private(set) var meetingLibraryUnreadable = 0
    /// Recovered at launch and not yet opened in this run: the sidebar's "to review".
    @Published private(set) var meetingsToReview: Set<UUID> = []
    /// Recovered-meeting banners closed in this run.
    @Published private(set) var closedRecoveryNotices: Set<UUID> = []
    /// The shown meeting reads as originally transcribed instead of in your spellings; reset for each meeting.
    @Published private(set) var showingOriginalTranscription = false
    /// Include Zoom's sound in the next start; off at every launch, and remembered only for this run.
    @Published var includeZoomSound = false { didSet { if includeZoomSound { zoomSoundEverIncluded = true } } }
    /// Why the last new meeting didn't start, shown in setup until it is left.
    @Published private(set) var meetingSetupFailure: String?
    /// Where focus goes next in the Meetings space; the view that can take it clears it.
    @Published var meetingsFocusRequest: MeetingsFocus?
    /// Including an app's sound needs macOS 14.2; a preview can say otherwise to show the microphone-only setup.
    @Published private(set) var meetingAppSoundSupported = AppModel.appSoundAvailable
    /// The stored `meetingReminders`; unset is off. Written only by Settings → Meetings' switch.
    @Published private(set) var meetingReminders: Bool
    /// Opt-in reminders: the only reader of which apps use a microphone, and only while they are on and the space is
    /// visible. A preview's has no reader. Views observe it directly.
    private(set) var meetingWatcher = MeetingWatcher(read: nil)
    private var meetingWatcherObserver: AnyCancellable?
    /// Zoom's sound was turned on at least once in this run, in setup or by the reminder's first-time choice. In memory
    /// only, like the switch: until then the reminder explains it first and starts with the microphone alone.
    @Published private(set) var zoomSoundEverIncluded = false
    /// The shown reminder's sources; its link changes this start only.
    @Published private(set) var reminderIncludesZoomSound = false
    /// The reminder's first-time explanation is showing, after Start notes.
    @Published private(set) var reminderExplaining = false
    /// The menu path's sheet over Within's window; it closes whenever its reminder does.
    @Published private(set) var meetingStartSheet = false
    /// The dictation shortcut was refused during a meeting a moment ago; the capsule says so for a few seconds.
    @Published private(set) var meetingDictationRefused = false
    private var dictationRefusalReset: Task<Void, Never>?
    /// The acknowledgment epoch a start from the reminder began in, until that meeting closes.
    private var reminderStartEpoch: Int?
    /// Bumped by each quit that starts saving the meeting, so a start the reminder asked for before it never happens after.
    private var meetingQuitRequests = 0
    /// Each saved turn in your spellings, kept while its text and the dictionary stay the same.
    let meetingSpellings = MeetingSpellingCache()
    /// Bumped whenever the matcher may have changed.
    private(set) var dictionaryRevision = 0
    private var meetingsDeleted: Set<UUID> = []
    private var meetingShownID: UUID?
    /// Update checks: `nil` means not chosen, which behaves as off. Nothing installs itself.
    @Published private(set) var automaticUpdateChecks: Bool?
    @Published private(set) var updateResult: UpdateCheckResult?
    @Published private(set) var checkingForUpdates = false
    private var updateInstaller: UpdateInstaller?
    var readyToInstallUpdate: Bool {
        phase == .ready && heldWords.isEmpty && !workerBusy && !modelBusy && !editingShortcut && !insertingLast && !meetings.isOpen && !meetingNeedsSaveToQuit
            && unsavedNoteIDs.isEmpty && noteSaveTasks.isEmpty && !historyUnsaved && !historyDeletionPending
    }

    let manifest: ModelManifest
    let store: ModelStore
    private let persistPreferences: Bool
    private let speech = LocalSpeech()
    private let capture = CaptureEngine()
    private lazy var shortcut = ShortcutManager()
    private var gesture = ShortcutGesture()
    private var shortcutActivationID: UUID?
    private var shortcutDownAt: TimeInterval?
    private var shortcutRegistrationPending = false
    private var target: AccessibilityTarget?
    private var initialBlock: RecoveryReason? { didSet { updateTypingHint() } }
    /// A Chromium-based app builds its accessibility tree only after Within asks, so its text field can appear a
    /// moment after dictation starts. Capture is retried while that same app stays in front, until the deadline.
    private var pendingCapture: PendingCapture? {
        didSet { updateTypingHint(); if pendingCapture == nil { stopInputWatch() } }
    }
    /// With the paste fallback on and no usable field at the start: the app and window in front, which get a paste if
    /// they're still in front when the words are ready.
    private var pasteWithoutField: CompatibilityPaste.Destination? { didSet { updateTypingHint() } }
    /// Another app came to the front since that plan was made; switching back doesn't undo it.
    private var pasteWithoutFieldLeft = false
    /// The paste setting as it was when this dictation started; a change mid-dictation applies to the next one.
    private var sessionPasteFallback = false
    /// Whether a paste would have gone into this dictation's destination with the setting on, whatever it is.
    private var pasteWouldHelp = false
    /// The words in review got there where a paste would have gone, so the review page offers the setting.
    private var recoverySuggestsPaste = false
    /// Command-V has gone and the clipboard isn't back yet: Escape and Cancel can't take the paste back, so they're off,
    /// and a lock lets the dictation finish rather than interrupting it.
    @Published private(set) var pasteSending = false
    /// A direct write or chunked typing delivery has begun: Escape and Cancel can no longer claim nothing was typed.
    @Published private(set) var typingSending = false
    var deliveryIrreversible: Bool { pasteSending || typingSending }
    /// Insert Last Dictation's paste with no field: its app, and whether another app came to the front since.
    private var insertLastPasteApp: pid_t?
    private var insertLastPasteLeft = false
    private struct PendingCapture {
        let app: NSRunningApplication
        /// The app's focused window at the start: a field found later must be in it.
        let window: AXUIElement
        let deadline: ContinuousClock.Instant
    }
    /// A click in another app, or a key that can move focus, ends the wait, so a field reached meanwhile is never adopted.
    private var inputWatch: Any?
    /// A qualifying click or key happened since the shortcut, so no field found later may be adopted.
    private var focusMayHaveMoved = false
    /// The app that was in front when no field could be used, for the recovery explanation.
    private var blockedAppName: String?
    private var nextCaptureAttempt = ContinuousClock.now
    /// Shown in the recording pill once Within knows it won't type into the app in front.
    @Published private(set) var typingHint: String?
    private var forcedRecovery: String?
    /// The recording stopped on its own before the person stopped it: a stall, an input change, the limit or an overflow.
    private var stoppedEarly = false
    private var trial = InsertionTrial()
    /// Within's own last insertion, in memory only: which field, the last character Within wrote, and the field's length
    /// and caret right after. A second dictation into that field, untouched since, gets a space. Never the field's text.
    private var lastInsertion: (pid: pid_t, element: AXUIElement, memory: InsertionMemory)?
    /// Words that were waiting for review when another dictation started. In memory only, like pending words: they stay
    /// until Copy, Discard or quit, and no dictation replaces them.
    @Published private(set) var heldWords: [HeldWords] = []
    struct HeldWords: Identifiable, Equatable {
        let id = UUID()
        /// The version in use; `alternate` is the other one when the dictionary changed the words, as for pending words.
        var text: String
        var alternate: String?
        var showingOriginal: Bool
        let changes: [DictionaryChange]
        let sessionID: UUID
        /// The app the words were meant for, shown on the item; nil when there was none.
        let appName: String?
        /// Shown on the item when the words may already be in the field, so Copy doesn't duplicate them unnoticed.
        let caution: String?
        let practice: Bool
        let date: Date
        /// The original transcription, only while your spellings are the version in use.
        var original: String? { showingOriginal ? nil : alternate }
    }
    static let heldWordsLimit = 10
    /// The app pending words were meant for: the captured field's app, or the app in front when no field was found.
    @Published private(set) var recoveryAppName: String?
    /// The last History write failed, so what's in memory may not be on disk.
    private(set) var historyUnsaved = false
    /// An existing history file couldn't be read; Within refuses to overwrite it until retried or explicitly set aside.
    @Published private(set) var historyUnreadable = false
    /// Unreadable history copies set aside in the History folder so users can inspect or remove them explicitly.
    @Published private(set) var historySetAsideCount = 0
    /// History was turned off, but removing the previously saved history file failed and still needs a retry.
    @Published private(set) var historyDeletionPending = false
    /// Notes with a pending debounced edit write not yet flushed to disk.
    @Published private(set) var savingNoteIDs: Set<UUID> = []
    /// An output device Within muted couldn't be unmuted yet (e.g. temporarily disconnected); Settings offers a retry.
    @Published private(set) var outputMuteRestorePending = false
    private var outputMutedForSession = false
    private var noteCheckpointed = false
    /// A failed Copy of earlier words, shown on the review page.
    @Published private(set) var heldMessage = ""
    private var worker: Task<Void, Never>?
    private var modelTask: Task<Void, Never>?
    private var pulse: Task<Void, Never>?
    private var unloadAfterSession = false
    private var unloading = false
    private var unlockWarmup: Task<Void, Never>?
    private var memoryWarningUnloadTask: Task<Void, Never>?
    private var trailingStopTask: Task<Void, Never>?
    private var underMemoryPressure = false
    private var meetingsBase: URL?
    private var meetingObservers: [AnyCancellable] = []
    private var meetingWasOpen = false
    private var meetingFailureSeen: MeetingStretchEnd?
    private var meetingEndSeen: MeetingStretchEnd?
    private var meetingSaveFailedSeen = false
    /// A lock, sleep or user switch reached a capturing meeting, and whether it was still starting; announced after
    /// unlock or wake, not while the screen locks.
    private var boundaryPause: (reason: MeetingStretchEnd, starting: Bool)?
    private var recoveryActionEpoch = 0
    private var observers: [NSObjectProtocol] = []
    private var clockObserver: NSObjectProtocol?
    private var memoryPressure: DispatchSourceMemoryPressure?
    private var pasteChosenForSession = false
    private var fromHoldShortcut = false
    private let previewMode: Bool
    /// Synthetic previews and native checks: nothing may touch real preferences or files.
    var isPreview: Bool { previewMode }
    private var historyStore: HistoryStore?
    private var historyTimer: Timer?
    private var notesStore: NotesStore?
    private(set) var dictionaryStore: DictionaryStore?
    private var pendingNoteGap: String?
    private var noteSaveTasks: [UUID: Task<Void, Never>] = [:]
    private var updateTimer: Timer?
    private var lastNoteCheckpoint = ContinuousClock.now
    var stateChanged: (() -> Void)?
    var showMain: (() -> Void)?
    var showSettings: (() -> Void)?
    /// Settings → General, where the shortcut and its gesture live.
    var showGeneralSettings: (() -> Void)?
    var showModelSettings: (() -> Void)?
    /// Settings → Privacy, where the paste fallback is switched on.
    var showPrivacySettings: (() -> Void)?
    var showHistorySettings: (() -> Void)?
    var showDictionarySettings: (() -> Void)?
    var showAboutSettings: (() -> Void)?
    var showHelp: (() -> Void)?
    var showSetup: (() -> Void)?
    var showPractice: (() -> Void)?
    var practiceAreaIsActive: (() -> Bool)?
    var showRecovery: (() -> Void)?
    var showMeetings: (() -> Void)?
    /// Brings Within's window forward without changing its page.
    var showWindow: (() -> Void)?
    var dismissRecovery: (() -> Void)?
    /// Lock, sleep or a user switch: hides the review page while earlier words remain, whatever else is running.
    var hideReviewForBoundary: (() -> Void)?

    var phase: DictationPhase { session.phase }
    var pendingText: String { session.transcript ?? "" }
    var shortcutLabel: String { dictationShortcut.displayName }
    /// Before first-time setup completes, only use clipboard paste if the user explicitly configured it.
    private var pasteFallbackAuthorized: Bool {
        compatibilityPaste && (setupComplete || UserDefaults.standard.object(forKey: Self.pasteFallbackKey) != nil)
    }
    var canStart: Bool { phase == .ready && readyToRecord }
    private var readyToRecord: Bool { !isQuitting && !editingShortcut && !insertingLast && !workerBusy && modelInstalled && modelVerified && !modelBusy && microphoneAllowed && selectedInputAvailable }
    var selectedInputChannelAvailable: Bool { microphoneChannel >= 0 && microphoneChannel < activeInputChannelCount }
    /// Words waiting for review can move to Earlier words so another dictation starts: not while Return is writing them,
    /// and not past the limit, when the review page opens as before.
    var canHoldPendingWords: Bool { phase == .recovery && !returning && heldWords.count < Self.heldWordsLimit && readyToRecord }
    var hasWordsToReview: Bool { phase == .recovery || !heldWords.isEmpty }
    var activeInputDevice: MicrophoneDevice? {
        if microphoneUID.isEmpty { return defaultInputDevice ?? devices.first }
        return devices.first(where: { $0.id == microphoneUID })
    }
    var activeInputChannelCount: Int { max(1, activeInputDevice?.channelCount ?? 1) }
    var activeInputIsBluetooth: Bool { activeInputDevice?.isBluetooth == true }
    var builtInInputDevice: MicrophoneDevice? { devices.first(where: \.isBuiltIn) }
    func useBuiltInMicrophone() {
        guard let builtIn = builtInInputDevice else { return }
        microphoneUID = builtIn.id
        microphoneChannel = 0
        announce("Switched microphone to \(builtIn.name)")
    }
    var selectedInputAvailable: Bool { microphoneUID.isEmpty ? !devices.isEmpty : devices.contains { $0.id == microphoneUID } }
    var selectedInputName: String {
        if microphoneUID.isEmpty { return devices.isEmpty ? "No microphone available" : "System default" }
        return devices.first(where: { $0.id == microphoneUID })?.name ?? "Selected microphone unavailable"
    }
    var targetName: String { target?.appName ?? "original app" }
    var canReturn: Bool { recoveryReason?.permitsReturn == true && target != nil && !returning && !insertingLast }
    /// The words reached review because Within couldn't type there, and a paste would have gone instead.
    var suggestsPasteFallback: Bool { !compatibilityPaste && !isPracticeSession && phase == .recovery && recoverySuggestsPaste }
    var isActive: Bool { phase == .preparing || phase == .recording }
    var hasActivePracticeSession: Bool { isPracticeSession && (isActive || phase == .transcribing) }
    var startsInPractice: Bool { practiceAreaIsActive?() == true }
    var effectiveRetention: HistoryRetention { historyRetention ?? .off }
    var isRecordingNote: Bool { recordingNoteID != nil }
    /// What holds the microphone. An open meeting counts while paused too, so it blocks dictation and notes.
    var activeCapture: CaptureActivity {
        if meetings.isOpen { return .meeting }
        if isRecordingNote { return .note }
        return phase == .preparing || phase == .recording || phase == .transcribing ? .dictation : .none
    }
    /// `canStart` is true between a meeting's stretches; dictation-facing controls use this instead.
    var canStartDictation: Bool { canStart && activeCapture == .none }
    /// The status menu's Start Dictation: also when pending words would move to Earlier words first.
    var canStartDictationHoldingWords: Bool { canStartDictation || (canHoldPendingWords && activeCapture == .none) }
    static let meetingDictationRefusal = "Finish your meeting to dictate."
    static let meetingNoteRefusal = "Finish your meeting to record a note."
    static let meetingModelRefusal = "Finish your meeting before removing the model."
    static let meetingDownloadRefusal = "Finish your meeting before downloading the model."
    static let dictationRefusalShown: Duration = .seconds(4)
    /// As setup says when a start fails for no reason it can name.
    static let meetingStartFailed = "Meeting notes couldn’t start. Try again."
    static let meetingStartSheetBlocked = "Close the open dialog in Within, then choose Start Zoom Notes… again."
    /// A quit must wait for the meeting: it is open, a finished one still has something to write, or a quit is
    /// already saving it.
    var meetingNeedsSaveToQuit: Bool { activeCapture == .meeting || meetings.hasUnsavedWork || meetingQuit != nil }
    var quittingMeeting: Bool { meetingQuit != nil }
    var currentBuild: Int { Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0 }
    var availableUpdate: ReleaseInfo? { if case .available(let release) = updateResult { return release }; return nil }
    var selectedNote: Note? { notes.first { $0.id == selectedNoteID } }
    var privacySummary: String {
        switch effectiveRetention {
        case .off: return "On your Mac. No recordings or dictation history saved."
        case .forever: return "On your Mac. No recordings saved. Dictation history kept until you delete it."
        default: return "On your Mac. No recordings saved. Dictation history kept \(effectiveRetention.title)."
        }
    }
    func shouldCancelPracticeOnClose(sessionID: UUID?) -> Bool {
        guard let sessionID else { return false }
        return hasActivePracticeSession && session.isCurrent(sessionID)
    }

    /// `dictionaryFixture` / `historyFixtureRetention` are for native checks: nothing starts and UserDefaults are never modified.
    init(manifest: ModelManifest, base: URL, preview: Bool = false, dictionaryFixture: Bool = false, historyFixtureRetention: HistoryRetention? = nil) {
        self.manifest = manifest
        previewMode = preview
        persistPreferences = !preview && !dictionaryFixture && historyFixtureRetention == nil
        store = ModelStore(manifest: manifest, base: base)
        soundsEnabled = UserDefaults.standard.object(forKey: "soundsEnabled") as? Bool ?? true
        cleanupEnabled = UserDefaults.standard.bool(forKey: "cleanupEnabled")
        muteOutputWhileDictating = UserDefaults.standard.bool(forKey: "muteOutputWhileDictating")
        // On unless the person turned it off (owner decision, Dec 11): builds 30–31 stored the key only when it was switched.
        compatibilityPaste = !preview && (UserDefaults.standard.object(forKey: Self.pasteFallbackKey) as? Bool ?? true)
        insertLastShortcutEnabled = UserDefaults.standard.bool(forKey: "insertLastShortcut")
        mode = ActivationMode(rawValue: UserDefaults.standard.string(forKey: "activationMode") ?? "hold") ?? .hold
        dictationShortcut = .restored(from: UserDefaults.standard.data(forKey: "dictationShortcut"), legacyAlternate: UserDefaults.standard.bool(forKey: "alternateShortcut"))
        microphoneUID = UserDefaults.standard.string(forKey: "microphoneUID") ?? ""
        microphoneChannel = max(0, UserDefaults.standard.integer(forKey: "microphoneChannel"))
        pillPlacement = PillPlacement(rawValue: UserDefaults.standard.string(forKey: "pillPlacement") ?? "top") ?? .top
        if let x = UserDefaults.standard.object(forKey: "pillCustomX") as? Double,
           let y = UserDefaults.standard.object(forKey: "pillCustomY") as? Double {
            pillCustomFraction = CGPoint(x: x, y: y)
        }
        setupComplete = UserDefaults.standard.bool(forKey: "setupComplete")
        let storedRetention = HistoryRetention.restored(from: UserDefaults.standard.string(forKey: "historyRetention"))
        historyRetention = storedRetention
        historyNeedsReconfirmation = HistoryPolicy.needsReconfirmation(stored: storedRetention,
            confirmed: UserDefaults.standard.bool(forKey: "historyChoiceConfirmed"))
        automaticUpdateChecks = UserDefaults.standard.object(forKey: "automaticUpdateChecks") as? Bool
        // Personal Dictionary is now shipped on by default; preview fixtures still control it explicitly.
        showsPersonalDictionary = dictionaryFixture || (!preview && (UserDefaults.standard.object(forKey: "showPersonalDictionary") as? Bool ?? true))
        showsMeetingsSpace = !dictionaryFixture && UserDefaults.standard.bool(forKey: "showMeetingsSpace")
        meetingRetention = .restored(from: UserDefaults.standard.string(forKey: "meetingRetention"))
        meetingBackups = Self.storedMeetingBackups(UserDefaults.standard.object(forKey: "meetingBackups"))
        meetingBackupsWereIncluded = Self.meetingBackupsWereIncluded(UserDefaults.standard.object(forKey: "meetingBackups"))
        meetingReminders = UserDefaults.standard.object(forKey: "meetingReminders") as? Bool ?? false
        observeMeetings()
        observeMeetingWatcher()
        if preview { return }
        if dictionaryFixture { openDictionary(base); return }
        if let historyFixtureRetention {
            historyRetention = historyFixtureRetention
            historyNeedsReconfirmation = false
            historyStore = HistoryStore(directory: base.appendingPathComponent("History", isDirectory: true))
            loadHistory()
            return
        }
        // Upkeep runs whatever the default says; only use of meetings waits for it.
        meetingsBase = base
        let upkeep = MeetingUpkeep.atLaunch(base: base, retention: meetingRetention, excludedFromBackup: !meetingBackups, now: Date())
        savedMeetingCount = upkeep?.saved ?? 0; meetingsUnlistable = upkeep?.unlistable ?? false
        meetingsToReview = Set(upkeep?.recoveredIDs ?? [])
        if upkeep?.backupFailed == true { meetingBackupMessage = Self.meetingBackupFailure }
        if showsMeetingsSpace {
            meetings = MeetingController(speech: speech, host: self, store: meetingStore(base)) { [weak self] app in
                guard let self else { return [] }
                var sources: [MeetingAudioSource] = [MicrophoneSource(capture: capture, deviceUID: { [weak self] in self?.microphoneUID ?? "" }, channelIndex: { [weak self] in self?.microphoneChannel ?? 0 })]
                if let app, #available(macOS 14.2, *) { sources.append(AppAudioSource(app: app)) }
                return sources
            }
            observeMeetings()
            meetingWatcher = MeetingWatcher {
                MeetingSourceAudit.audioClientReads += 1
                return SystemOutput.audioClients() ?? []
            }
            observeMeetingWatcher()
            updateMeetingWatcher()
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.runAutomaticUpdateCheckIfDue() }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(60))
            self?.runAutomaticUpdateCheckIfDue()
        }
        recoverOutputMuteAtLaunch()
        historyStore = HistoryStore(directory: base.appendingPathComponent("History", isDirectory: true))
        loadHistory()
        notesStore = NotesStore(directory: base.appendingPathComponent("Notes", isDirectory: true))
        loadNotes()
        if showsPersonalDictionary { openDictionary(base) }
        historyTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pruneHistory(); self?.pruneMeetings() }
        }
        shortcut.activationMode = { [weak self] in self?.mode ?? .hold }
        shortcut.onDown = { [weak self] pressedAt in
            guard let self else { return }
            // Preserve the initial event timestamp across repeats so hybrid timing reflects true key duration.
            if shortcutDownAt == nil { shortcutDownAt = pressedAt }
            shortcutPressed(at: pressedAt)
        }
        shortcut.onUp = { [weak self] releasedAt in
            guard let self else { return }
            let heldLongEnough = dictationShortcut.isModifierOnly
                || (shortcutDownAt.map { releasedAt - $0 >= 0.25 } ?? true)
            shortcutDownAt = nil
            let action = gesture.up(heldLongEnough: heldLongEnough)
            if action == .stop {
                if let shortcutActivationID, session.isCurrent(shortcutActivationID) {
                    stop(cause: .hotKeyRelease)
                }
            } else if mode == .hybrid {
                // Quick tap in hybrid mode: keep recording hands-free until the next press.
                fromHoldShortcut = false
            }
            shortcutActivationID = nil
            if shortcutRegistrationPending { registerShortcut() }
        }
        shortcut.onTap = { [weak self] pressedAt in
            guard let self, mode == .toggle || mode == .hybrid, !editingShortcut else { return }
            shortcutPressed(at: pressedAt, fromTap: true)
            _ = gesture.up(heldLongEnough: false)
        }
        shortcut.onInterrupted = { [weak self] in
            guard let self else { return }
            if let shortcutActivationID, session.isCurrent(shortcutActivationID), isActive {
                cancel(reason: "Shortcut changed to a key combination. Recording canceled.", cause: .shortcutInterrupted)
            }
            gesture.reset(); shortcutActivationID = nil; shortcutDownAt = nil
        }
        capture.onConfigurationChanged = { [weak self] in
            guard let self else { return }
            // A meeting holds the session too: its microphone change pauses it, never a dictation stop.
            if meetings.isOpen { meetings.microphoneChanged(); return }
            guard phase == .recording else { return }
            lastErrorCode = "audio_input_interrupted"
            if isRecordingNote {
                pendingNoteGap = pendingNoteGap ?? "Paused because the microphone changed"
                stop(cause: .inputChanged)
                return
            }
            forcedRecovery = "Audio input was interrupted. Review the words captured before it stopped."; stop(cause: .inputChanged)
        }
        shortcut.onInsertLast = { [weak self] in self?.insertLast() }
        registerShortcut()
        if !previewMode {
            // The V key moves with the keyboard layout.
            layoutObserver = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.registerInsertLastShortcut() }
            }
        }
        refreshPermissions()
        installLifecycleObservers()
        modelTask = Task { [weak self] in
            guard let self else { return }
            await speech.setIntegrityFailureHandler { [weak self] in await self?.invalidateModelVerification() }
            try? await store.cleanInterruptedDownloads()
            modelInstalled = await store.isInstalled()
            hasPartialModelDownload = await store.hasPartialDownload()
            modelMessage = modelInstalled ? "Preparing local speech…" : hasPartialModelDownload ? "Partial download saved on this Mac. Download again to resume, or clear it." : "One local model. No account."
            if modelInstalled {
                modelBusy = true
                do { try await speech.prepare(directory: store.directory, manifest: manifest); modelVerified = true; modelMessage = "Verified and ready · runs offline"; lastModelCheck = "passed" }
                catch { lastModelCheck = "failed_or_unavailable"; modelMessage = "Model unavailable. Remove it and download a fresh copy." }
                modelBusy = false
            }
            modelTask = nil; notify()
        }
    }

    func registerShortcut() {
        guard !previewMode, !editingShortcut else { return }
        // The dictation shortcut comes first; Insert Last Dictation's key is registered after it, every time.
        shortcut.unregisterInsertLast()
        shortcutAvailable = shortcut.register(dictationShortcut)
        shortcutRegistrationPending = false
        registerInsertLastShortcut()
    }
    func beginShortcutEditing() -> Bool {
        guard phase == .ready, !workerBusy, !editingShortcut, !insertingLast else { return false }
        editingShortcut = true; shortcutMessage = ""
        // Both hot keys step aside so the recorder sees every press; ending the edit registers them again.
        if !previewMode { shortcut.unregisterDictation(); shortcut.unregisterInsertLast(); insertLastShortcutActive = false }
        gesture = ShortcutGesture(); shortcutActivationID = nil
        notify(); return true
    }
    func endShortcutEditing() {
        guard editingShortcut else { return }
        editingShortcut = false; registerShortcut(); notify()
    }
    @discardableResult func chooseShortcut(_ candidate: DictationShortcut) -> Bool {
        guard phase == .ready, !workerBusy else {
            shortcutMessage = "Wait for the current work to finish, then try again."; notify(); return false
        }
        guard candidate.isValid else {
            shortcutMessage = "That key is used for typing or system commands. Choose another shortcut."; notify(); return false
        }
        let registered = previewMode || shortcut.register(candidate)
        if !registered && !(candidate.isModifierOnly && !accessibilityAllowed) {
            shortcutMessage = "That shortcut is unavailable. Try a different combination."
            if editingShortcut { shortcut.unregisterDictation() } else { registerShortcut() }
            notify(); return false
        }
        dictationShortcut = candidate; shortcutAvailable = registered; shortcutMessage = ""
        if !previewMode {
            UserDefaults.standard.set(try? JSONEncoder().encode(candidate), forKey: "dictationShortcut")
            if editingShortcut { shortcut.unregisterDictation() }
        }
        notify(); return true
    }
    func refreshPermissions() {
        guard !previewMode else { return }
        refreshCapturePermissions(mayRegisterShortcut: true)
        loginEnabled = SMAppService.mainApp.status == .enabled
        refreshInputList()
        notify()
    }

    private func refreshInputList() {
        let inputs = CaptureEngine.devices()
        if devices != inputs { devices = inputs }
        let currentDefault = CaptureEngine.deviceInfo(forUID: "")
        if defaultInputDevice != currentDefault { defaultInputDevice = currentDefault }
        // If a muted output device reconnected, automatically restore sound instead of staying stuck muted.
        if outputMuteRestorePending { restoreOutputIfNeeded() }
        // Preserve the user's chosen channel across temporary disconnects rather than silently switching channels.
    }

    private func refreshCapturePermissions(mayRegisterShortcut: Bool) {
        let authorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if microphoneAllowed != authorized { microphoneAllowed = authorized }
        if !authorized { capture.preventReuse() }
        let trusted = AXIsProcessTrusted()
        let accessibilityChanged = accessibilityAllowed != trusted
        if accessibilityChanged { accessibilityAllowed = trusted }
        if accessibilityChanged && dictationShortcut.isModifierOnly { shortcutRegistrationPending = true }
        // A press callback must retain its release handler if permissions changed.
        if shortcutRegistrationPending && mayRegisterShortcut && !shortcut.isHeld(dictationShortcut) { registerShortcut() }
    }
    func requestMicrophone() {
        guard !microphoneAllowed else { return }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in Task { @MainActor in self?.refreshPermissions() } }
        } else { openSystemSettings("Privacy_Microphone") }
    }
    func requestAccessibility() {
        if !promptedAccessibilityOnce {
            promptedAccessibilityOnce = true
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            refreshPermissions()
        } else {
            refreshPermissions()
            if !accessibilityAllowed { openSystemSettings("Privacy_Accessibility") }
        }
    }
    func toggleMicrophoneTest() {
        if isTestingMicrophone { stopMicrophoneTest() } else { startMicrophoneTest() }
    }
    /// Starts an explicit, short in-memory input level test for the selected microphone and channel.
    /// Never transcribes or writes audio to disk, and automatically stops after 15 seconds.
    func startMicrophoneTest() {
        guard !previewMode, !isQuitting, !isTestingMicrophone, phase == .ready, !workerBusy, !isRecordingNote, !meetings.isOpen else { return }
        refreshPermissions()
        guard microphoneAllowed else {
            micTestMessage = "Allow Microphone access first to test your input."
            announce(micTestMessage); return
        }
        guard selectedInputAvailable else {
            micTestMessage = "Your selected microphone is unavailable."
            announce(micTestMessage); return
        }
        guard selectedInputChannelAvailable else {
            micTestMessage = "Channel \(microphoneChannel + 1) isn’t available on this microphone. Choose an available channel."
            announce(micTestMessage); return
        }
        micTestMessage = ""
        do {
            let ring = try capture.start(deviceUID: microphoneUID, channelIndex: microphoneChannel, limits: .dictation)
            micTestOwnsCapture = true
            isTestingMicrophone = true; micTestLevel = 0; notify()
            announce("Microphone test started. Speak to check your level.")
            let started = ContinuousClock.now
            micTestTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard let self, self.isTestingMicrophone else { return }
                    self.micTestLevel = min(1, ring.level * 7)
                    if ContinuousClock.now >= started.advanced(by: .seconds(15)) {
                        self.stopMicrophoneTest(); return
                    }
                }
            }
        } catch {
            capture.stop(reusingStoppedEngine: false)
            micTestOwnsCapture = false
            micTestMessage = "Couldn’t start the selected microphone. Check your input and try again."
            announce(micTestMessage)
        }
    }
    func stopMicrophoneTest() {
        guard isTestingMicrophone || micTestTask != nil || micTestOwnsCapture else { return }
        micTestTask?.cancel(); micTestTask = nil
        isTestingMicrophone = false; micTestLevel = 0
        // Unconditionally stop the capture engine this test owns, independent of any competing UI phase.
        if micTestOwnsCapture {
            micTestOwnsCapture = false
            capture.stop(reusingStoppedEngine: false)
        }
        notify()
    }
    /// Privacy & Security, where macOS lists System Audio Recording; Within can't read that permission.
    func openPrivacySettings() { if !previewMode { openSystemSettings("Privacy") } }
    private func openSystemSettings(_ page: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(page)") { NSWorkspace.shared.open(url) }
    }

    func downloadModel() {
        guard !meetings.isOpen else { announce(Self.meetingDownloadRefusal); return }
        guard !modelBusy, !workerBusy, phase == .ready, !modelInstalled else { return }
        modelBusy = true; modelDownloading = true; modelMessage = "Downloading local model…"; downloadProgress = 0
        let startedAt = ContinuousClock.now
        modelTask = Task { [weak self] in
            guard let self else { return }
            do {
                let proof = try await store.install { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.modelBusy, self.modelDownloading else { return }
                        let fraction = progress.totalBytes > 0 ? min(1, max(0, Double(progress.completedBytes) / Double(progress.totalBytes))) : 0
                        self.downloadProgress = max(self.downloadProgress, fraction)
                        let doneMB = Int(progress.completedBytes / 1_000_000)
                        let totalMB = max(1, Int(progress.totalBytes / 1_000_000))
                        let pct = Int((fraction * 100).rounded())
                        let elapsed = startedAt.duration(to: .now)
                        let elapsedSec = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                        var etaText = ""
                        if elapsedSec >= 2.0, progress.completedBytes > 2_000_000, progress.completedBytes < progress.totalBytes {
                            let rate = Double(progress.completedBytes) / elapsedSec
                            let remainingSec = Int(ceil(Double(progress.totalBytes - progress.completedBytes) / max(1, rate)))
                            if remainingSec >= 60 { etaText = " · ~\(remainingSec / 60)m \(remainingSec % 60)s left" }
                            else { etaText = " · ~\(remainingSec)s left" }
                        }
                        self.modelMessage = "Downloading local model · \(doneMB) / \(totalMB) MB (\(pct)%)\(etaText)"
                    }
                }
                modelInstalled = true; modelDownloading = false; modelMessage = "Preparing local speech…"
                await speech.acceptVerifiedInstall(proof)
                try await speech.prepare(directory: store.directory, manifest: manifest)
                modelVerified = true; modelMessage = "Verified and ready · runs offline"; lastModelCheck = "passed"
            } catch is CancellationError {
                modelInstalled = await store.isInstalled()
                modelMessage = "Download canceled. Temporary files removed."
            } catch ModelStoreError.insufficientSpace {
                modelInstalled = await store.isInstalled()
                modelMessage = "Not enough free disk space on this Mac to download the local speech model (about 632 MB needed)."
            } catch is IntegrityError {
                modelInstalled = await store.isInstalled()
                modelMessage = "Downloaded model files failed integrity verification and were removed. Try downloading again."
            } catch {
                modelInstalled = await store.isInstalled()
                modelMessage = Task.isCancelled ? "Download canceled. Temporary files removed." : modelInstalled ? "Model unavailable. Remove it and download a fresh copy." : "Download interrupted. Choose Download local model to resume where it left off."
            }
            modelInstalled = await store.isInstalled()
            hasPartialModelDownload = await store.hasPartialDownload()
            modelBusy = false; modelDownloading = false; modelTask = nil; notify()
        }
    }
    func cancelDownload() { modelTask?.cancel() }
    func clearPartialModelDownload() {
        guard !modelBusy, !modelInstalled else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await store.clearPartialDownload()
                hasPartialModelDownload = false
                modelMessage = "Partial download removed."
            } catch {
                modelMessage = "Partial download files couldn’t be removed."
            }
            notify()
        }
    }
    func completeSetup() {
        setupComplete = true
        if !previewMode {
            UserDefaults.standard.set(true, forKey: "setupComplete")
            // Record the Step 5 paste choice once setup finishes so it's explicit on disk.
            if UserDefaults.standard.object(forKey: Self.pasteFallbackKey) == nil {
                UserDefaults.standard.set(compatibilityPaste, forKey: Self.pasteFallbackKey)
            }
        }
    }
    func invalidateModelVerification() {
        modelVerified = false
        lastModelCheck = "failed"
        modelMessage = "Model files failed verification. Remove the model and download a fresh copy."
        notify()
    }
    func removeModel() {
        // The button is disabled with this reason shown; the model's status line keeps describing the model.
        guard !meetings.isOpen else { announce(Self.meetingModelRefusal); return }
        guard !modelBusy, !workerBusy, phase == .ready else { return }
        unlockWarmup?.cancel()
        capture.preventReuse()
        modelBusy = true
        modelTask = Task { [weak self] in
            guard let self else { return }
            await speech.unload()
            do { try await store.remove(); modelInstalled = false; modelVerified = false; modelMessage = "Model removed from this Mac." }
            catch { modelMessage = "The model couldn’t be removed. Try again after restarting Within." }
            modelBusy = false; modelDownloading = false; modelTask = nil; notify()
        }
    }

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
        let matcher = dictionaryMatcher, cleanupOn = cleanupEnabled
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
                try await speech.begin()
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
    private func recordTiming(_ outcome: RecordingDeliveryOutcome, audioSeconds: Double?) {
        let delivery = deliveryDiagnostics.finish(outcome: outcome, audioSeconds: audioSeconds ?? elapsed)
        recordingTimings.append(RecordingTimingRecord(startup: startupDiagnostics.latest, delivery: delivery))
    }

    func suspendEscapeShortcut() { if !previewMode { shortcut.stopEscapeMonitor() } }
    /// Command-V has gone: from here Escape belongs to the app again, and Cancel is off until the dictation finishes.
    private func pasteWentOut() {
        pasteSending = true; suspendEscapeShortcut(); notify()
    }
    /// Direct write or chunked typing has begun: Escape and Cancel can no longer undo or claim nothing was typed.
    private func typingWentOut() {
        typingSending = true; suspendEscapeShortcut(); notify()
    }
    func resumeEscapeShortcut() {
        guard !deliveryIrreversible else { return }
        // A long note recording or a meeting is never canceled by a global Escape.
        guard !previewMode, activeCapture == .dictation else { return }
        shortcut.monitorEscape { [weak self] in self?.cancel(cause: .escape) }
    }

    private func startPulse(ring: AudioRing, sampleRate: Double, id: UUID) {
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
    private func stop(cause: RecordingStopCause, hardwareChord: ShortcutChordState? = nil) {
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
    private func completeStop(id: UUID, cause: RecordingStopCause, hardwareChord: ShortcutChordState?) {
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
    private func cancel(reason: String, cause: RecordingStopCause) {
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
    private func recordStop(_ cause: RecordingStopCause, hardwareChord: ShortcutChordState? = nil) {
        guard isActive || phase == .transcribing, stopDiagnostics.lastStop == nil else { return }
        startupDiagnostics.recordingStopped()
        stopDiagnostics.record(RecordingStopDiagnostic(cause: cause, phase: phase,
            hardwareChord: hardwareChord ?? shortcut.chordState(dictationShortcut),
            sessionChord: shortcut.chordState(dictationShortcut, source: .combinedSessionState),
            eventListeningAllowed: CGPreflightListenEventAccess(),
            audioConfiguration: capture.lastConfigurationChange))
    }
    @discardableResult private func deliver(_ result: DictionaryResult, id: UUID) async -> RecordingDeliveryOutcome {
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
    private func rechecked<Evidence>(_ evidence: Evidence) -> Evidence {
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
    private func clearResolved() {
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
    private func holdPending(releasing pendingTarget: AccessibilityTarget?) {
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
    private func continuation(for target: AccessibilityTarget) -> InsertionMemory? {
        guard let last = lastInsertion, last.pid == target.application.processIdentifier, CFEqual(last.element, target.element) else { return nil }
        return last.memory
    }
    /// Remembers a field only when its length and caret proved the insertion; anything else forgets.
    private func remember(_ memory: InsertionMemory?, in target: AccessibilityTarget?) {
        guard let memory, let target else { lastInsertion = nil; return }
        lastInsertion = (target.application.processIdentifier, target.element, memory)
    }
    private func releaseTarget() {
        // The reason goes first, so clearing the wait can't briefly show or announce a warning.
        initialBlock = nil; blockedAppName = nil; target?.stopObserving(); target = nil; pasteWithoutField = nil; pasteWithoutFieldLeft = false
        pendingCapture = nil
    }

    /// Whether a field Within found gets a paste rather than a direct write, with the paste fallback on.
    private func choosesPaste(_ found: (target: AccessibilityTarget, canReplaceSelection: Bool)) -> Bool {
        sessionPasteFallback && Self.pasteFits(found)
    }
    private static func pasteFits(_ found: (target: AccessibilityTarget, canReplaceSelection: Bool)) -> Bool {
        PasteFallback.pastesIntoField(canReplaceSelection: found.canReplaceSelection, checksWrites: found.target.checksWrites,
                                      typesInstead: found.target.typesInstead)
    }

    /// The trial's view of a paste with no field: permission, no secure input, the same app and window in front.
    private func evidence(for destination: CompatibilityPaste.Destination) -> TargetEvidence {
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
    private func apply(_ outcome: CompatibilityPaste.Outcome) -> (unconfirmed: Bool, memory: InsertionMemory?, restoration: CompatibilityPaste.RestorationState) {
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
    private func apply(_ outcome: CheckedInsert) {
        switch outcome {
        case .confirmed: trial.completeWrite(confirmed: true)
        case .uncertain: trial.completeWrite(confirmed: false)
        case .notApplied(let reason): trial.writeNotApplied(reason)
        }
    }

    /// Keys that move focus in a web page or form: Tab, Return, Enter, the arrows, Page Up and Page Down.
    static let focusMovingKeys: Set<UInt16> = [48, 36, 76, 123, 124, 125, 126, 116, 121]

    /// Returns whether the watch is in place; a wait for a field needs it.
    @discardableResult private func startInputWatch() -> Bool {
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
    private func stopInputWatch() {
        if let inputWatch { NSEvent.removeMonitor(inputWatch) }
        inputWatch = nil
    }

    /// Long enough for an Electron app to build its accessibility tree after Within first asks.
    static let chromiumCaptureWindow = Duration.seconds(4)

    /// Looks again for a Chromium app's field while dictation runs: only the app that was in front at the start,
    /// still in front, and only before the deadline. The field found is watched for focus changes from then on.
    /// Returns true when a protected field turned up: during recording it has already canceled the recording.
    @discardableResult
    private func retryPendingCapture(duringRecording: Bool, now: Bool = false) -> Bool {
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
    private func recoveryExplanation(_ reason: RecoveryReason) -> String {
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

    private func updateTypingHint() {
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
    @Published private(set) var pillOutcome: PillOutcome?
    private var pillOutcomeTask: Task<Void, Never>?
    /// Long enough to read; a result that needs attention stays a little longer.
    static func pillOutcomeDuration(_ outcome: PillOutcome) -> Duration {
        switch outcome {
        case .inserted, .pasted, .noSpeech: .milliseconds(1400)
        // Long enough to click it.
        case .review, .uncertain: .milliseconds(4000)
        default: .milliseconds(2400)
        }
    }
    private var pillHovered = false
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
    private func schedulePillDismiss(after delay: Duration) {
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

    /// The newest dictation's words, in memory only, for five minutes. Never saved; gone on lock, sleep and quit, and
    /// while newer words wait for review (those are what Insert Last Dictation uses then).
    @Published private(set) var recentDictation: RecentDictation?
    /// Counts locks, sleeps and user switches, so Home can close a question it opened about words now hidden.
    @Published private(set) var boundaryCount = 0
    private var recentDictationExpiry: Task<Void, Never>?
    @Published private(set) var insertingLast = false
    /// A lock or sleep during an insert stops a checked write from finishing.
    private var insertLastEpoch = 0
    /// Bumped when History entries are deleted, cleared or turned off, so a write confirmed afterwards doesn't put
    /// those words back.
    private var historyRemovalEpoch = 0
    private var recentDictatedAt: Date?
    /// Insert Last Dictation's own caution, naming the app it couldn't confirm, kept if the words move to Earlier words.
    private var pendingCaution: String?
    /// The field Insert Last Dictation is writing to, watched for app switches until the write ends.
    private weak var insertLastTarget: AccessibilityTarget?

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
    private func clearRecentDictation() {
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
    private func keepLastDictationChange(original: String, changes: [DictionaryChange], sessionID: UUID) {
        setLastDictationChange(LastDictationChange(sessionID: sessionID, original: original, changes: changes, time: Date()))
        lastChangeExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            guard !Task.isCancelled else { return }
            self?.expireLastDictationChange(sessionID: sessionID)
        }
    }
    private func setLastDictationChange(_ change: LastDictationChange?) {
        lastChangeExpiry?.cancel(); lastChangeExpiry = nil
        lastDictationChange = change; lastChangeCopyFailed = false; lastChangeExpiredWhileFocused = false
        notify()
    }
    private func clearLastDictationChange() {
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
    private static func resultMessage(_ place: String, changes: [DictionaryChange], note: String?) -> String {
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

    private func appendPractice(_ result: DictionaryResult) {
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

    // MARK: Personal dictionary

    /// A file that couldn't be read, or came from a newer version, can only be set aside or deleted.
    var canEditDictionary: Bool { dictionaryState == .missing || dictionaryState == .loaded }
    /// Checks exactly what was typed, then saves it normalized. Issue positions match the fields given;
    /// blank fields are ignored. Returns the issues to show; none means the word was saved.
    func addDictionaryEntry(heardAs: [String], writeAs: String) -> [DictionaryIssue] {
        guard canEditDictionary else { return [] }
        let entry = DictionaryEntry(heardAs: heardAs, writeAs: writeAs, created: Date())
        let issues = DictionaryPolicy.editorIssues(for: entry, in: dictionary)
        guard issues.isEmpty else { return issues }
        dictionary.entries.append(Self.normalized(entry))
        dictionaryChanged()
        return []
    }
    func updateDictionaryEntry(_ id: UUID, heardAs: [String], writeAs: String) -> [DictionaryIssue] {
        guard canEditDictionary, let index = dictionary.entries.firstIndex(where: { $0.id == id }) else { return [] }
        var entry = dictionary.entries[index]
        entry.heardAs = heardAs; entry.writeAs = writeAs
        let issues = DictionaryPolicy.editorIssues(for: entry, in: dictionary)
        guard issues.isEmpty else { return issues }
        entry.modified = Date()
        dictionary.entries[index] = Self.normalized(entry)
        dictionaryChanged()
        return []
    }
    func setDictionaryEntry(_ id: UUID, enabled: Bool) {
        guard canEditDictionary, let index = dictionary.entries.firstIndex(where: { $0.id == id }),
              dictionary.entries[index].enabled != enabled else { return }
        dictionary.entries[index].enabled = enabled; dictionary.entries[index].modified = Date()
        dictionaryChanged()
    }
    func deleteDictionaryEntry(_ id: UUID) {
        guard canEditDictionary, dictionary.entries.contains(where: { $0.id == id }) else { return }
        dictionary.entries.removeAll { $0.id == id }
        dictionaryChanged()
        // A failed save has already announced itself; don't talk over it.
        if dictionaryMessage.isEmpty { announce("Word deleted from your dictionary") }
    }
    func setDictionaryEnabled(_ enabled: Bool) {
        guard canEditDictionary, dictionary.enabled != enabled else { return }
        dictionary.enabled = enabled; dictionaryChanged()
    }
    func deleteAllDictionaryEntries() {
        guard canEditDictionary else { return }
        deleteDictionaryFiles()
    }
    /// Also offered while the file can't be used. Memory goes back to defaults only after every file is gone.
    func deleteDictionaryFiles() {
        if !previewMode, let dictionaryStore {
            do { try dictionaryStore.removeAll() }
            catch { reloadDictionary(after: "Some dictionary files couldn’t be deleted. Show in Finder to check.", keepFailureWhenSetAsideRemains: true); return }
        }
        replaceDictionary(with: .missing); dictionaryHasSetAside = false; dictionaryMessage = ""
        announce("Dictionary cleared")
    }
    /// Only while the file can't be used: keeps it under a new name in the same folder and starts empty.
    func startNewDictionary() {
        guard !canEditDictionary else { return }
        if !previewMode, let dictionaryStore {
            do { _ = try dictionaryStore.setAside() }
            catch { reloadDictionary(after: "Your dictionary file couldn’t be renamed. It was left untouched."); return }
        }
        replaceDictionary(with: .missing); dictionaryHasSetAside = true; dictionaryMessage = ""
    }
    /// Home's line while the dictionary can't do what the user set up. Counts only, never words.
    var dictionaryAttentionLine: String? {
        guard showsPersonalDictionary else { return nil }
        guard canEditDictionary else { return "Your dictionary couldn’t be read, so your spellings aren’t applied." }
        switch dictionaryIssues.count {
        case 0: return nil
        case 1: return "1 dictionary word needs attention and isn’t being used."
        case let count: return "\(count) dictionary words need attention and aren’t being used."
        }
    }
    func openDictionarySettings() { showDictionarySettings?() }
    /// Selects Within's own dictionary files in Finder: the saved file, or the earlier ones it kept. Nothing is opened or read.
    func showDictionaryFilesInFinder(setAside: Bool) {
        guard !previewMode, let dictionaryStore else { return }
        let files = dictionaryStore.shownInFinder(setAside: setAside)
        if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
    }
    /// Previews and native checks: the dictionary as the developer default shows it. Nothing is read or written.
    func previewDictionary(_ loaded: DictionaryStore.Loaded) {
        guard previewMode else { return }
        showsPersonalDictionary = true; replaceDictionary(with: loaded)
    }
    private func openDictionary(_ base: URL) {
        dictionaryStore = DictionaryStore(directory: base.appendingPathComponent("Dictionary.noindex", isDirectory: true))
        loadDictionary()
    }
    private func loadDictionary() {
        guard let dictionaryStore else { return }
        replaceDictionary(with: dictionaryStore.load())
        dictionaryHasSetAside = !dictionaryStore.setAsideFiles().isEmpty
    }
    /// After a failed delete or rename, shows what is on disk now, and the failure while any file is still there.
    private func reloadDictionary(after failure: String, keepFailureWhenSetAsideRemains: Bool = false) {
        loadDictionary()
        let stillHasFiles = dictionaryState != .missing || (keepFailureWhenSetAsideRemains && dictionaryHasSetAside)
        dictionaryMessage = stillHasFiles ? failure : ""
        if !dictionaryMessage.isEmpty { announce(dictionaryMessage) }
    }
    private func replaceDictionary(with loaded: DictionaryStore.Loaded) {
        switch loaded {
        case .loaded(let saved): dictionary = saved; dictionaryState = .loaded
        case .missing: dictionary = PersonalDictionary(); dictionaryState = .missing
        case .unreadable: dictionary = PersonalDictionary(); dictionaryState = .unreadable
        case .newerVersion: dictionary = PersonalDictionary(); dictionaryState = .newerVersion
        }
        refreshDictionary()
    }
    private func dictionaryChanged() { refreshDictionary(); persistDictionary() }
    /// Issues and the matcher always follow the entries. Off, or while the file can't be used, nothing changes words.
    private func refreshDictionary() {
        dictionaryIssues = DictionaryPolicy.loadIssues(dictionary)
        dictionaryMatcher = showsPersonalDictionary && canEditDictionary ? DictionaryMatcher(dictionary) : .empty
        dictionaryRevision += 1
    }
    /// The only save path. It never writes over a file that couldn't be read or came from a newer version.
    private func persistDictionary() {
        guard !previewMode, let dictionaryStore, canEditDictionary else { return }
        do { try dictionaryStore.save(dictionary); dictionaryState = .loaded; dictionaryMessage = "" }
        catch {
            dictionaryMessage = "Your dictionary couldn’t be saved on this Mac. Your change applies until you quit."
            announce(dictionaryMessage)
        }
    }
    private static func normalized(_ entry: DictionaryEntry) -> DictionaryEntry {
        var copy = entry
        copy.writeAs = DictionaryPolicy.normalized(entry.writeAs)
        copy.heardAs = entry.heardAs.map(DictionaryPolicy.normalized).filter { !$0.isEmpty }
        return copy
    }

    // MARK: Mute while dictating

    private var selfBundleID: String { Bundle.main.bundleIdentifier ?? "com.madeordinary.Within" }
    private var outputMuteRecord: OutputMuteRecord? {
        get { UserDefaults.standard.data(forKey: "outputMuteRecord").flatMap { try? JSONDecoder().decode(OutputMuteRecord.self, from: $0) } }
        set { if let newValue, let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: "outputMuteRecord") } else { UserDefaults.standard.removeObject(forKey: "outputMuteRecord") } }
    }
    /// Silences the default output only if another app is playing and no other app is using a microphone.
    /// If the process list cannot be read, skips muting conservatively.
    private func muteOutputIfNeeded() {
        guard !previewMode, muteOutputWhileDictating, outputMuteRecord == nil,
              let device = SystemOutput.defaultOutputDevice(), SystemOutput.canMute(device),
              let uid = SystemOutput.uid(of: device), let muted = SystemOutput.isMuted(device),
              let clients = SystemOutput.audioClients(),
              OutputMutePolicy.shouldMute(enabled: true, clients: clients, selfBundleID: selfBundleID, deviceAlreadyMuted: muted) else { return }
        // Record before muting so a crash or lagging CoreAudio readback still leaves a recovery path.
        outputMuteRecord = OutputMuteRecord(deviceUID: uid, mutedAt: Date())
        switch SystemOutput.setMutedDetailed(device, true) {
        case .confirmed, .unconfirmed:
            outputMutedForSession = true
            outputMuteRestorePending = false
        case .failed:
            outputMuteRecord = nil
            outputMutedForSession = false
        }
    }
    /// Unmutes the device Within muted (even if the default output changed), unless the user already did
    /// or automatic recovery authority expired. Keeps the recovery record if the device is absent or unconfirmed.
    private func restoreOutputIfNeeded(manual: Bool = false) {
        outputMutedForSession = false
        guard !previewMode, let record = outputMuteRecord else { return }
        let now = Date()
        if !manual {
            let age = now.timeIntervalSince(record.mutedAt)
            guard age >= 0 && age < OutputMutePolicy.recoveryWindow else {
                outputMuteRecord = nil; outputMuteRestorePending = false; return
            }
        }
        guard let device = SystemOutput.device(forUID: record.deviceUID),
              let stillMuted = SystemOutput.isMuted(device) else {
            outputMuteRestorePending = true
            return
        }
        if OutputMutePolicy.shouldRestore(record: record, deviceStillMuted: stillMuted, now: manual ? nil : now) {
            if SystemOutput.setMuted(device, false) {
                outputMuteRecord = nil
                outputMuteRestorePending = false
            } else {
                outputMuteRestorePending = true
            }
        } else {
            // User already unmuted it.
            outputMuteRecord = nil
            outputMuteRestorePending = false
        }
    }
    func retryRestoreOutput() {
        restoreOutputIfNeeded(manual: true)
        announce(outputMuteRestorePending ? "Your sound device couldn’t be unmuted yet." : "Sound restored")
    }
    private func recoverOutputMuteAtLaunch() {
        guard let record = outputMuteRecord else { return }
        let now = Date()
        let age = now.timeIntervalSince(record.mutedAt)
        guard age >= 0 && age < OutputMutePolicy.recoveryWindow else {
            outputMuteRecord = nil; outputMuteRestorePending = false; return
        }
        guard let device = SystemOutput.device(forUID: record.deviceUID),
              let stillMuted = SystemOutput.isMuted(device) else {
            outputMuteRestorePending = true; return
        }
        if OutputMutePolicy.shouldRecoverAtLaunch(record: record, deviceStillMuted: stillMuted, now: now) {
            if SystemOutput.setMuted(device, false) {
                outputMuteRecord = nil; outputMuteRestorePending = false
            } else {
                outputMuteRestorePending = true
            }
        } else {
            outputMuteRecord = nil; outputMuteRestorePending = false
        }
    }

    // MARK: Meetings

    /// Views that read `activeCapture` redraw as the meeting's phase changes. After each change lands, the
    /// status menu follows, the Dictation message is reset when a meeting closes, and errors are recorded.
    private func observeMeetings() {
        meetingObservers = [meetings.$phase.sink { [weak self] _ in self?.objectWillChange.send() }]
        guard !previewMode else { return }
        meetingObservers.append(meetings.$phase.map { _ in () }.merge(with: meetings.$notSaved.map { _ in () }, meetings.$meeting.map { $0?.id }.removeDuplicates().map { _ in () })
            .receive(on: DispatchQueue.main).sink { [weak self] in MainActor.assumeIsolated { self?.meetingStateChanged() } })
        // Resume a deferred Sparkle relaunch once background meeting saves finish.
        meetingObservers.append(meetings.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.updateInstaller?.resumeIfReady() }
        })
        // The status item says when the meeting app goes quiet, which changes no phase.
        meetingObservers.append(meetings.$sourceStates.map { $0[.others] }.removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.stateChanged?() } })
    }
    private static let meetingCaptureErrors: Set<MeetingStretchEnd> = [.speechError, .processingFellBehind, .microphoneStalled, .computerAudioStalled]
    private func meetingStateChanged() {
        let open = meetings.isOpen
        if open != meetingWasOpen {
            meetingWasOpen = open
            // Dictation's last message, such as "Microphone off.", doesn't describe a meeting; a refusal is no longer true after one.
            if open { message = "" }
            else {
                if message.isEmpty || message == Self.meetingDictationRefusal { message = canStartDictation ? "Ready when you are. Microphone off." : readinessWaitMessage }
                if notesMessage == Self.meetingNoteRefusal { notesMessage = "" }
            }
        }
        // An unload asked for while a stretch was starting, which then never claimed the session, runs now.
        if unloadAfterSession, !meetings.isCapturing, !workerBusy { requestUnload() }
        // The space shows an open meeting; one that ended without a record goes back to setup with the reason, or to the library.
        if open { meetingsRoute = .meeting }
        else if meetingsRoute == .meeting, meetings.meeting == nil, !meetings.deletionPending {
            meetingSetupFailure = meetings.startFailure.map { MeetingWords.startFailure($0, appName: MeetingApp.zoom.name) }
                ?? (meetings.refusal == MeetingController.notSavedMessage ? MeetingWords.startNotSaved : nil)
            meetingsRoute = meetingSetupFailure == nil ? .library : .setup
        }
        // The controller lets go of a meeting only once its file is gone: a discard, a delete, or a start that kept nothing.
        if meetings.meeting == nil, let shown = meetingShownID { forgetMeeting(shown) }
        meetingShownID = meetings.meeting?.id
        keepShownMeetingInLibrary()
        if let failure = meetings.startFailure, failure != meetingFailureSeen { lastErrorCode = "meeting_start_failed" }
        if let end = meetings.lastEnd, end != meetingEndSeen, Self.meetingCaptureErrors.contains(end) { lastErrorCode = "meeting_capture_or_inference" }
        if meetings.notSaved, !meetingSaveFailedSeen { lastErrorCode = "meeting_save_failed" }
        meetingFailureSeen = meetings.startFailure; meetingEndSeen = meetings.lastEnd; meetingSaveFailedSeen = meetings.notSaved
        reminderStartClosed(failure: meetingSetupFailure)
        notify()
    }
    // MARK: Meetings space

    static var appSoundAvailable: Bool { if #available(macOS 14.2, *) { return true } else { return false } }

    /// Reads the saved meetings off the main actor, only while the space is visible and never in a preview. A crash's
    /// staging files were swept at launch; any a save is writing now are left alone.
    func loadMeetingLibrary() {
        guard showsMeetingsSpace, !previewMode, let meetingsBase else { return }
        let store = meetingStore(meetingsBase)
        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { store.loadAll(sweepingStaging: false) }.value
            guard let self else { return }
            meetingLibrary = Self.newestFirst(loaded.documents.filter { !self.meetingsDeleted.contains($0.id) })
            meetingLibraryUnreadable = loaded.unreadable; meetingsUnlistable = loaded.unlistable
            // "To review" counts only meetings still here, such as after retention deleted one; a folder that couldn't be listed proves nothing.
            if !loaded.unlistable { meetingsToReview.formIntersection(meetingLibrary.map(\.id)) }
            keepShownMeetingInLibrary()
        }
    }
    private static func newestFirst(_ meetings: [Meeting]) -> [Meeting] { meetings.sorted { $0.created > $1.created } }
    /// The controller's copy is the truth for the meeting it shows; the library keeps one for its row and search.
    private func keepShownMeetingInLibrary() {
        guard showsMeetingsSpace, let shown = meetings.meeting, !meetingsDeleted.contains(shown.id) else { return }
        if let index = meetingLibrary.firstIndex(where: { $0.id == shown.id }) {
            if meetingLibrary[index] != shown { meetingLibrary[index] = shown }
        } else { meetingLibrary = Self.newestFirst(meetingLibrary + [shown]) }
    }
    private func forgetMeeting(_ id: UUID) {
        meetingsDeleted.insert(id); meetingLibrary.removeAll { $0.id == id }
        meetingsToReview.remove(id); closedRecoveryNotices.remove(id)
    }
    /// The library. While a meeting is open the space keeps showing it, so this does nothing.
    func showAllMeetings() {
        guard !meetings.isOpen, !meetings.deletionPending else { return }
        keepShownMeetingInLibrary()
        meetingSetupFailure = nil
        meetingsFocusRequest = meetingsRoute == .meeting ? meetings.meeting.map { .row($0.id) } ?? .newMeeting : .newMeeting
        meetingsRoute = .library
    }
    /// Setup for a new meeting. Nothing starts until its Start meeting.
    func newMeeting() {
        guard showsMeetingsSpace, !meetings.isOpen, !meetings.deletionPending else { return }
        keepShownMeetingInLibrary()
        meetingSetupFailure = nil
        meetingsRoute = .setup
    }
    /// Shows a saved meeting; never starts anything. Refused while another is open, or one shown is held in memory only.
    @discardableResult func openMeeting(_ id: UUID) -> Bool {
        guard showsMeetingsSpace, !meetings.isOpen,
              let meeting = meetings.meeting?.id == id ? meetings.meeting : meetingLibrary.first(where: { $0.id == id }) else { return false }
        keepShownMeetingInLibrary()
        guard meetings.show(meeting) else { return false }
        if meetings.meeting?.id != id { return false }
        showingOriginalTranscription = false; meetingsToReview.remove(id)
        meetingsRoute = .meeting; meetingsFocusRequest = .title
        return true
    }
    private var meetingApp: MeetingApp? { includeZoomSound && meetingAppSoundSupported ? .zoom : nil }
    /// Setup's Start meeting: a new meeting with the sources chosen there, saved before anything starts.
    @discardableResult func startMeeting(title: String, acknowledged: Bool) -> Bool {
        stopMicrophoneTest()
        guard showsMeetingsSpace, !isQuitting, !meetings.isOpen else { return false }
        keepShownMeetingInLibrary()
        guard meetings.start(title: title, app: meetingApp, acknowledged: acknowledged) else { return false }
        meetingSetupFailure = nil; showingOriginalTranscription = false
        meetingsRoute = .meeting; meetingsFocusRequest = .notes
        return true
    }
    /// What a Continue includes: Zoom's sound only for a meeting that already included it, since a microphone-only
    /// meeting's labels and export say the microphone alone.
    var meetingContinueApp: MeetingApp? { meetings.meeting?.includesAppSound == true ? meetingApp : nil }
    /// "Continue this meeting" on the shown one, with its own acknowledgment and the sources chosen for it.
    @discardableResult func continueMeeting(acknowledged: Bool) -> Bool {
        stopMicrophoneTest()
        guard showsMeetingsSpace, !isQuitting, let id = meetings.meeting?.id,
              meetings.continueMeeting(app: meetingContinueApp, acknowledged: acknowledged) else { return false }
        meetingsToReview.remove(id); meetingsFocusRequest = .notes
        return true
    }
    @discardableResult func resumeMeeting(acknowledged: Bool, microphoneOnly: Bool = false) -> Bool {
        stopMicrophoneTest()
        guard !isQuitting else { return false }
        return meetings.resume(acknowledged: acknowledged, microphoneOnly: microphoneOnly)
    }
    /// Stops capture, drains and saves; focus then goes to Export.
    @discardableResult func finishMeeting() async -> Bool {
        let finished = await meetings.finish()
        keepShownMeetingInLibrary()
        if finished { meetingsFocusRequest = .export }
        return finished
    }
    @discardableResult func discardMeeting() async -> Bool {
        let id = meetings.meeting?.id
        guard await meetings.discard() else { return false }
        if let id { forgetMeeting(id) }
        meetingsRoute = .library; meetingsFocusRequest = .newMeeting
        return true
    }
    /// Deletes a finished meeting after its confirmation: the one shown, or a library row, which is shown first.
    @discardableResult func deleteMeeting(_ id: UUID) async -> Bool {
        guard !meetings.isOpen else { return false }
        if meetings.meeting?.id != id {
            guard let meeting = meetingLibrary.first(where: { $0.id == id }), meetings.show(meeting), meetings.meeting?.id == id else { return false }
        }
        let rows = meetingLibrary.map(\.id)
        guard await meetings.delete() else { return false }
        forgetMeeting(id)
        // The row after it, or the one before when it was last.
        let next = rows.firstIndex(of: id).flatMap { index in rows.indices.contains(index + 1) ? rows[index + 1] : index > 0 ? rows[index - 1] : nil }
        meetingsRoute = .library; meetingsFocusRequest = next.map { .row($0) } ?? .newMeeting
        return true
    }
    /// Try again after a failed save, or after a discard or delete that couldn't remove the file.
    func retryMeeting() async {
        let id = meetings.meeting?.id, removing = meetings.deletionPending
        guard await meetings.tryAgain(), removing, let id else { keepShownMeetingInLibrary(); return }
        forgetMeeting(id)
        meetingsRoute = .library; meetingsFocusRequest = .newMeeting
    }
    func closeRecoveryNotice(_ id: UUID) { closedRecoveryNotices.insert(id); meetingsFocusRequest = .firstTurn }
    func setShowingOriginalTranscription(_ showing: Bool) {
        guard showing != showingOriginalTranscription else { return }
        showingOriginalTranscription = showing
        announce(showing ? "Showing original transcription" : "Showing your spellings")
    }
    /// A saved turn in your spellings from the current dictionary.
    func meetingTurn(_ segment: MeetingSegment) -> DictionaryResult {
        meetingSpellings.turn(segment, dictionary: dictionaryMatcher, revision: dictionaryRevision)
    }
    /// What the meeting screen shows for a saved turn.
    func meetingTurnText(_ segment: MeetingSegment) -> String { showingOriginalTranscription ? segment.text : meetingTurn(segment).text }
    /// Turns the dictionary changes in the shown meeting; zero with the dictionary off or empty.
    var meetingFixedTurns: Int {
        guard let meeting = meetings.meeting, !dictionaryMatcher.isEmpty else { return 0 }
        return meeting.segments.filter { meetingTurn($0).changed }.count
    }
    /// Library rows matching a search: title, notes, and each turn as transcribed or in your spellings.
    func searchMeetings(_ query: String) -> [UUID] {
        MeetingSearch.matching(meetingLibrary, query: query, dictionary: dictionaryMatcher).map(\.id)
    }
    /// The same search off the main actor, since a library of long meetings takes seconds to search: nil once a newer
    /// search cancels it, checked between meetings.
    func findMeetings(_ query: String) async -> [UUID]? {
        guard !Task.isCancelled else { return nil }
        let library = meetingLibrary, dictionary = dictionaryMatcher
        let search = Task.detached(priority: .userInitiated) { () -> [UUID]? in
            var found: [UUID] = []
            for meeting in library {
                if Task.isCancelled { return nil }
                if !MeetingSearch.matching([meeting], query: query, dictionary: dictionary).isEmpty { found.append(meeting.id) }
            }
            return found
        }
        return await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
    }
    /// The shown meeting as Markdown for Export: your spellings, or the original transcription when asked; never both.
    func meetingMarkdown(useOriginalTranscription: Bool) -> String? {
        meetings.meeting.map { MeetingExport.markdown($0, dictionary: dictionaryMatcher, useOriginalTranscription: useOriginalTranscription) }
    }
    /// A library row's state in words: the open meeting's, or a meeting Within stopped during.
    func meetingBadge(_ meeting: Meeting) -> String? {
        if meetings.isOpen, meetings.meeting?.id == meeting.id { return meetings.phase == .paused ? "Paused" : "In progress" }
        return meeting.recovered ? "Recovered" : nil
    }
    /// What keeps a meeting from starting, in `meetingStartRefusal()`'s words, without refreshing anything; for views.
    var meetingStartBlocker: String? { meetingCaptureHolder ?? meetingReadinessRefusal }
    /// The shown meeting is held in memory only, so no other meeting starts or opens until its Try again succeeds.
    var meetingHeldMessage: String? {
        meetings.deletionPending ? MeetingController.notDeletedMessage : meetings.notSaved ? MeetingController.notSavedMessage : nil
    }
    static let meetingNotice = "I'm taking private transcribed notes of this call on my Mac."
    /// Copy notice: the sentence goes to the clipboard only on this click and is never posted anywhere by Within.
    @discardableResult func copyMeetingNotice(to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        let copied = pasteboard.setString(Self.meetingNotice, forType: .string)
        announce(copied ? "Notice copied" : "Copy failed")
        return copied
    }

    /// Hourly, on an existing folder only. Open meetings are never expired, and the one shown, which may still be
    /// saving, is left alone.
    func pruneMeetings(alsoKeeping counted: UUID? = nil) {
        guard let meetingsBase else { return }
        let upkeep = MeetingUpkeep.prune(base: meetingsBase, retention: meetingRetention, excludedFromBackup: !meetingBackups, now: Date(),
                                         keeping: Set([meetings.meeting?.id, counted].compactMap { $0 }))
        savedMeetingCount = upkeep?.saved ?? 0; meetingsUnlistable = upkeep?.unlistable ?? false
        // The library drops what was deleted.
        if (upkeep?.pruned ?? 0) > 0 { loadMeetingLibrary() }
    }
    /// Counts the meeting files without reading them, as Settings → Privacy appears and after Show in Finder.
    func refreshSavedMeetings() {
        guard !previewMode, let meetingsBase else { return }
        let count = meetingStore(meetingsBase).fileCount
        savedMeetingCount = count ?? 0; meetingsUnlistable = count == nil
    }
    /// Selects the meetings folder in Finder; nothing is opened or read. A folder removed meanwhile is recounted instead.
    func showMeetingsInFinder() {
        guard !previewMode, let meetingsBase else { return }
        let store = meetingStore(meetingsBase)
        guard store.exists else { refreshSavedMeetings(); return }
        NSWorkspace.shared.activateFileViewerSelecting([store.directory])
    }
    /// Every meeting file it can remove, after confirmation; only while the space is hidden, where no meeting is shown or saving.
    func deleteAllMeetings() {
        guard !showsMeetingsSpace, !meetings.isOpen else { return }
        guard !previewMode, let meetingsBase else { savedMeetingCount = 0; return }
        let store = meetingStore(meetingsBase)
        do {
            if store.exists { try store.removeAll() }
            savedMeetingCount = 0; meetingsUnlistable = false; meetingsMessage = ""
            announce("Saved meetings deleted")
        } catch {
            refreshSavedMeetings()
            meetingsMessage = "Some meetings couldn’t be deleted from this Mac. Try again."
            announce(meetingsMessage)
        }
    }
    // MARK: Meetings settings

    /// The meetings folder with the user's backup choice, for every store this model builds.
    private func meetingStore(_ base: URL) -> MeetingStore { MeetingStore(meetingsIn: base, excludedFromBackup: !meetingBackups) }
    /// `meetingBackups` as stored: only a real `true` includes meetings in backups.
    static func storedMeetingBackups(_ value: Any?) -> Bool { value as? Bool ?? false }
    /// Any stored value other than `true` was written after the switch was on, as it starts absent.
    static func meetingBackupsWereIncluded(_ value: Any?) -> Bool { value != nil && !storedMeetingBackups(value) }
    static let meetingBackupFailure = "The meetings folder’s backup setting couldn’t be changed."
    /// What the copy can say about Time Machine and the meetings folder.
    enum MeetingBackupStatus: Equatable {
        /// Out of Time Machine since the folder was made.
        case excluded
        case included
        /// Out of new Time Machine backups; ones made while the switch was on may keep copies.
        case excludedAfterIncluded
        /// The choice couldn't be applied to the folder, so neither is claimed.
        case unconfirmed
    }
    var meetingBackupStatus: MeetingBackupStatus {
        !meetingBackupMessage.isEmpty ? .unconfirmed : meetingBackups ? .included : meetingBackupsWereIncluded ? .excludedAfterIncluded : .excluded
    }
    /// Settings → Meetings' retention, set only by the user's choice there; expired meetings are deleted at once.
    /// `alsoKeeping` is the meeting that was shown when Settings counted, so a different meeting opened during the
    /// count can't let pruning delete one the confirmation never counted.
    func chooseMeetingRetention(_ retention: DocumentRetention, alsoKeeping counted: UUID? = nil) {
        guard showsMeetingsSpace, retention != meetingRetention else { return }
        meetingRetention = retention
        guard !previewMode else { return }
        UserDefaults.standard.set(retention.rawValue, forKey: "meetingRetention")
        pruneMeetings(alsoKeeping: counted)
    }
    /// The meeting `meetingsExpiring` leaves out of its count.
    var shownMeetingID: UUID? { meetings.meeting?.id }
    /// How many saved meetings `retention` would delete now, read from the folder off the main actor so a library
    /// not loaded yet never counts as empty. The shown meeting is kept, as pruning keeps it.
    func meetingsExpiring(under retention: DocumentRetention, now: Date = Date()) async -> Int {
        guard showsMeetingsSpace, retention.interval != nil else { return 0 }
        let keeping = meetings.meeting?.id
        let documents: [Meeting]
        if previewMode { documents = meetingLibrary } else {
            guard let meetingsBase else { return 0 }
            let store = meetingStore(meetingsBase)
            documents = await Task.detached(priority: .userInitiated) { store.loadAll(sweepingStaging: false).documents }.value
        }
        return retention.expired(documents, now: now).filter { $0 != keeping }.count
    }
    /// Settings → Meetings' backup switch, only while the space is visible.
    func setMeetingBackups(_ included: Bool) {
        guard showsMeetingsSpace, included != meetingBackups else { return }
        meetingBackups = included; meetingBackupMessage = ""
        if !included { meetingBackupsWereIncluded = true }
        guard !previewMode else { return }
        UserDefaults.standard.set(included, forKey: "meetingBackups")
        applyMeetingBackups()
    }
    /// The stored choice, applied to the folder that exists, in order. While the space is visible it goes through the
    /// controller's writer, after every save already sent, so a folder a later save creates gets it too. Try again
    /// repeats it.
    func applyMeetingBackups() {
        guard !previewMode, let meetingsBase else { return }
        let excluded = !meetingBackups, previous = meetingBackupApply
        meetingBackupApply = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let applied = showsMeetingsSpace ? await meetings.setExcludedFromBackup(excluded)
                : (try? MeetingStore(meetingsIn: meetingsBase, excludedFromBackup: excluded).applyBackupChoice()) != nil
            // A newer choice reports for itself.
            guard excluded == !meetingBackups else { return }
            meetingBackupMessage = applied ? "" : Self.meetingBackupFailure
            if !applied { announce(meetingBackupMessage) }
        }
    }
    /// Quit, logout, restart or shutdown: capture stops now, before anything awaits. The task ends once the meeting
    /// is saved (true) or its save failed (false); a second request gets the same task.
    func finishMeetingForQuit() -> Task<Bool, Never> {
        if let meetingQuit { return meetingQuit }
        meetings.stopForQuit()
        meetingQuitRequests += 1
        let quitting = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            let saved = await meetings.quit()
            meetingQuit = nil
            return saved
        }
        meetingQuit = quitting
        return quitting
    }

    // MARK: Meeting reminders

    /// Which apps use a microphone is read only while reminders are on, the space is visible and macOS is 14.2 or later.
    var meetingRemindersActive: Bool { showsMeetingsSpace && meetingReminders && meetingAppSoundSupported }
    var meetingReminder: MeetingReminderState.Reminder? { meetingWatcher.shown }
    /// No reminder is offered during any capture, a dictation's review or a shortcut change. A paused meeting is open but
    /// not capturing, so a new call is still offered.
    var meetingReminderBlocked: Bool {
        meetings.isCapturing || isRecordingNote || [.preparing, .recording, .transcribing, .recovery].contains(phase) || editingShortcut
    }
    /// What the reminder and the menu-path sheet say now; nil without a reminder.
    var meetingReminderContent: MeetingReminderContent? {
        guard meetingReminder != nil else { return nil }
        let firstTime = !zoomSoundEverIncluded
        return MeetingReminderContent(blocker: meetingHeldMessage ?? meetingStartBlocker, paused: meetings.phase == .paused,
                                      firstTime: firstTime, includesZoomSound: !firstTime && reminderIncludesZoomSound)
    }
    /// Settings → Meetings' switch, only while the space is visible. Off hides any reminder at once and stops reading.
    func setMeetingReminders(_ on: Bool) {
        guard showsMeetingsSpace, on != meetingReminders else { return }
        meetingReminders = on
        if !previewMode { UserDefaults.standard.set(on, forKey: "meetingReminders") }
        updateMeetingWatcher()
    }
    private func updateMeetingWatcher() { meetingWatcher.update(on: meetingRemindersActive) }
    private func observeMeetingWatcher() {
        meetingWatcher.captureActive = { [weak self] in self?.meetingReminderBlocked ?? true }
        meetingWatcher.pausedMeeting = { [weak self] in self?.meetings.phase == .paused }
        meetingWatcher.onChange = { [weak self] in self?.meetingReminderChanged() }
        meetingWatcherObserver = meetingWatcher.$shown.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    /// Each reminder starts with the sources setup would use and is announced; the sheet closes with it.
    private func meetingReminderChanged() {
        reminderExplaining = false
        if meetingReminder != nil {
            reminderIncludesZoomSound = meetingApp != nil
            announce("Within: \(MeetingReminderContent.title)")
        } else { meetingStartSheet = false }
        notify()
    }
    /// Start notes on the reminder. Until Zoom's sound was included in this run, it explains that first and starts
    /// nothing; otherwise it starts with the sources shown. The task ends once the start was asked for or refused.
    @discardableResult func reminderStartNotes() -> Task<Bool, Never>? {
        guard let content = meetingReminderContent, content.blocker == nil else { return nil }
        guard !content.firstTime else {
            reminderExplaining = true
            announce(MeetingReminderContent.explaining); notify()
            return nil
        }
        return meetingStartSheetDefault()
    }
    /// The first-time choice. Including Zoom's sound turns setup's switch on for this run, as turning it on there does.
    @discardableResult func reminderStart(includingZoomSound: Bool) -> Task<Bool, Never>? {
        guard let content = meetingReminderContent, content.blocker == nil else { return nil }
        if includingZoomSound && meetingAppSoundSupported { includeZoomSound = true }
        let app = includingZoomSound ? meetingApp : nil
        return Task { await startMeetingFromReminder(app) }
    }
    /// The sheet's default button, and Start notes once Zoom's sound was included: the sources shown, so never Zoom's
    /// sound before it was ever turned on.
    @discardableResult func meetingStartSheetDefault() -> Task<Bool, Never>? {
        guard let content = meetingReminderContent, content.blocker == nil else { return nil }
        let app: MeetingApp? = content.includesZoomSound ? .zoom : nil
        return Task { await startMeetingFromReminder(app) }
    }
    /// Start notes: the click is the acknowledgment, passed once. A paused meeting is finished first; a lock, sleep, user
    /// switch or quit while it saves cancels the start, since the click came before it. Within's window stays where it is,
    /// so focus stays in the call, unless notes then can't start: it comes forward on New meeting, which says why.
    @discardableResult func startMeetingFromReminder(_ app: MeetingApp?) async -> Bool {
        guard showsMeetingsSpace else { return false }
        // Refused while the reminder still shows, so it stays and says why.
        if let refusal = meetingHeldMessage ?? meetingStartRefusal() { announce(refusal); notify(); return false }
        let epoch = meetings.acknowledgmentEpoch, quits = meetingQuitRequests
        let effects = meetingWatcher.handle(.startNotes)
        guard effects.contains(where: { if case .startMeeting = $0 { return true }; return false }) else { return false }
        if meetings.phase == .paused {
            let finished = await finishMeeting()
            guard meetings.acknowledgmentEpoch == epoch, meetingQuitRequests == quits, !quittingMeeting else { return false }
            guard finished else { reminderStartFailed(nil); return false }
        }
        guard !meetings.isOpen else { return false }
        keepShownMeetingInLibrary()
        guard meetings.start(app: app, acknowledged: true) else {
            // The controller says its own refusals.
            reminderStartFailed(meetings.refusal == nil ? Self.meetingStartFailed : nil)
            return false
        }
        meetingSetupFailure = nil; showingOriginalTranscription = false
        meetingsRoute = .meeting; meetingsFocusRequest = .notes
        reminderStartEpoch = epoch
        return true
    }
    /// After the reminder closed, notes didn't start: Within comes forward on New meeting, which shows why, or on the
    /// meeting still open.
    private func reminderStartFailed(_ failure: String?, announcing: Bool = true) {
        if !meetings.isOpen { meetingSetupFailure = failure; meetingsRoute = .setup }
        if announcing, let failure { announce(failure) }
        notify()
        showMeetings?()
    }
    /// Once a meeting the reminder started has closed: if it never started, for a reason other than a lock, sleep, user
    /// switch or quit, Within says so as for a refusal. Called as the meeting changes; native checks call it directly.
    func reminderStartClosed(failure: String?) {
        guard let epoch = reminderStartEpoch, !meetings.isOpen else { return }
        reminderStartEpoch = nil
        guard let failure, epoch == meetings.acknowledgmentEpoch, !quittingMeeting else { return }
        // A save that failed was said already.
        reminderStartFailed(failure, announcing: meetings.startFailure != nil)
    }
    func reminderSnooze() { meetingWatcher.handle(.snooze) }
    func reminderDismiss() { meetingWatcher.handle(.dismiss) }
    /// The sources line's link: this start only.
    func toggleReminderZoomSound() {
        guard meetingReminderContent?.firstTime == false else { return }
        reminderIncludesZoomSound.toggle()
        notify()
    }
    /// Opens the paused meeting, or what keeps notes from starting. The reminder stays until one of its own actions.
    func reminderShowPausedMeeting() { showMeetings?() }
    func reminderOpenWithin() { if meetingHeldMessage != nil { showMeetings?() } else { showMain?() } }
    /// The menu path: Within comes forward with the reminder's full text in a sheet. Only the sheet's buttons start anything.
    func openMeetingStartSheet() {
        guard showsMeetingsSpace, meetingReminder != nil else { return }
        meetingStartSheet = true
        showWindow?()
        notify()
    }
    func closeMeetingStartSheet() {
        guard meetingStartSheet else { return }
        meetingStartSheet = false
        notify()
    }
    /// Another dialog already covers Within's window, so the sheet can't show: nothing starts, and it says why.
    func meetingStartSheetUnavailable() {
        guard meetingStartSheet else { return }
        meetingStartSheet = false
        announce(Self.meetingStartSheetBlocked); notify()
    }

    // MARK: Meeting capsule and status menu

    /// The capsule shows while a meeting is open and Within isn't the active app.
    func meetingCapsuleShown(appIsActive: Bool) -> Bool { !appIsActive && meetingCapsuleContent != nil }
    /// What the capsule says now: nil unless a meeting is open. A pause is described from its stretch, never as a call's end.
    var meetingCapsuleContent: MeetingCapsuleContent? {
        guard showsMeetingsSpace, meetings.isOpen, let meeting = meetings.meeting else { return nil }
        let phase = meetings.phase, elapsed = meetings.elapsed, app = meeting.appName
        let notHearing = phase == .recording && [.quiet, .lost].contains(meetings.sourceStates[.others])
        let sources = meetings.sourceStates[.others] != nil ? "Transcribing: your microphone + \(app)’s sound" : "Transcribing: your microphone only"
        let (title, spoken): (String, String) = switch phase {
        case .preparing: ("Meeting · starting…", "Meeting notes starting")
        case .recording: notHearing ? ("Meeting · not hearing \(app)", "\(meetings.homeStatus), not hearing \(app)")
            : ("Meeting · \(MeetingTime.short(elapsed))", "\(meetings.homeStatus), \(MeetingTime.spoken(elapsed))")
        case .paused: ("Meeting paused", "\(meetings.homeStatus) at \(MeetingTime.spoken(elapsed))")
        case .pausing: ("Meeting · pausing…", meetings.homeStatus)
        case .finishing: ("Meeting · finishing…", meetings.homeStatus)
        case .discarding, .idle, .finished: ("Meeting · discarding…", meetings.homeStatus)
        }
        let symbol = phase == .paused ? "pause.circle" : notHearing ? "speaker.slash" : meetings.listening ? "mic.fill" : "mic.slash"
        let expansion: MeetingCapsuleContent.Expansion?
        if meetingDictationRefused { expansion = .dictationRefused }
        else if let reason = meetingPauseReason { expansion = .paused(reason) }
        else if phase == .recording, elapsed - (meeting.stretches.last?.start ?? 0) < 60 { expansion = .firstMinute }
        else { expansion = nil }
        let finish: String? = switch (phase, expansion) {
        case (.paused, .paused?): "Finish"
        case (.paused, .dictationRefused?): "Finish meeting"
        default: nil
        }
        return MeetingCapsuleContent(title: title, spokenTitle: spoken, symbol: symbol, warning: notHearing, sources: sources, expansion: expansion,
                                     action: meetings.listening ? .pause : phase == .paused ? .resume : nil,
                                     resumeTitle: meetings.needsAcknowledgment ? "Resume…" : "Resume", resumeBlocker: phase == .paused ? meetingStartBlocker : nil,
                                     finishTitle: finish)
    }
    /// Why a paused meeting paused, from its last stretch, when Within paused it; a call's end is never described here.
    var meetingPauseReason: String? {
        guard meetings.phase == .paused, let meeting = meetings.meeting, let ended = meeting.stretches.last?.ended, ended != .callEnded else { return nil }
        return MeetingWords.pauseReason(ended, appName: meeting.appName)
    }
    /// The status menu's meeting lines: the time, its spoken form, and what the meeting is doing.
    var meetingMenuLines: (title: String, spoken: String, detail: String)? {
        guard showsMeetingsSpace, meetings.isOpen else { return nil }
        let elapsed = meetings.elapsed
        let spoken = meetings.phase == .paused ? "\(meetings.homeStatus) at \(MeetingTime.spoken(elapsed))" : "\(meetings.homeStatus), \(MeetingTime.spoken(elapsed))"
        // While Resume Meeting is unavailable, why.
        let detail = meetings.listening ? MeetingWords.muteHint : (meetings.phase == .paused ? meetingStartBlocker : nil) ?? meetingPauseReason ?? meetings.homeStatus
        return ("Meeting · \(MeetingTime.short(elapsed))", spoken, detail)
    }
    /// Pause from the capsule or the status menu.
    func pauseOpenMeeting() { meetings.pause() }
    /// Resume from outside the meeting screen. When the call may have changed, the screen's acknowledgment is shown
    /// instead, since only it can give one; nothing resumes.
    func resumeOpenMeeting() {
        guard meetings.phase == .paused else { return }
        guard meetings.needsAcknowledgment else { resumeMeeting(acknowledged: false); return }
        showMeetings?()
        meetingsFocusRequest = .acknowledgment
    }
    @discardableResult func finishOpenMeeting() -> Task<Bool, Never> { Task { await finishMeeting() } }
    /// Within forward on the Meetings space: the open meeting, or the library with a recovered one to review.
    func showOpenMeeting() { if showsMeetingsSpace { showMeetings?() } }

    // MARK: Updates

    func installUpdate() {
        guard !previewMode, let feed = availableUpdate?.appcastURL, readyToInstallUpdate else { return }
        if updateInstaller == nil {
            let installer = UpdateInstaller()
            installer.readyToRelaunch = { [weak self] in self?.readyToInstallUpdate == true }
            updateInstaller = installer
        }
        updateInstaller?.present(feed: feed)
    }

    func setAutomaticUpdateChecks(_ enabled: Bool) {
        automaticUpdateChecks = enabled
        guard !previewMode else { return }
        UserDefaults.standard.set(enabled, forKey: "automaticUpdateChecks")
        runAutomaticUpdateCheckIfDue()
    }
    func checkForUpdates(automatic: Bool = false) {
        guard !previewMode, !checkingForUpdates else { return }
        checkingForUpdates = true
        // Automatic checks record their attempt timestamp immediately so a network/HTTP error honors the
        // weekly consent instead of retrying hourly. Manual checks can always be retried on demand.
        if automatic { UserDefaults.standard.set(Date(), forKey: "lastUpdateCheck") }
        Task { [weak self] in
            guard let self else { return }
            let result = await UpdateChecker.check(currentBuild: currentBuild)
            checkingForUpdates = false
            // Don't overwrite a known available update when offline or unavailable.
            if result == .unavailable {
                if case .available = updateResult { /* keep known available release visible */ }
                else { updateResult = .unavailable }
            } else {
                updateResult = result
                UserDefaults.standard.set(Date(), forKey: "lastUpdateCheck")
            }
            if !automatic { announce(updateSummary) }
        }
    }
    private func runAutomaticUpdateCheckIfDue() {
        let last = UserDefaults.standard.object(forKey: "lastUpdateCheck") as? Date
        guard UpdateCheck.automaticCheckDue(enabled: automaticUpdateChecks, lastCheck: last, now: Date()) else { return }
        checkForUpdates(automatic: true)
    }
    var updateSummary: String {
        switch updateResult {
        case nil: return checkingForUpdates ? "Checking for updates…" : "Not checked yet."
        case .upToDate: return "Within is up to date (build \(currentBuild))."
        case .available(let release): return "\(release.title) is available."
        case .noReleases: return "No builds have been published yet."
        case .unavailable: return "Couldn’t check for updates. Try again later."
        }
    }

    // MARK: Voice notes

    @discardableResult func newNote() -> UUID {
        let note = Note(created: Date())
        notes.insert(note, at: 0); selectedNoteID = note.id; persistNote(note)
        return note.id
    }
    func updateNote(_ id: UUID, title: String? = nil, body: String? = nil) {
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        if let title { notes[index].title = title }
        if let body { notes[index].body = body }
        notes[index].modified = Date()
        scheduleNoteSave(id)
    }
    /// Typing saves about a second after the last change instead of on every keystroke.
    private func scheduleNoteSave(_ id: UUID) {
        noteSaveTasks[id]?.cancel()
        savingNoteIDs.insert(id)
        noteSaveTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            noteSaveTasks[id] = nil
            savingNoteIDs.remove(id)
            if let note = notes.first(where: { $0.id == id }) { persistEdited(note) }
        }
    }
    /// While recording, an edit save keeps the confirmed live words so it never undoes a checkpoint.
    @discardableResult private func persistEdited(_ note: Note) -> Bool {
        var copy = note
        let includesLive = recordingNoteID == note.id && !liveConfirmed.isEmpty
        if includesLive { copy.body = NoteText.appending(liveConfirmed, to: note.body) }
        let saved = persistNote(copy)
        if saved && includesLive { noteCheckpointed = true }
        return saved
    }
    func flushNoteEdits() {
        for (id, task) in noteSaveTasks {
            task.cancel()
            savingNoteIDs.remove(id)
            if let note = notes.first(where: { $0.id == id }) { persistEdited(note) }
        }
        noteSaveTasks.removeAll()
    }
    func deleteNote(_ id: UUID) {
        guard recordingNoteID != id else { notesMessage = "Stop recording before deleting this note."; return }
        // Remove the file first: a failed delete keeps the note, and its save state, on screen.
        if !previewMode {
            do { try notesStore?.delete(id) } catch { notesMessage = "This note couldn’t be deleted from disk."; announce(notesMessage); return }
        }
        noteSaveTasks[id]?.cancel(); noteSaveTasks[id] = nil; savingNoteIDs.remove(id)
        notes.removeAll { $0.id == id }; unsavedNoteIDs.remove(id)
        if selectedNoteID == id { selectedNoteID = notes.first?.id }
        if unsavedNoteIDs.isEmpty { updateInstaller?.resumeIfReady() }
        announce("Note deleted")
    }
    private func refuseDictationDuringNote() {
        message = "Stop your note recording to dictate."; notify(); announce(message)
    }
    private func refuseDictationDuringMeeting() {
        message = Self.meetingDictationRefusal
        // The capsule says so for a few seconds; previews keep it until they are configured again.
        meetingDictationRefused = true; dictationRefusalReset?.cancel()
        if !previewMode {
            dictationRefusalReset = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.dictationRefusalShown)
                guard let self, !Task.isCancelled else { return }
                meetingDictationRefused = false; notify()
            }
        }
        notify(); announce(message)
    }
    private func loadNotes() {
        guard let notesStore else { return }
        let loaded = notesStore.loadAll()
        notes = loaded.documents
        if loaded.unlistable {
            notesMessage = "Your saved notes folder couldn’t be opened on this Mac. Notes were left untouched."
        } else if loaded.unreadable > 0 {
            notesMessage = "\(loaded.unreadable) saved note(s) couldn’t be read and were left untouched."
        }
    }
    @discardableResult private func persistNote(_ note: Note) -> Bool {
        savingNoteIDs.remove(note.id)
        guard !previewMode, let notesStore else { return true }
        do {
            try notesStore.save(note); notesMessage = ""; unsavedNoteIDs.remove(note.id)
            if unsavedNoteIDs.isEmpty { updateInstaller?.resumeIfReady() }
            return true
        } catch {
            notesMessage = Self.noteSaveFailure; unsavedNoteIDs.insert(note.id); return false
        }
    }
    /// Before quitting or installing an update: one more attempt for every note whose last write failed.
    /// Returns true when nothing is left unsaved.
    func retryUnsavedNotes() -> Bool {
        for id in unsavedNoteIDs { if let note = notes.first(where: { $0.id == id }) { persistEdited(note) } else { unsavedNoteIDs.remove(id) } }
        return unsavedNoteIDs.isEmpty
    }
    /// An explicit retry after a failed write; announces the result either way.
    func retrySavingNote(_ noteID: UUID) {
        guard let note = notes.first(where: { $0.id == noteID }) else { return }
        noteSaveTasks[noteID]?.cancel(); noteSaveTasks[noteID] = nil
        announce(persistEdited(note) ? "Note saved on this Mac" : notesMessage)
    }

    /// Records into one note. Text is committed when recording stops for any reason,
    /// and a disk checkpoint including confirmed live text is written every ten seconds.
    func startNoteRecording(_ noteID: UUID) {
        stopMicrophoneTest()
        guard !isQuitting, !editingShortcut, !insertingLast, !isRecordingNote, notes.contains(where: { $0.id == noteID }) else { return }
        guard !meetings.isOpen else { notesMessage = Self.meetingNoteRefusal; announce(notesMessage); return }
        clearPillOutcome()
        // The full refresh keeps the device list current, so an unplugged microphone is named before Record fails.
        refreshPermissions()
        guard canStart else {
            notesMessage = phase == .recovery ? "Review your pending dictation first." : modelBusy || workerBusy ? readinessWaitMessage
                : !modelInstalled || !microphoneAllowed ? "Finish setup before recording." : !selectedInputAvailable ? "Your selected microphone is unavailable." : "Check the local speech model in Settings."
            announce(notesMessage); return
        }
        guard let id = session.begin() else { return }
        meetingWatcher.captureStarted()
        recordingNoteID = noteID; isPracticeSession = false; pendingNoteGap = nil; noteCheckpointed = false
        liveConfirmed = ""; liveVolatile = ""; notesMessage = ""
        target?.stopObserving(); target = nil; fromHoldShortcut = false; audioFlowing = false
        workerBusy = true; message = "Preparing local speech…"; elapsed = 0; level = 0
        notify()
        worker = Task { [weak self] in
            guard let self else { return }
            var text = ""
            do {
                try await speech.prepare(directory: await store.directory, manifest: manifest)
                lastModelCheck = "passed"
                try Task.checkCancellation(); guard session.isCurrent(id) else { throw CancellationError() }
                // The microphone starts before the decoder, as in dictation, so opening words wait in the ring.
                let ring = try capture.start(deviceUID: microphoneUID, channelIndex: microphoneChannel, limits: .note)
                let rate = capture.sampleRate
                guard session.recording(id) else { capture.stop(); throw CancellationError() }
                message = "Starting microphone…"; notify()
                startNotePulse(ring: ring, sampleRate: rate, id: id)
                try await speech.begin()
                try Task.checkCancellation(); guard session.isCurrent(id) else { throw CancellationError() }
                let onNoteUpdate: @Sendable (String, String) -> Void = { [weak self] confirmed, volatile in
                    Task { @MainActor in self?.noteLiveUpdate(id: id, noteID: noteID, confirmed: confirmed, volatile: volatile) }
                }
                text = try await speech.consume(ring, sampleRate: rate, onUpdate: onNoteUpdate)
                capture.stop(); pulse?.cancel(); pulse = nil
                if ring.status == 2 { pendingNoteGap = pendingNoteGap ?? "Paused because speech processing fell behind" }
                if ring.status == 3 { pendingNoteGap = pendingNoteGap ?? "Paused at the recording limit" }
            } catch {
                capture.stop(reusingStoppedEngine: false); pulse?.cancel(); pulse = nil
                await speech.cancel()
                if error is IntegrityError { invalidateModelVerification() }
                if case SpeechFailure.partial(let partial) = error {
                    text = partial; pendingNoteGap = pendingNoteGap ?? "Paused after a speech processing error"
                } else if !(error is CancellationError) {
                    notesMessage = "Recording stopped. Check the microphone and local model, then record again."
                }
            }
            let commit = commitNoteRecording(noteID: noteID, text: text)
            if session.isCurrent(id) { session.finish(id) }
            recordingNoteID = nil; liveConfirmed = ""; liveVolatile = ""; level = 0
            // Keep a specific reason (canceled, no audio) instead of claiming words were saved.
            if commit == .saved { message = "Your note is saved on this Mac."; announce("Note recording stopped and saved") }
            else if commit == .notSaved {
                message = "Your words are in the note, but it couldn’t be saved on this Mac."
                announce("Note recording stopped. The note couldn’t be saved. Choose Try again before quitting.")
            } else if !message.localizedCaseInsensitiveContains("canceled") {
                message = notesMessage.isEmpty ? "No speech was added to the note." : "Note recording stopped. Microphone off."
                announce(notesMessage.isEmpty ? message : notesMessage)
            }
            if unloadAfterSession { await speech.unload(); capture.preventReuse(); unloadAfterSession = false }
            workerBusy = false; worker = nil; notify()
        }
    }
    private func noteLiveUpdate(id: UUID, noteID: UUID, confirmed: String, volatile: String) {
        guard session.isCurrent(id), recordingNoteID == noteID else { return }
        liveConfirmed = confirmed; liveVolatile = volatile
        guard ContinuousClock.now >= lastNoteCheckpoint.advanced(by: .seconds(10)),
              var checkpoint = notes.first(where: { $0.id == noteID }) else { return }
        // Disk-only checkpoint so a crash keeps confirmed words; the in-memory body stays the user's.
        lastNoteCheckpoint = .now
        checkpoint.body = NoteText.appending(confirmed, to: checkpoint.body)
        checkpoint.modified = Date()
        if persistNote(checkpoint) { noteCheckpointed = true }
    }
    enum NoteCommit { case nothingAdded, saved, notSaved }
    @discardableResult private func commitNoteRecording(noteID: UUID, text: String) -> NoteCommit {
        guard let index = notes.firstIndex(where: { $0.id == noteID }) else { return .nothingAdded }
        let editPending = noteSaveTasks[noteID] != nil
        let hadCheckpoint = noteCheckpointed
        noteCheckpointed = false
        noteSaveTasks[noteID]?.cancel(); noteSaveTasks[noteID] = nil; savingNoteIDs.remove(noteID)
        guard !TranscriptFormatting.clean(text).isEmpty else {
            // No speech survived, but a typed edit or an earlier live checkpoint may be on disk: reconcile now so disk matches UI.
            pendingNoteGap = nil
            // Keep a capture error visible: a successful write of the reconciled body must not clear it.
            let captureMessage = notesMessage
            if editPending || hadCheckpoint {
                guard persistNote(notes[index]) else { return .notSaved }
                notesMessage = captureMessage
            }
            return .nothingAdded
        }
        var body = NoteText.appending(text, to: notes[index].body)
        if let gap = pendingNoteGap, !TranscriptFormatting.clean(text).isEmpty { body += "\n\n" + NoteText.gapMarker(reason: gap) }
        pendingNoteGap = nil
        notes[index].body = body; notes[index].modified = Date()
        return persistNote(notes[index]) ? .saved : .notSaved
    }
    private func startNotePulse(ring: AudioRing, sampleRate: Double, id: UUID) {
        pulse?.cancel()
        let started = ContinuousClock.now
        pulse = Task { [weak self] in
            var lastSampleCount: UInt64 = 0
            var lastAudioProgress = started
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, session.isCurrent(id), phase == .recording else { return }
                level = min(1, ring.level * 7); elapsed = Double(ring.samplesCaptured) / sampleRate
                if ring.samplesCaptured != lastSampleCount { lastSampleCount = ring.samplesCaptured; lastAudioProgress = .now }
                if !audioFlowing, ring.samplesCaptured > 0 {
                    audioFlowing = true; message = "Recording your note"; announce("Note recording started"); playCue(start: true)
                }
                if !audioFlowing, ContinuousClock.now >= started.advanced(by: .seconds(5)) {
                    notesMessage = "No audio arrived from the microphone. Check the selected input and try again."
                    stop(cause: .noAudio); return
                }
                if audioFlowing, ContinuousClock.now >= lastAudioProgress.advanced(by: .seconds(5)) {
                    pendingNoteGap = "Paused because the microphone stopped sending audio"; stop(cause: .audioStalled); return
                }
                if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
                    pendingNoteGap = "Paused because microphone access changed"; stop(cause: .microphonePermission); return
                }
                if ring.status != 0 { stop(cause: ring.status == 2 ? .bufferOverflow : .durationLimit); return }
            }
        }
    }

    static let unreadableHistory = "Within couldn’t read the history an earlier version saved on this Mac, so nothing changed. Try again in a moment."

    /// Dictations a retention would remove right now; confirmations show and recheck this count.
    func historyRemovalCount(for retention: HistoryRetention) -> Int {
        history.count - HistoryPolicy.prune(history, now: Date(), retention: retention).count
    }
    /// Records that the current history choice was made or confirmed by the person; the one-time question goes away.
    func confirmHistoryChoice() {
        historyNeedsReconfirmation = false
        if persistPreferences { UserDefaults.standard.set(true, forKey: "historyChoiceConfirmed") }
    }
    /// Setup shows History as Off until a period is picked. Finishing it records that Off when nothing was ever chosen,
    /// so Home doesn't ask again. A history file an earlier install left behind is never removed this way:
    /// Home asks about it instead.
    func recordHistoryOffIfUnchosen() {
        guard historyRetention == nil, historyStore.map({ $0.fileExists == false }) ?? true else { return }
        historyRetention = .off
        confirmHistoryChoice()
        if !previewMode { UserDefaults.standard.set(HistoryRetention.off.rawValue, forKey: "historyRetention") }
    }
    /// Before the first history choice, reads a history file an earlier install left, so the choice can count what it
    /// would delete. False when that file exists but can't be read, or its presence can't be told: then no choice applies.
    func prepareFirstHistoryChoice() -> Bool {
        guard historyRetention == nil, !previewMode, let historyStore else { return true }
        switch historyStore.fileExists {
        case false?: return true
        case nil: return false
        case true?:
            guard let stored = try? historyStore.load() else { return false }
            history = stored; return true
        }
    }
    /// Does nothing when a history file an earlier install left can't be read, or while the active history file is
    /// unreadable: choosing a retention (including Off) must never silently delete an unreadable file.
    func chooseHistoryRetention(_ retention: HistoryRetention) {
        guard !historyUnreadable, prepareFirstHistoryChoice() else {
            historyMessage = Self.unreadableHistory; announce(historyMessage); return
        }
        confirmHistoryChoice()
        historyRetention = retention
        if retention == .off { clearLastDictationChange(); clearRecentDictation(); historyRemovalEpoch &+= 1 }
        if persistPreferences { UserDefaults.standard.set(retention.rawValue, forKey: "historyRetention") }
        if retention == .off {
            history = []
            if !previewMode, let historyStore {
                do {
                    try historyStore.removeAll()
                    historyMessage = ""; historyUnsaved = false; historyDeletionPending = false; historyUnreadable = false
                    refreshHistorySetAsideCount()
                    updateInstaller?.resumeIfReady()
                } catch {
                    historyUnsaved = true; historyDeletionPending = true
                    historyMessage = "History is off, but previously saved dictations couldn’t be removed from this Mac yet. Try again."
                    announce(historyMessage)
                }
            }
            return
        }
        pruneHistory()
    }
    func pruneHistory() {
        guard !historyUnreadable, let retention = historyRetention else { return }
        if retention == .off {
            if historyDeletionPending { retryDeletingHistory() }
            return
        }
        let pruned = HistoryPolicy.prune(history, now: Date(), retention: retention)
        // A write that failed earlier is retried here too, hourly.
        guard pruned != history || historyUnsaved else { return }
        history = pruned; persistHistory()
    }
    func retryDeletingHistory() {
        guard !historyUnreadable else { return }
        guard !previewMode, let historyStore else { historyDeletionPending = false; historyUnsaved = false; return }
        do {
            try historyStore.removeAll()
            historyMessage = ""; historyUnsaved = false; historyDeletionPending = false; historyUnreadable = false
            refreshHistorySetAsideCount()
            updateInstaller?.resumeIfReady()
            announce("Saved history removed")
        } catch {
            historyUnsaved = true; historyDeletionPending = true
            historyMessage = "History is off, but previously saved dictations couldn’t be removed from this Mac yet. Try again."
            announce(historyMessage)
        }
    }
    func retryLoadingHistory() {
        guard historyUnreadable else { return }
        loadHistory()
        announce(historyUnreadable ? historyMessage : "History loaded")
    }
    /// Sets the unreadable history file aside under a unique owner-only name in the same folder and starts empty.
    /// Set-aside copies remain visible in History so they can be inspected or explicitly removed (and Clear history removes them too).
    func startFreshHistory() {
        guard historyUnreadable else { return }
        if !previewMode, let historyStore {
            do { try historyStore.setAside() }
            catch {
                historyMessage = "Your history file couldn’t be moved aside. It was left untouched."
                announce(historyMessage); return
            }
        }
        historyUnreadable = false; historyUnsaved = false; history = []
        refreshHistorySetAsideCount()
        historyMessage = "Started a fresh history. The unreadable copy was kept in your History folder until you delete it or clear history."
        updateInstaller?.resumeIfReady()
        announce("Started a fresh history")
    }
    func removeUnreadableHistoryCopies() {
        guard !previewMode, let historyStore else { historySetAsideCount = 0; return }
        do {
            try historyStore.removeSetAsideFiles()
            refreshHistorySetAsideCount()
            historyMessage = "Removed unreadable history copies."
            announce(historyMessage)
        } catch {
            refreshHistorySetAsideCount()
            historyMessage = "Unreadable history copies couldn’t be removed from this Mac. Check the folder in Finder."
            announce(historyMessage)
        }
    }
    private func refreshHistorySetAsideCount() {
        guard !previewMode, let historyStore else { return }
        historySetAsideCount = historyStore.setAsideFiles().count
    }
    func showHistoryInFinder(setAside: Bool = false) {
        guard !previewMode, let urls = historyStore?.shownInFinder(setAside: setAside), !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
    /// Delete and Clear write the file first, so a failed write leaves the entry both on screen and on disk.
    func deleteHistoryEntry(_ id: UUID) {
        guard !historyUnreadable else { return }
        guard writeHistory(history.filter { $0.id != id }) else { return }
        clearLastDictationChange(); clearRecentDictation(); historyRemovalEpoch &+= 1; announce("Dictation deleted from history")
    }
    func clearHistory() {
        if historyDeletionPending { retryDeletingHistory(); return }
        guard !historyUnreadable else { return }
        if !previewMode, let historyStore {
            do {
                try historyStore.removeAll()
                historyMessage = ""; historyUnsaved = false; historyDeletionPending = false
                refreshHistorySetAsideCount()
                updateInstaller?.resumeIfReady()
            } catch {
                historyMessage = "History couldn’t be changed on this Mac. Nothing was removed."
                announce(historyMessage); return
            }
        }
        history = []
        clearLastDictationChange(); clearRecentDictation(); historyRemovalEpoch &+= 1; announce("History cleared")
    }
    /// Writes `entries` and only then shows them; false, with nothing changed, when the write fails.
    private func writeHistory(_ entries: [HistoryEntry]) -> Bool {
        guard !historyUnreadable else { return false }
        if !previewMode, let historyStore {
            do {
                try historyStore.save(entries); historyMessage = ""; historyUnsaved = false; historyDeletionPending = false
                refreshHistorySetAsideCount()
                updateInstaller?.resumeIfReady()
            } catch { historyMessage = "History couldn’t be changed on this Mac. Nothing was removed."; announce(historyMessage); return false }
        }
        history = entries; return true
    }
    func copyHistoryEntry(_ entry: HistoryEntry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        historyMessage = pasteboard.setString(entry.text, forType: .string) ? "Copied. Your clipboard may sync through macOS." : "Copy failed."
        announce(historyMessage)
    }
    private func loadHistory() {
        // Without an explicit choice, the history file is neither read nor changed.
        // Leftover staging files go even before a choice: they aren't the history file, and may hold old words.
        try? historyStore?.removeLeftovers()
        refreshHistorySetAsideCount()
        guard let historyStore, let retention = historyRetention else { return }
        do {
            let stored = try historyStore.load()
            historyUnreadable = false
            history = HistoryPolicy.prune(stored, now: Date(), retention: retention)
            if retention == .off, !stored.isEmpty || historySetAsideCount > 0 {
                do { try historyStore.removeAll(); historyDeletionPending = false; historyUnsaved = false; historyMessage = ""; refreshHistorySetAsideCount() }
                catch {
                    historyDeletionPending = true; historyUnsaved = true
                    historyMessage = "History is off, but previously saved dictations couldn’t be removed from this Mac yet. Try again."
                }
            } else if history != stored {
                persistHistory()
            } else {
                historyMessage = ""
            }
        } catch {
            historyUnreadable = true
            historyMessage = "Saved history couldn’t be read and was left untouched. Try again, show it in Finder, or start a fresh history."
        }
    }
    private func persistHistory() {
        // Never touch disk or flip `historyUnsaved` while the existing file is unreadable.
        guard !historyUnreadable else { return }
        guard !previewMode, let historyStore else { return }
        do {
            try historyStore.save(history); historyMessage = ""; historyUnsaved = false; historyDeletionPending = false
            updateInstaller?.resumeIfReady()
        } catch { historyUnsaved = true; historyMessage = "History couldn’t be saved on this Mac. Your dictation wasn’t affected." }
    }
    /// Confirmed insertions, words kept for review and explicit Copy reach history, with the app's name and what
    /// happened. Practice and canceled words never do; Discard removes what review kept. The original transcription
    /// isn't saved.
    func recordHistory(_ text: String, practice: Bool, app: String? = nil, outcome: HistoryOutcome? = nil, dictation: UUID? = nil) {
        guard !practice, let retention = historyRetention, retention.keepsHistory else { return }
        guard !historyUnreadable else { return }
        // A 7-day choice an untouched earlier setup made, not yet confirmed, keeps working as it did: no app names, and
        // nothing saved before an explicit action.
        if historyNeedsReconfirmation && outcome == .review { return }
        let app = historyNeedsReconfirmation ? nil : app
        history = HistoryPolicy.adding(text, at: Date(), to: history, retention: retention, app: app, outcome: outcome, dictation: dictation)
        persistHistory()
    }
    /// Copy or Return on words review kept: updates their entry in place, or adds one if there's none.
    private func resolveHistory(_ dictation: UUID, to outcome: HistoryOutcome, text: String, app: String?, practice: Bool) {
        guard !practice, let retention = historyRetention, retention.keepsHistory else { return }
        guard !historyUnreadable else { return }
        history = HistoryPolicy.resolving(dictation, to: outcome, text: text, app: historyNeedsReconfirmation ? nil : app, at: Date(),
                                          in: history, retention: retention)
        persistHistory()
    }
    /// Removes the entry review kept for a dictation, writing the file first: false, and nothing changed, if it can't.
    /// When the existing file is unreadable, leaves disk untouched and returns true so in-memory review words can still discard.
    @discardableResult func forgetReview(of dictation: UUID) -> Bool {
        guard !historyUnreadable else { return true }
        let kept = HistoryPolicy.removingReview(of: dictation, from: history)
        guard kept.count != history.count || historyUnsaved else { return true }
        if !previewMode, let historyStore {
            do { try historyStore.save(kept); historyUnsaved = false }
            catch { return false }
        }
        history = kept; return true
    }
    /// How many dictations wait for review, pending and earlier, for the quit question.
    var wordsWaitingCount: Int { heldWords.count + (phase == .recovery ? 1 : 0) }
    /// How many waiting dictations have a saved, unexpired review entry in History holding the words now showing.
    var waitingWordsInHistory: Int {
        guard effectiveRetention.keepsHistory else { return 0 }
        let live = HistoryPolicy.prune(history, now: Date(), retention: effectiveRetention)
        var waiting = heldWords.map { (id: $0.sessionID, text: $0.text, practice: $0.practice) }
        if phase == .recovery, let id = session.id { waiting.append((id, pendingText, isPracticeSession)) }
        return waiting.filter { item in
            !item.practice && live.contains { $0.dictation == item.id && $0.outcome == .review && $0.text == item.text }
        }.count
    }
    /// What the quit question says about History, or nil when nothing waiting is kept there.
    var reviewQuitNote: String? {
        guard wordsWaitingCount > 0, effectiveRetention.keepsHistory else { return nil }
        if historyUnsaved { return "History couldn’t be saved recently, so these words may not be there after you quit." }
        let kept = waitingWordsInHistory
        if kept == 0 { return nil }
        if kept == wordsWaitingCount { return "Your History keeps a copy, marked “Kept for review”." }
        return "\(kept) of \(wordsWaitingCount) are kept in your History, marked “Kept for review”; the others will be discarded."
    }
    private func notify() {
        updateInstaller?.resumeIfReady()
        // While a meeting is open, even paused, dictation isn't ready, so nothing says it is.
        if phase == .ready, !workerBusy, !modelBusy, message == readinessWaitMessage, !meetings.isOpen {
            message = canStartDictation ? "Ready when you are. Microphone off." : !modelVerified ? modelMessage : "Check your microphone and permissions in Settings."
            announce(message)
        }
        stateChanged?()
    }
    func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
    private func installLifecycleObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.cancelForBoundary() } })
        // Its own handler, so a meeting's gap says the user switched rather than the Mac slept.
        observers.append(workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelForBoundary(.userSwitched) }
        })
        for name in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.didWakeNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.boundaryEnded(); self?.warmModelIfNeeded() }
            })
        }
        // Logout, restart or shutdown: an alert would wait while capture runs, so capture stops now and the meeting is
        // finished and saved. If the logout is canceled, Within stays open with the meeting finished.
        observers.append(workspace.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.meetingNeedsSaveToQuit else { return }
                _ = self.finishMeetingForQuit()
            }
        })
        // A clock change can expire the latest dictation before its timer does; Home stops showing it at once.
        clockObserver = NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.recentDictation?.isExpired(at: Date()) == true else { return }
                self.clearRecentDictation()
            }
        }
        // Refresh Home ("Today") and History ("TODAY") after midnight.
        observers.append(NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        })
        // The name of the unlock notification is UNVERIFIED; wake and becoming active again also announce.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenUnlocked), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
        observers.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                if let target = self.target, app.processIdentifier != target.application.processIdentifier { target.markFocusChanged() }
                // Insert Last Dictation's field too: a switch away and back during its write stops it, as for dictation.
                if let target = self.insertLastTarget, app.processIdentifier != target.application.processIdentifier { target.markFocusChanged() }
                // Switching apps, even with Command-Tab, ends a wait for a field in the app that was in front.
                if let pending = self.pendingCapture, app.processIdentifier != pending.app.processIdentifier { self.pendingCapture = nil }
                // A paste with no field to watch is off once another app comes to the front, even if the first comes back.
                if let plan = self.pasteWithoutField, app.processIdentifier != plan.app.processIdentifier { self.pasteWithoutFieldLeft = true }
                if let pid = self.insertLastPasteApp, app.processIdentifier != pid { self.insertLastPasteLeft = true }
                // Switching to a text editor often immediately precedes the shortcut.
                // Refresh the picker and login-item UI when Within becomes frontmost.
                if app.processIdentifier == ProcessInfo.processInfo.processIdentifier { self.refreshPermissions() }
                else {
                    self.refreshCapturePermissions(mayRegisterShortcut: true)
                    ChromiumApps.prewarm(app)
                }
            }
        })
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenLocked), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        memoryPressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        memoryPressure?.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let event = self.memoryPressure?.data else { return }
                let critical = event.contains(.critical)
                let warning = event.contains(.warning)
                self.underMemoryPressure = critical || warning
                if critical {
                    self.memoryWarningUnloadTask?.cancel(); self.memoryWarningUnloadTask = nil
                    self.requestUnload()
                } else if warning {
                    // On 8 GB Macs, routine browser memory warnings shouldn't evict the model immediately:
                    // wait 60 seconds idle under warning before unloading, and cancel if pressure returns to normal.
                    if self.memoryWarningUnloadTask == nil {
                        self.memoryWarningUnloadTask = Task { [weak self] in
                            try? await Task.sleep(for: .seconds(60))
                            guard let self, !Task.isCancelled, self.underMemoryPressure else { return }
                            self.memoryWarningUnloadTask = nil
                            self.requestUnload()
                        }
                    }
                } else {
                    self.memoryWarningUnloadTask?.cancel(); self.memoryWarningUnloadTask = nil
                }
            }
        }
        memoryPressure?.resume()
    }
    @objc private func screenLocked() { cancelForBoundary() }
    @objc private func screenUnlocked() {
        boundaryEnded()
        warmModelIfNeeded()
    }
    private func warmModelIfNeeded() {
        guard !previewMode, modelInstalled, modelVerified, !underMemoryPressure, !modelBusy,
              !workerBusy, phase == .ready, !meetings.isOpen, unlockWarmup == nil else { return }
        // Ensure the verified speech model is warm after wake or unlock if memory pressure unloaded it.
        // This path has no capture APIs.
        unlockWarmup = Task { [weak self] in
            guard let self else { return }
            defer { unlockWarmup = nil }
            do {
                try Task.checkCancellation()
                try await speech.prepare(directory: store.directory, manifest: manifest)
            } catch is IntegrityError {
                if !Task.isCancelled { invalidateModelVerification() }
            } catch { /* Explicit dictation retries normal preparation. */ }
        }
    }
    /// Unlock, wake or the session active again: reminders may offer again, and a meeting a boundary paused says so.
    private func boundaryEnded() {
        meetingWatcher.boundaryEnded()
        announceBoundaryPause()
    }
    func cancelForBoundary(_ reason: MeetingStretchEnd = .lockOrSleep) {
        stopMicrophoneTest()
        // An open question on Home (Discard…) closes, as it did when review was only its own page.
        boundaryCount &+= 1
        clearLastDictationChange(); lastInsertion = nil; heldMessage = ""
        clearRecentDictation(); insertLastEpoch &+= 1; clearPillOutcome()
        // First, before a note or meeting returns early: earlier words stay, out of sight, like pending words.
        if !heldWords.isEmpty { hideReviewForBoundary?() }
        meetingWatcher.lockOrSleep()
        let meetingOpen = meetings.isOpen
        if meetingOpen, meetings.isCapturing { boundaryPause = (reason, meetings.phase == .preparing) }
        // Always: it also clears an acknowledgment checked in setup or for Continue, since the call may have changed.
        meetings.boundary(reason)
        if meetingOpen {
            // Pause and keep: a gap marks it, nothing resumes on its own, and the models unload once the rings drain.
            requestUnload(); return
        }
        if isRecordingNote {
            // Pause and keep: the note keeps its words and a visible gap; Record resumes explicitly.
            pendingNoteGap = "Paused when the Mac locked or went to sleep"
            stop(cause: .systemBoundary); requestUnload(); return
        }
        // Stop audio before querying diagnostic state or invalidating the session.
        trailingStopTask?.cancel(); trailingStopTask = nil; inputVeryQuiet = false
        let hadCapture = phase == .recording
        if isActive { deliveryDiagnostics.begin(cause: .systemBoundary) }
        capture.stop(reusingStoppedEngine: false)
        capture.preventReuse()
        if hadCapture { deliveryDiagnostics.mark(.captureStopped) }
        recordStop(.systemBoundary)
        // A paste or typing/write delivery already under way finishes cleanly instead of claiming cancellation.
        if !deliveryIrreversible, session.interruptForSystemBoundary() { cancel(cause: .systemBoundary) }
        else if phase == .recovery {
            recoveryActionEpoch += 1; returning = false
            target?.markFocusChanged(); dismissRecovery?()
            message = "Your pending words are still here. Review when you’re ready."; notify()
        }
        gesture.reset(); shortcutActivationID = nil; shortcutDownAt = nil
        // Public speech weights hold no user speech (decoder state is discarded per session), so keep them warm
        // across lock/sleep to avoid cold-start stalls after unlocking; unload on memory pressure, removal, or quit.
    }
    /// After unlock or wake: a meeting a boundary paused says so now, once, rather than while the screen locked.
    private func announceBoundaryPause() {
        guard let pending = boundaryPause else { return }
        boundaryPause = nil
        // The stretch the boundary ended, including a rollover's; a pause or finish already under way said so itself.
        // A start the boundary stopped closed no stretch, so its own reason is used.
        let ended = meetings.lastEnd.flatMap { $0 == .lockOrSleep || $0 == .userSwitched ? $0 : nil }
        guard meetings.isOpen, let reason = ended ?? (pending.starting ? pending.reason : nil),
              let detail = MeetingGap(start: 0, end: 0, reason: reason).detail(appName: "") else { return }
        announce("Meeting notes paused: \(detail). Microphone off.")
    }
    func requestUnload() {
        unlockWarmup?.cancel()
        capture.preventReuse()
        // An unload already running covers a second request, such as a meeting's own after a lock. Never race an
        // active download/prepare task (`modelBusy`) or capturing meeting.
        if workerBusy || modelBusy || meetings.isCapturing { if !unloading { unloadAfterSession = true }; return }
        workerBusy = true; unloading = true; unloadAfterSession = false
        worker = Task {
            await speech.unload()
            unloading = false; workerBusy = false; worker = nil; notify()
        }
    }
    func setLaunchAtLogin(_ enabled: Bool) {
        guard !previewMode else { return }
        Task {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
                loginEnabled = SMAppService.mainApp.status == .enabled
                loginMessage = SMAppService.mainApp.status == .requiresApproval ? "Approve Within in System Settings → Login Items." : ""
            } catch { loginMessage = "macOS couldn’t change this preference. Try from the installed app in Applications." }
        }
    }
    func playCue(start: Bool) {
        if soundsEnabled { NSSound(named: start ? "Pop" : "Tink")?.play() }
    }
    func diagnostics() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let permission: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: permission = "allowed"
        case .denied: permission = "denied"
        case .restricted: permission = "restricted"
        case .notDetermined: permission = "not_requested"
        @unknown default: permission = "unknown"
        }
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "unsupported"
        #endif
        return DiagnosticsReport(appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
            macOSVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)", architecture: architecture,
            microphonePermission: permission, accessibilityPermission: accessibilityAllowed, shortcutRegistered: shortcutAvailable,
            microphoneSelection: microphoneUID.isEmpty ? "system_default" : "selected_device_identity_omitted",
            modelInstalled: modelInstalled, modelRevision: manifest.revision, lastModelCheck: lastModelCheck,
            lastErrorCode: lastErrorCode, lastRecordingStop: stopDiagnostics.lastStop,
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development",
            lastRecordingStartup: startupDiagnostics.latest, lastMeeting: meetingDiagnostic(),
            recentRecordingTimings: recordingTimings.records, automaticUpdateChecks: automaticUpdateChecks == true).preview()
    }
    /// Closed values only, and nil until a meeting in this run ended a stretch or failed to start.
    private func meetingDiagnostic() -> MeetingDiagnostic? {
        guard let end = meetings.lastEnd ?? meetings.startFailure else { return nil }
        let supported: Bool
        if #available(macOS 14.2, *) { supported = true } else { supported = false }
        return MeetingDiagnostic(lastStretchEnd: end, sources: meetings.sourceStates[.others] == nil ? .microphone : .microphoneAndApp,
            youState: meetings.sourceStates[.you] ?? .off, othersState: meetings.sourceStates[.others] ?? .off,
            startFailure: meetings.startFailure, computerAudioSupported: supported, remindersOn: meetingRemindersActive, lastSaveFailed: meetings.notSaved)
    }
    /// Synthetic entries for previews and native checks only.
    static let previewWords = PersonalDictionary(entries: [
        DictionaryEntry(heardAs: ["gira", "jeera"], writeAs: "Jira", created: Date(timeIntervalSince1970: 1_800_000_000)),
        DictionaryEntry(heardAs: ["shivon", "chevonne"], writeAs: "Siobhan", created: Date(timeIntervalSince1970: 1_800_000_001)),
        DictionaryEntry(heardAs: ["cube cuddle", "cube control"], writeAs: "kubectl", created: Date(timeIntervalSince1970: 1_800_000_002))
    ])
    /// The Dictionary page's synthetic words: one turned off, and one from a hand-edited file that repeats an earlier word's phrase.
    static let previewPageWords = PersonalDictionary(entries: previewWords.entries + [
        DictionaryEntry(heardAs: ["postgres q l", "gira"], writeAs: "PostgreSQL", created: Date(timeIntervalSince1970: 1_800_000_003)),
        DictionaryEntry(heardAs: ["made ordinarily"], writeAs: "Made Ordinary", enabled: false, created: Date(timeIntervalSince1970: 1_800_000_004))
    ])
    func configurePreview(_ state: String) {
        guard previewMode else { return }
        modelBusy = false; workerBusy = false
        mode = .toggle; dictationShortcut = .controlShiftSpace; microphoneUID = "preview-input"
        cleanupEnabled = state.contains("cleanup")
        compatibilityPaste = false; pasteWithoutField = nil; pasteWithoutFieldLeft = false; recoverySuggestsPaste = false
        clearPillOutcome(); clearRecentDictation(); insertingLast = false; insertLastShortcutMessage = ""
        insertLastShortcutEnabled = state == "settings-general-insert-last"; insertLastShortcutActive = insertLastShortcutEnabled
        historyRetention = nil; history = []; historyNeedsReconfirmation = false; historyUnsaved = false; recoveryAppName = nil
        automaticUpdateChecks = nil; updateResult = nil
        showsPersonalDictionary = false; dictionaryHasSetAside = false; dictionaryMessage = ""; replaceDictionary(with: .missing)
        lastChangeExpiry?.cancel(); lastDictationChange = nil; lastChangeCopyFailed = false; lastChangeExpiredWhileFocused = false; practiceChange = nil
        // Meeting visibility and retention are forced in memory only; the defaults are never written or read here.
        showsMeetingsSpace = false; savedMeetingCount = 0; meetingsUnlistable = false; meetingsMessage = ""; meetingRetention = .untilDeleted
        meetingBackups = false; meetingBackupsWereIncluded = false; meetingBackupMessage = ""
        meetings.configurePreview(nil, phase: .idle)
        if state.hasPrefix("home-meeting") || state == "notes-meeting" {
            showsMeetingsSpace = true
            let phase: MeetingLifecycle.Phase = switch state {
            case "home-meeting-paused", "notes-meeting": .paused
            case "home-meeting-finishing": .finishing
            // Native checks only: a stretch starting or rolling over, before it claims the session.
            case "home-meeting-between-stretches": .preparing
            default: .recording
            }
            meetings.configurePreview(Self.previewMeeting, phase: phase, sourceStates: phase == .recording ? [.you: .live, .others: .live] : [.you: .off, .others: .off],
                                      elapsed: 754, needsAcknowledgment: phase == .paused)
        }
        meetingsRoute = .library; meetingLibrary = []; meetingLibraryUnreadable = 0; meetingsToReview = []; closedRecoveryNotices = []
        showingOriginalTranscription = false; includeZoomSound = false; meetingSetupFailure = nil; meetingsFocusRequest = nil
        meetingReminders = false; zoomSoundEverIncluded = false; reminderExplaining = false; meetingStartSheet = false
        meetingDictationRefused = false; dictationRefusalReset?.cancel()
        meetingWatcher = MeetingWatcher(read: nil); observeMeetingWatcher()
        meetingAppSoundSupported = Self.appSoundAvailable
        if state.hasPrefix("meeting") || state == "home-during-meeting" { configureMeetingsPreview(state) }
        if state.hasPrefix("meeting-reminder") || state.hasPrefix("meeting-menu-start-sheet") { configureReminderPreview(state) }
        if state.hasPrefix("meeting-capsule") { configureCapsulePreview(state) }
        // Native checks only: reminders stored on while the space is hidden.
        if state == "reminders-on-space-hidden" { meetingReminders = true; updateMeetingWatcher() }
        if state.hasPrefix("settings-privacy-saved-meetings") { savedMeetingCount = 3 }
        if state == "settings-privacy-saved-meetings-days30" { meetingRetention = .days30 }
        // Hidden after the backups switch was turned on: the folder stays in backups, and Privacy says so.
        if state == "settings-privacy-saved-meetings-backups" { meetingBackups = true }
        // The switch was on and then turned off; or the choice couldn't be applied to the folder.
        if state.hasSuffix("-backups-off") { meetingBackupsWereIncluded = true }
        if state == "settings-privacy-saved-meetings-backup-failed" { meetingBackupMessage = Self.meetingBackupFailure }
        if state.hasPrefix("settings-meetings") {
            showsMeetingsSpace = true
            meetingLibrary = [MeetingPreviews.finished, MeetingPreviews.recovered, MeetingPreviews.microphoneOnly, MeetingPreviews.oneOnOne]
            if state == "settings-meetings-backups" { meetingBackups = true; meetingRetention = .days90 }
            if state.hasPrefix("settings-meetings-reminders") { meetingReminders = true }
            if state == "settings-meetings-reminders-unsupported" { meetingAppSoundSupported = false }
            updateMeetingWatcher()
        }
        if state == "settings-privacy-meetings-unlistable" { meetingsUnlistable = true }
        if state.hasSuffix("-dictionary") { previewDictionary(.loaded(Self.previewWords)) }
        if state == "dictionary" || state == "dictionary-recording" { previewDictionary(.loaded(Self.previewPageWords)) }
        if state == "dictionary-empty" { previewDictionary(.missing) }
        if state == "dictionary-unreadable" || state == "dictation-dictionary-unreadable" { previewDictionary(.unreadable) }
        if state == "update-available" {
            automaticUpdateChecks = true
            let tag = "v0.1.0-build21"
            let base = URL(string: "https://github.com/madeordinary/within/releases")!
            let assets = base.appendingPathComponent("download/").appendingPathComponent(tag)
            updateResult = .available(ReleaseInfo(tag: tag, title: "Within 0.1.0 (build 21)",
                notes: "An update is ready to install.", pageURL: base.appendingPathComponent("tag/").appendingPathComponent(tag),
                downloadURL: assets.appendingPathComponent("Within.dmg"), appcastURL: assets.appendingPathComponent("appcast.xml"),
                build: 21, prerelease: false))
        }
        notes = []; selectedNoteID = nil; recordingNoteID = nil; liveConfirmed = ""; liveVolatile = ""
        if state == "notes" || state == "note-recording" || state == "note-preparing" || state == "notes-meeting" || state == "notes-not-saved" {
            // Synthetic sample notes only; previews never read or write the Notes folder.
            let now = state == "notes-meeting" ? Date(timeIntervalSince1970: 1_800_000_000) : Date()
            var plan = Note(title: "Weekend planning", created: now.addingTimeInterval(-3 * 3600), body: "Pick up the bike from the shop on Saturday morning.\n\nAsk whether the Sunday hike still works if it rains. Maybe move it to the afternoon.")
            plan.modified = now.addingTimeInterval(-20 * 60)
            var ideas = Note(created: now.addingTimeInterval(-2 * 86_400), body: "Ideas for the onboarding flow: fewer words, show the shortcut as real keys, and let people try it before choosing settings.")
            ideas.modified = now.addingTimeInterval(-2 * 86_400)
            notes = [plan, ideas]; selectedNoteID = plan.id
            if state == "notes-not-saved" { unsavedNoteIDs = [plan.id]; notesMessage = Self.noteSaveFailure }
            if state == "note-preparing" { recordingNoteID = plan.id; _ = session.begin() }
            if state == "note-recording" {
                recordingNoteID = plan.id
                let id = session.begin()!; _ = session.recording(id); elapsed = 83; level = 0.4; audioFlowing = true
                liveConfirmed = "Also remember to book the table for Friday, somewhere quiet enough to talk,"
                liveVolatile = "and ask Sam if the"
            }
        }
        let homeWithHistory = state == "home-latest" || state == "home-review"
        if state == "history" || state == "history-empty" || state == "history-confirm" || homeWithHistory { historyRetention = .week }
        if state == "history-confirm" { historyNeedsReconfirmation = true }
        if state == "history-off" { historyRetention = .off }
        if state == "history" || state == "history-confirm" || homeWithHistory {
            // Synthetic sample text only; previews never read the history file.
            let now = Date()
            let samples: [(String, TimeInterval)] = [
                ("Let’s move the design review to Thursday afternoon so everyone can join.", 12 * 60),
                ("Add a short note to the README explaining how to download the speech model.", 58 * 60),
                ("Run the native checks again after the settings change.", 3 * 3600),
                ("Groceries: oat milk, lemons, rice, and something for Saturday dinner.", 26 * 3600),
                ("Thanks for the notes — I’ll send an updated draft tomorrow morning.", 29 * 3600),
                ("Remember to ask about the older-Mac test machine.", 4 * 86_400)
            ]
            // Where each sample went, so the renders show every kind of place.
            let places: [(String?, HistoryOutcome?)] = [("Slack", .inserted), ("Claude", .review), ("Mail", .copied), (nil, .inserted), (nil, nil)]
            history = samples.enumerated().map { index, sample in
                let place = places[index % places.count]
                return HistoryEntry(date: now.addingTimeInterval(-sample.1), text: sample.0, app: place.0, outcome: place.1)
            }
        }
        devices = [MicrophoneDevice(id: "preview-input", objectID: 0, name: "Built-in Microphone"),
                   MicrophoneDevice(id: "preview-external", objectID: 1, name: "USB Microphone")]
        modelInstalled = state != "setup"; microphoneAllowed = state != "setup"; accessibilityAllowed = state != "setup"
        modelVerified = modelInstalled && state != "model-error"
        if state == "setup" { setupComplete = false }
        modelMessage = "One local model. No account."; shortcutAvailable = true
        if state == "model-error" { modelMessage = "Model unavailable. Remove it and download a fresh copy." }
        // "meeting-capsule-resume-blocked": the selected microphone was unplugged while the meeting was paused.
        if state == "missing-input" || state == "meeting-capsule-resume-blocked" { devices = [] }
        if state == "permission" { accessibilityAllowed = false }
        if state == "meeting-reminder-not-ready" { microphoneAllowed = false }
        if state == "practice" || state == "practice-dictionary" { practiceText = "A little more room for an ordinary idea."; isPracticeSession = true }
        if state == "practice-dictionary" { appendPractice(dictionaryMatcher.apply(to: "I moved the ticket to gira and asked shivon to review it.")) }
        if state == "inserted-cleanup" {
            let result = DictionaryResult.finished(Self.previewCleanupWords, cleanup: true, matcher: dictionaryMatcher)
            message = Self.insertedMessage(changes: result.changes)
            setLastDictationChange(LastDictationChange(sessionID: UUID(), original: result.original, changes: result.changes, time: Date(timeIntervalSince1970: 1_800_000_000)))
        }
        if state == "practice-cleanup" {
            practiceText = ""; isPracticeSession = true
            appendPractice(DictionaryResult.finished(Self.previewCleanupWords, cleanup: true, matcher: dictionaryMatcher))
        }
        if state == "inserted-dictionary" {
            let result = dictionaryMatcher.apply(to: "Ask shivon to move the gira ticket, run cube cuddle apply, and loop in chevonne.")
            message = Self.insertedMessage(changes: result.changes)
            setLastDictationChange(LastDictationChange(sessionID: UUID(), original: result.original, changes: result.changes, time: Date(timeIntervalSince1970: 1_800_000_000)))
        }
        if state == "practice-unloading" { isPracticeSession = true; workerBusy = true }
        if state == "model-busy" { modelBusy = true }
        if state == "practice-recording" || state == "practice-transcribing" {
            isPracticeSession = true; workerBusy = true
            let id = session.begin()!; _ = session.recording(id)
            if state == "practice-transcribing" { _ = session.stopped(id) }
        }
        if state == "recovery-earlier" || state == "earlier-words" {
            // Two dictations that were waiting for review when another one started; fixed times keep renders stable.
            heldWords = [HeldWords(text: "Remember to send Maya the draft before lunch.", alternate: nil, showingOriginal: false, changes: [],
                                   sessionID: UUID(), appName: "Mail", caution: RecoveryReason.uncertainWrite.explanation, practice: false,
                                   date: Date(timeIntervalSince1970: 1_796_302_800)),
                         HeldWords(text: "Can we move the planning call to Thursday afternoon? Mornings are full this week.", alternate: nil,
                                   showingOriginal: false, changes: [], sessionID: UUID(), appName: "Slack", caution: nil, practice: false,
                                   date: Date(timeIntervalSince1970: 1_796_303_400))]
        }
        if state == "recovery" || state == "practice-recovery" || state == "recovery-dictionary" || state == "recovery-earlier" || state == "recovery-cleanup" || state == "home-review" {
            isPracticeSession = state == "practice-recovery"
            let words = state == "recovery-dictionary" ? "I moved the ticket to gira and asked shivon to review it."
                : state == "recovery-cleanup" ? Self.previewCleanupWords
                : "The best ideas often start as a few ordinary words. Let’s make a little room for them."
            // The same step as a dictation result: with no dictionary in use, the words are unchanged.
            let id = session.begin()!; _ = session.recover(DictionaryResult.finished(words, cleanup: cleanupEnabled, matcher: dictionaryMatcher), id: id)
            recoveryReason = .focusChanged; recoveryDetail = RecoveryReason.focusChanged.explanation
            if state == "recovery-earlier" { recoveryAppName = "Notes" }
            if state == "home-review" { recoveryAppName = "Slack" }
        } else if state == "recording" || state == "dictionary-recording" || state.hasPrefix("recording-") {
            let id = session.begin()!; _ = session.recording(id); elapsed = 12; level = 0.45; audioFlowing = true
            // The pill's warning once Within knows it won't type into the app in front.
            initialBlock = ["recording-no-field": .noTextField, "recording-no-access": .permissionRequired,
                            "recording-cant-type": .unknownSafety, "recording-paste": .noTextField][state]
            // With the paste fallback on, no field is no warning: the words will be pasted into the app in front.
            if state == "recording-paste" { compatibilityPaste = true; pasteWithoutField = .init(app: .current, window: nil) }
        }
        if state == "recovery-paste-suggested" {
            // Review after Within found no field, with the paste fallback off: the page offers it.
            let id = session.begin()!; _ = session.recover(DictionaryResult.finished("Can you summarize the thread for me?", cleanup: false, matcher: dictionaryMatcher), id: id)
            recoveryReason = .noTextField; recoveryAppName = "ChatGPT"; recoverySuggestsPaste = true
            recoveryDetail = "Within couldn’t find a text field in ChatGPT when you started. Click into the text box, then try again."
        }
        if state == "settings-privacy-paste" { compatibilityPaste = true }
        if state == "home-latest" {
            // Home after a cleaned-up insertion: the Latest card, its original transcription and today's History.
            insertLastShortcutEnabled = true; insertLastShortcutActive = true; cleanupEnabled = true
            let result = DictionaryResult.finished(Self.previewCleanupWords, cleanup: true, matcher: dictionaryMatcher)
            message = Self.insertedMessage(changes: result.changes)
            let id = UUID()
            setRecentDictation(result.text, sessionID: id, app: "Notes", outcome: .inserted)
            history.insert(HistoryEntry(date: Date(), text: result.text, app: "Notes", outcome: .inserted), at: 0)
            setLastDictationChange(LastDictationChange(sessionID: id, original: result.original, changes: result.changes, time: Date()))
        }
        // The pill's result for a moment after a dictation; no timer, so the render holds still.
        if let outcome = ["pill-inserted": PillOutcome.inserted, "pill-pasted": .pasted, "pill-review": .review, "pill-uncertain": .uncertain, "pill-no-speech": .noSpeech, "pill-failed": .failed][state] {
            pillOutcome = outcome
        }
        if meetings.isOpen {
            // A capturing meeting holds the session as each of its stretches does, transcribing while it drains.
            if meetings.isCapturing, state != "home-meeting-between-stretches" {
                let id = session.begin()!; _ = session.recording(id); workerBusy = true
                if meetings.phase != .recording { _ = session.stopped(id) }
            }
            message = state == "home-meeting-refused" ? Self.meetingDictationRefusal : ""
        }
        notify()
    }
    static let previewCleanupWords = "Um, so I think we should, uh, ship on Friday, actually Monday. And I I can write the notes."
    /// The Meetings space with synthetic meetings only; nothing is read, written or started.
    private func configureMeetingsPreview(_ state: String) {
        showsMeetingsSpace = true
        let previews = MeetingPreviews.self
        meetingLibrary = state == "meetings-empty" ? [] : [previews.finished, previews.recovered, previews.microphoneOnly, previews.oneOnOne]
        switch state {
        case "meetings-library", "meetings-library-720": meetingsToReview = [previews.recovered.id]
        case "meeting-setup", "meeting-setup-computer-audio-intro", "meeting-mic-only", "meeting-setup-not-saved":
            meetingsRoute = .setup
            includeZoomSound = state == "meeting-setup-computer-audio-intro"
            if state == "meeting-mic-only" { meetingAppSoundSupported = false }
            // The finished meeting shown before couldn't be saved, so setup says why Start waits and offers Try again.
            if state == "meeting-setup-not-saved" { meetings.configurePreview(previews.finished, phase: .finished, notSaved: true) }
        case "meeting-recording", "meeting-recording-720", "meeting-recording-900", "home-during-meeting":
            meetings.configurePreview(previews.live, phase: .recording, provisional: [.others: "I think we could move the shortcut choice to the end and"],
                                      sourceStates: [.you: .live, .others: .live], elapsed: 137)
        case "meeting-paused", "meeting-resume-acknowledge", "meeting-call-ended":
            let ended: MeetingStretchEnd = state == "meeting-paused" ? .pauseButton : state == "meeting-call-ended" ? .callEnded : .lockOrSleep
            meetings.configurePreview(previews.paused(ended), phase: .paused, sourceStates: [.you: .off, .others: .off], elapsed: 754,
                                      needsAcknowledgment: ended != .pauseButton)
        case "meeting-recovered", "meeting-finished", "meeting-finished-720", "meeting-dictionary-fixes":
            let meeting = state == "meeting-recovered" ? previews.recovered : state.hasPrefix("meeting-finished") ? previews.finished : previews.fixes
            if state == "meeting-recovered" { meetingsToReview = [meeting.id] }
            if state == "meeting-dictionary-fixes" { previewDictionary(.loaded(Self.previewWords)); meetingLibrary.insert(meeting, at: 0) }
            _ = openMeeting(meeting.id)
            meetingsFocusRequest = nil
        default: break
        }
        if meetings.isOpen { meetingsRoute = .meeting; meetingLibrary.insert(meetings.meeting!, at: 0) }
    }
    /// A reminder for a synthetic Zoom call, offered by the watcher from two synthetic readings; nothing is read or started.
    private func configureReminderPreview(_ state: String) {
        showsMeetingsSpace = true; meetingReminders = true; meetings.previewStartsAccepted = true
        updateMeetingWatcher()
        // "first": Zoom's sound was never included in this run.
        includeZoomSound = !state.contains("-first")
        if state == "meeting-reminder-while-paused" {
            meetings.configurePreview(MeetingPreviews.paused(.pauseButton), phase: .paused, sourceStates: [.you: .off, .others: .off], elapsed: 754)
        }
        let call = [AudioClientSnapshot(bundleID: "us.zoom.xos", runningInput: true)]
        for _ in 0..<2 { meetingWatcher.observe(call, now: Date(timeIntervalSince1970: 1_800_000_000)) }
        reminderExplaining = state == "meeting-reminder-first-audio"
        meetingStartSheet = state.hasPrefix("meeting-menu-start-sheet")
    }
    /// The capsule over a synthetic open meeting, as another app in front would see it; nothing is read or started.
    /// Increase Contrast and Reduce Motion use the first minute's.
    private func configureCapsulePreview(_ state: String) {
        showsMeetingsSpace = true
        let off: [MeetingSource: MeetingSourceState] = [.you: .off, .others: .off]
        switch state {
        case "meeting-capsule-paused", "meeting-capsule-dictation-refused-paused", "meeting-capsule-resume-blocked":
            meetings.configurePreview(MeetingPreviews.paused(.pauseButton), phase: .paused, sourceStates: off, elapsed: 754)
        case "meeting-capsule-after-unlock":
            meetings.configurePreview(MeetingPreviews.paused(.lockOrSleep), phase: .paused, sourceStates: off, elapsed: 754, needsAcknowledgment: true)
        case "meeting-capsule-source-lost":
            meetings.configurePreview(MeetingPreviews.paused(.computerAudioLost), phase: .paused, sourceStates: [.you: .off, .others: .lost], elapsed: 754,
                                      needsAcknowledgment: true)
        default:
            let firstMinute = ["meeting-capsule-first-minute", "meeting-capsule-increase-contrast", "meeting-capsule-reduce-motion"].contains(state)
            meetings.configurePreview(MeetingPreviews.live, phase: .recording,
                                      sourceStates: [.you: .live, .others: state == "meeting-capsule-not-hearing" ? .quiet : .live], elapsed: firstMinute ? 42 : 4324)
        }
        meetingDictationRefused = state.hasPrefix("meeting-capsule-dictation-refused")
    }
    /// A synthetic meeting for previews and native checks only.
    static let previewMeeting = Meeting(id: UUID(uuidString: "6F1D2C3B-4A59-4E68-9F70-8192A3B4C5D6")!, title: "Weekly planning",
        created: Date(timeIntervalSince1970: 1_800_000_000), appName: "Zoom",
        segments: [MeetingSegment(source: .others, offset: 12, text: "Thanks for joining, everyone."),
                   MeetingSegment(source: .you, offset: 20, text: "Happy to be here.")],
        stretches: [MeetingStretch(start: 0, sources: [.you, .others])])
    func beginQuitting() {
        isQuitting = true
        stopMicrophoneTest()
    }
    /// Stops any active audio hardware immediately when a deferred quit is waiting for paste restoration,
    /// without discarding in-flight delivery accounting.
    func stopCaptureForQuit() {
        stopMicrophoneTest()
        trailingStopTask?.cancel(); trailingStopTask = nil
        capture.stop(reusingStoppedEngine: false)
        pulse?.cancel(); pulse = nil
        // Cancel reversible work (capture, transcription, or pre-paste wait) immediately so quitting cannot
        // stage a new clipboard paste after the user chose Quit; irreversible delivery finishes accounting.
        if !deliveryIrreversible, isActive || isRecordingNote || deliveryInFlight {
            worker?.cancel()
            restoreOutputIfNeeded()
        }
    }
    func whenDeliveryFinished(_ action: @escaping () -> Void) {
        if !deliveryInFlight { action() } else { afterDelivery.append(action) }
    }
    private func finishDelivery() {
        deliveryInFlight = false
        let waiting = afterDelivery; afterDelivery = []
        guard !waiting.isEmpty else { return }
        Task { @MainActor in waiting.forEach { $0() } }
    }
    func shutdown() {
        isQuitting = true
        stopMicrophoneTest()
        unlockWarmup?.cancel(); unlockWarmup = nil
        memoryWarningUnloadTask?.cancel(); memoryWarningUnloadTask = nil
        trailingStopTask?.cancel(); trailingStopTask = nil
        historyTimer?.invalidate(); historyTimer = nil
        updateTimer?.invalidate(); updateTimer = nil
        memoryPressure?.cancel(); memoryPressure = nil
        // Before anything else, so quitting never leaves a meeting source running.
        meetings.emergencyStop()
        meetingWatcher.update(on: false)
        flushNoteEdits(); cancel(cause: .shutdown); clearLastDictationChange(); practiceChange = nil
        clearRecentDictation(); clearPillOutcome(); insertLastEpoch &+= 1
        restoreOutputIfNeeded(); modelTask?.cancel(); shortcut.shutdown()
    }
}

enum CaptureActivity { case none, dictation, note, meeting }
enum MeetingsRoute { case library, setup, meeting }
/// Where focus goes in the Meetings space after an action.
enum MeetingsFocus: Equatable { case newMeeting, row(UUID), title, notes, export, firstTurn, acknowledgment }

/// A meeting's stretches hold the one session the way a note recording does, so every guard on `phase` and
/// `workerBusy` applies while it captures.
extension AppModel: MeetingHost {
    var microphoneAuthorized: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    var modelManifest: ModelManifest { manifest }
    func modelDirectory() async -> URL { await store.directory }

    /// What holds capture, in order, before whether Within is ready.
    func meetingStartRefusal() -> String? {
        if let holder = meetingCaptureHolder { return holder }
        refreshPermissions()
        return meetingReadinessRefusal
    }
    fileprivate var meetingCaptureHolder: String? {
        if isQuitting { return "Within is quitting." }
        if isTestingMicrophone { return "Stop the microphone test first." }
        if isRecordingNote { return "Stop your note recording to start meeting notes." }
        if phase == .preparing || phase == .recording || phase == .transcribing { return "Finish dictating to start meeting notes." }
        if phase == .recovery { return "Review your pending dictation first." }
        if hasActivePracticeSession || editingShortcut { return "Finish practice or the shortcut change first." }
        return nil
    }
    fileprivate var meetingReadinessRefusal: String? {
        guard !canStart else { return nil }
        return modelBusy || workerBusy ? readinessWaitMessage : !modelInstalled || !microphoneAllowed ? "Finish setup before recording."
            : !selectedInputAvailable ? "Your selected microphone is unavailable." : "Check the local speech model in Settings."
    }

    func claimCapture() -> UUID? {
        stopMicrophoneTest()
        guard !isQuitting, !workerBusy, !modelBusy, let id = session.begin() else { return nil }
        meetingWatcher.captureStarted()
        // As for a note: no practice session, destination or hold gesture belongs to a meeting.
        isPracticeSession = false
        target?.stopObserving(); target = nil; fromHoldShortcut = false; audioFlowing = false
        workerBusy = true; elapsed = 0; level = 0
        notify()
        return id
    }
    func captureRecording(_ id: UUID) -> Bool {
        guard session.recording(id) else { return false }
        notify()
        return true
    }
    func captureDraining(_ id: UUID) {
        _ = session.stopped(id)
        notify()
    }
    func releaseCapture(_ id: UUID) async {
        if session.isCurrent(id) { session.finish(id) }
        if unloadAfterSession { await speech.unload(); capture.preventReuse(); unloadAfterSession = false }
        workerBusy = false; notify()
    }
}

/// In memory only: what Copy original transcription copies and the pairs the row shows, never the inserted text.
struct LastDictationChange: Equatable {
    let sessionID: UUID
    let original: String
    let changes: [DictionaryChange]
    let time: Date
}

/// The last practice result the dictionary changed. Restorable until the practice text is edited.
struct PracticeChange: Equatable {
    let separator: String
    let text: String
    let original: String
    let changes: [DictionaryChange]
    var restorable = true
}
