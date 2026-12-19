import AppKit
import AVFoundation
import Combine
import Carbon
import ServiceManagement
import WithinAppKit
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
    @Published var session = SessionState()
    @Published var modelInstalled = false
    @Published var modelVerified = false
    @Published var modelBusy = false
    @Published private(set) var modelDownloading = false
    @Published private(set) var hasPartialModelDownload = false
    @Published private(set) var downloadProgress: Double = 0
    @Published var modelMessage = "Checking local model…"
    @Published var message = ""
    @Published var audioFlowing = false
    var level: Float {
        get { meter.level }
        set { meter.level = newValue }
    }
    var elapsed: Double {
        get { meter.elapsed }
        set { meter.elapsed = newValue }
    }
    @Published var workerBusy = false
    @Published var microphoneAllowed = false
    @Published var accessibilityAllowed = false
    @Published var shortcutAvailable = false
    @Published var devices: [MicrophoneDevice] = []
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginMessage = ""
    @Published var settingsSection = "General"
    @Published var setupComplete: Bool
    @Published var soundsEnabled: Bool { didSet { guard !previewMode else { return }; UserDefaults.standard.set(soundsEnabled, forKey: "soundsEnabled") } }
    /// Clean up my words: off unless chosen. Deletes fillers, stutters and words taken back, on this Mac, by fixed rules.
    @Published var cleanupEnabled: Bool { didSet { guard !previewMode else { return }; UserDefaults.standard.set(cleanupEnabled, forKey: "cleanupEnabled") } }
    /// Opt-in: silence this Mac's output while dictating; never during a call. Off by default.
    @Published var muteOutputWhileDictating: Bool { didSet { guard !previewMode else { return }; UserDefaults.standard.set(muteOutputWhileDictating, forKey: "muteOutputWhileDictating") } }
    var lastErrorCode = "none"
    var lastModelCheck = "not_checked"
    let readinessWaitMessage = "Local speech is busy. Try again when it’s ready."
    var stopDiagnostics = RecordingStopTracker()
    var startupDiagnostics = RecordingStartupTracker()
    var deliveryDiagnostics = RecordingDeliveryTracker()
    /// Content-free timings for the last 30 dictations, kept only in memory for this run.
    var recordingTimings = RecordingTimingHistory()
    /// Any edit that didn't come from a dictation ends Use original transcription, even one that retypes the same words.
    @Published var practiceText = "" { didSet { if practiceText != oldValue, !appendingPractice { practiceChange?.restorable = false } } }
    @Published var practiceChange: PracticeChange?
    var appendingPractice = false
    @Published var isPracticeSession = false
    /// "Paste when Within can't type directly". Stored under a new key from build 30: the old `compatibilityPaste`
    /// consent covered a narrower paste, so it doesn't carry over.
    @Published var compatibilityPaste: Bool { didSet { guard !previewMode else { return }; UserDefaults.standard.set(compatibilityPaste, forKey: Self.pasteFallbackKey) } }
    static let pasteFallbackKey = "pasteFallback"
    @Published var mode: ActivationMode { didSet { guard !previewMode else { return }; UserDefaults.standard.set(mode.rawValue, forKey: "activationMode") } }
    /// Insert Last Dictation on Control–Command–V. Off by default: a global shortcut takes that key from every app.
    @Published var insertLastShortcutEnabled = false
    @Published var insertLastShortcutMessage = ""
    /// Whether ⌃⌘V is actually registered, for the menu bar's reminder.
    @Published var insertLastShortcutActive = false
    var layoutObserver: NSObjectProtocol?
    @Published var dictationShortcut: DictationShortcut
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
    var pillCustomFraction: CGPoint?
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
    var micTestOwnsCapture = false
    var isQuitting = false
    var deliveryInFlight = false
    var afterDelivery: [() -> Void] = []
    var micTestLevel: Float {
        get { meter.micTestLevel }
        set { meter.micTestLevel = newValue }
    }
    @Published private(set) var micTestMessage = ""
    var micTestTask: Task<Void, Never>?
    var promptedAccessibilityOnce = false
    /// Selected 0-based input channel for multichannel audio interfaces (default 0 = Channel 1).
    @Published var microphoneChannel: Int { didSet {
        guard !previewMode else { return }
        if microphoneChannel != oldValue { capture.preventReuse() }
        UserDefaults.standard.set(microphoneChannel, forKey: "microphoneChannel")
    } }
    /// True during recording when audio is flowing but has remained near silence for >3 seconds.
    @Published var inputVeryQuiet = false
    /// Resolved current system-default input device (real name, channels, Bluetooth status).
    @Published private(set) var defaultInputDevice: MicrophoneDevice?
    @Published var recoveryReason: RecoveryReason?
    @Published var recoveryDetail = ""
    @Published var returning = false
    /// Optional local dictation history. `nil` retention means the user has not chosen; nothing is saved.
    @Published var history: [HistoryEntry] = []
    @Published var historyRetention: HistoryRetention?
    @Published var historyMessage = ""
    /// Voice notes: saved text documents. Audio is never stored.
    @Published var notes: [Note] = []
    @Published var selectedNoteID: UUID?
    @Published var recordingNoteID: UUID?
    @Published var liveConfirmed = ""
    @Published var liveVolatile = ""
    @Published var notesMessage = ""
    /// A 7-day history saved by an earlier setup that may not have been a choice; asked once on Home and the History page.
    @Published var historyNeedsReconfirmation = false
    /// Notes whose latest write failed. The words stay in memory until a save succeeds.
    @Published var unsavedNoteIDs: Set<UUID> = []
    static let noteSaveFailure = "This note couldn’t be saved on this Mac."
    var recordingNoteUnsaved: Bool { recordingNoteID.map(unsavedNoteIDs.contains) ?? false }
    /// Personal dictionary (`showPersonalDictionary` defaults to true from build 33; when off, no file is read and nothing changes words).
    @Published var showsPersonalDictionary: Bool
    @Published var dictionary = PersonalDictionary()
    @Published var dictionaryState = DictionaryState.missing
    @Published var dictionaryIssues: [UUID: [DictionaryIssue]] = [:]
    @Published var dictionaryHasSetAside = false
    @Published var dictionaryMessage = ""
    var dictionaryMatcher = DictionaryMatcher.empty
    /// Cached decode-time hotword biasing terms kept strictly in sync with `dictionaryMatcher` in `refreshDictionary()`.
    var activeVocabularyBiasTerms: [String] = []
    /// In memory only: the original transcription after your spellings left Within.
    @Published var lastDictationChange: LastDictationChange?
    @Published var lastChangeCopyFailed = false
    /// The 5-minute limit passed while the row had keyboard or VoiceOver focus: the words are gone, the row stays until focus leaves.
    @Published var lastChangeExpiredWhileFocused = false
    /// Set by the menu bar item; the Dictation row takes focus and resets it.
    @Published var lastChangeFocusRequested = false
    var lastChangeRowHasFocus = false
    var lastChangeExpiry: Task<Void, Never>?
    /// Meetings, behind the hidden developer default `showMeetingsSpace`, read once at launch. Off: an inert
    /// controller, no store and no Meetings space; only its own Start, Continue and Resume ever start capture.
    @Published var showsMeetingsSpace: Bool
    /// Views observe it directly; a nested object doesn't republish through this one.
    var meetings = MeetingController(preview: true)
    /// Meeting files in `Meetings.noindex`, kept by upkeep whatever the default says.
    @Published var savedMeetingCount = 0
    /// That folder exists but couldn't be listed, so the count can't be trusted.
    @Published var meetingsUnlistable = false
    @Published var meetingsMessage = ""
    /// The stored `meetingRetention`; unset keeps meetings until deleted. Written only by a choice in Settings → Meetings.
    @Published var meetingRetention: DocumentRetention
    /// The stored `meetingBackups`: meetings stay out of Time Machine unless the user turns this on (absent is off).
    /// Applied to the folder at every launch, whatever the developer default says.
    @Published var meetingBackups: Bool
    /// The switch was on before it was turned off, so Time Machine may still hold copies. Only the switch writes
    /// `meetingBackups`, and its first write is `true`, so a stored `false` means exactly this.
    @Published var meetingBackupsWereIncluded: Bool
    /// Why the backup choice couldn't be applied to the meetings folder; empty once it was.
    @Published var meetingBackupMessage = ""
    var meetingBackupApply: Task<Void, Never>?
    /// A quit, logout, restart or shutdown saving the meeting; one at a time.
    var meetingQuit: Task<Bool, Never>?
    /// Where the Meetings space is. An open meeting is always shown, whatever this says.
    @Published var meetingsRoute = MeetingsRoute.library
    /// Saved meetings for the library, newest first: read only while the space is visible, synthetic in previews.
    @Published var meetingLibrary: [Meeting] = []
    @Published var meetingLibraryUnreadable = 0
    /// Recovered at launch and not yet opened in this run: the sidebar's "to review".
    @Published var meetingsToReview: Set<UUID> = []
    /// Recovered-meeting banners closed in this run.
    @Published var closedRecoveryNotices: Set<UUID> = []
    /// The shown meeting reads as originally transcribed instead of in your spellings; reset for each meeting.
    @Published var showingOriginalTranscription = false
    /// Include Zoom's sound in the next start; off at every launch, and remembered only for this run.
    @Published var includeZoomSound = false { didSet { if includeZoomSound { zoomSoundEverIncluded = true } } }
    /// Why the last new meeting didn't start, shown in setup until it is left.
    @Published var meetingSetupFailure: String?
    /// Where focus goes next in the Meetings space; the view that can take it clears it.
    @Published var meetingsFocusRequest: MeetingsFocus?
    /// Including an app's sound needs macOS 14.2; a preview can say otherwise to show the microphone-only setup.
    @Published var meetingAppSoundSupported = AppModel.appSoundAvailable
    /// The stored `meetingReminders`; unset is off. Written only by Settings → Meetings' switch.
    @Published var meetingReminders: Bool
    /// Opt-in reminders: the only reader of which apps use a microphone, and only while they are on and the space is
    /// visible. A preview's has no reader. Views observe it directly.
    var meetingWatcher = MeetingWatcher(read: nil)
    var meetingWatcherObserver: AnyCancellable?
    /// Zoom's sound was turned on at least once in this run, in setup or by the reminder's first-time choice. In memory
    /// only, like the switch: until then the reminder explains it first and starts with the microphone alone.
    @Published var zoomSoundEverIncluded = false
    /// The shown reminder's sources; its link changes this start only.
    @Published var reminderIncludesZoomSound = false
    /// The reminder's first-time explanation is showing, after Start notes.
    @Published var reminderExplaining = false
    /// The menu path's sheet over Within's window; it closes whenever its reminder does.
    @Published var meetingStartSheet = false
    /// The dictation shortcut was refused during a meeting a moment ago; the capsule says so for a few seconds.
    @Published var meetingDictationRefused = false
    var dictationRefusalReset: Task<Void, Never>?
    /// The acknowledgment epoch a start from the reminder began in, until that meeting closes.
    var reminderStartEpoch: Int?
    /// Bumped by each quit that starts saving the meeting, so a start the reminder asked for before it never happens after.
    var meetingQuitRequests = 0
    /// Each saved turn in your spellings, kept while its text and the dictionary stay the same.
    let meetingSpellings = MeetingSpellingCache()
    /// Bumped whenever the matcher may have changed.
    var dictionaryRevision = 0
    var meetingsDeleted: Set<UUID> = []
    var meetingShownID: UUID?
    /// Update checks: `nil` means not chosen, which behaves as off. Nothing installs itself.
    @Published var automaticUpdateChecks: Bool?
    @Published var updateResult: UpdateCheckResult?
    @Published private(set) var checkingForUpdates = false
    var updateInstaller: UpdateInstaller?
    var readyToInstallUpdate: Bool {
        phase == .ready && heldWords.isEmpty && !workerBusy && !modelBusy && !editingShortcut && !insertingLast && !meetings.isOpen && !meetingNeedsSaveToQuit
            && unsavedNoteIDs.isEmpty && noteSaveTasks.isEmpty && !historyUnsaved && !historyDeletionPending
    }

    let manifest: ModelManifest
    let store: ModelStore
    let persistPreferences: Bool
    let speech = LocalSpeech()
    let capture = CaptureEngine()
    lazy var shortcut = ShortcutManager()
    var gesture = ShortcutGesture()
    var shortcutActivationID: UUID?
    var shortcutDownAt: TimeInterval?
    var shortcutRegistrationPending = false
    var target: AccessibilityTarget?
    var initialBlock: RecoveryReason? { didSet { updateTypingHint() } }
    /// A Chromium-based app builds its accessibility tree only after Within asks, so its text field can appear a
    /// moment after dictation starts. Capture is retried while that same app stays in front, until the deadline.
    var pendingCapture: PendingCapture? {
        didSet { updateTypingHint(); if pendingCapture == nil { stopInputWatch() } }
    }
    /// With the paste fallback on and no usable field at the start: the app and window in front, which get a paste if
    /// they're still in front when the words are ready.
    var pasteWithoutField: CompatibilityPaste.Destination? { didSet { updateTypingHint() } }
    /// Another app came to the front since that plan was made; switching back doesn't undo it.
    var pasteWithoutFieldLeft = false
    /// The paste setting as it was when this dictation started; a change mid-dictation applies to the next one.
    var sessionPasteFallback = false
    /// Whether a paste would have gone into this dictation's destination with the setting on, whatever it is.
    var pasteWouldHelp = false
    /// The words in review got there where a paste would have gone, so the review page offers the setting.
    var recoverySuggestsPaste = false
    /// Command-V has gone and the clipboard isn't back yet: Escape and Cancel can't take the paste back, so they're off,
    /// and a lock lets the dictation finish rather than interrupting it.
    @Published var pasteSending = false
    /// A direct write or chunked typing delivery has begun: Escape and Cancel can no longer claim nothing was typed.
    @Published var typingSending = false
    var deliveryIrreversible: Bool { pasteSending || typingSending }
    /// Insert Last Dictation's paste with no field: its app, and whether another app came to the front since.
    var insertLastPasteApp: pid_t?
    var insertLastPasteLeft = false
    struct PendingCapture {
        let app: NSRunningApplication
        /// The app's focused window at the start: a field found later must be in it.
        let window: AXUIElement
        let deadline: ContinuousClock.Instant
    }
    /// Pill outcome state (flashed briefly after dictation finishes).
    @Published var pillOutcome: PillOutcome?
    var pillOutcomeTask: Task<Void, Never>?
    var pillHovered = false
    /// The newest dictation's words, in memory only, for five minutes. Never saved; gone on lock, sleep and quit, and
    /// while newer words wait for review (those are what Insert Last Dictation uses then).
    @Published var recentDictation: RecentDictation?
    /// Counts locks, sleeps and user switches, so Home can close a question it opened about words now hidden.
    @Published private(set) var boundaryCount = 0
    var recentDictationExpiry: Task<Void, Never>?
    @Published var insertingLast = false
    /// A lock or sleep during an insert stops a checked write from finishing.
    var insertLastEpoch = 0
    /// Bumped when History entries are deleted, cleared or turned off, so a write confirmed afterwards doesn't put
    /// those words back.
    var historyRemovalEpoch = 0
    var recentDictatedAt: Date?
    /// Insert Last Dictation's own caution, naming the app it couldn't confirm, kept if the words move to Earlier words.
    var pendingCaution: String?
    /// The field Insert Last Dictation is writing to, watched for app switches until the write ends.
    weak var insertLastTarget: AccessibilityTarget?
    /// A click in another app, or a key that can move focus, ends the wait, so a field reached meanwhile is never adopted.
    var inputWatch: Any?
    /// A qualifying click or key happened since the shortcut, so no field found later may be adopted.
    var focusMayHaveMoved = false
    /// The app that was in front when no field could be used, for the recovery explanation.
    var blockedAppName: String?
    var nextCaptureAttempt = ContinuousClock.now
    /// Shown in the recording pill once Within knows it won't type into the app in front.
    @Published var typingHint: String?
    var forcedRecovery: String?
    /// The recording stopped on its own before the person stopped it: a stall, an input change, the limit or an overflow.
    var stoppedEarly = false
    var trial = InsertionTrial()
    /// Within's own last insertion, in memory only: which field, the last character Within wrote, and the field's length
    /// and caret right after. A second dictation into that field, untouched since, gets a space. Never the field's text.
    var lastInsertion: (pid: pid_t, element: AXUIElement, memory: InsertionMemory)?
    /// Words that were waiting for review when another dictation started. In memory only, like pending words: they stay
    /// until Copy, Discard or quit, and no dictation replaces them.
    @Published var heldWords: [HeldWords] = []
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
    @Published var recoveryAppName: String?
    /// The last History write failed, so what's in memory may not be on disk.
    var historyUnsaved = false
    /// An existing history file couldn't be read; Within refuses to overwrite it until retried or explicitly set aside.
    @Published var historyUnreadable = false
    /// Unreadable history copies set aside in the History folder so users can inspect or remove them explicitly.
    @Published var historySetAsideCount = 0
    /// History was turned off, but removing the previously saved history file failed and still needs a retry.
    @Published var historyDeletionPending = false
    /// Notes with a pending debounced edit write not yet flushed to disk.
    @Published var savingNoteIDs: Set<UUID> = []
    /// An output device Within muted couldn't be unmuted yet (e.g. temporarily disconnected); Settings offers a retry.
    @Published private(set) var outputMuteRestorePending = false
    var outputMutedForSession = false
    var noteCheckpointed = false
    /// A failed Copy of earlier words, shown on the review page.
    @Published var heldMessage = ""
    var worker: Task<Void, Never>?
    var modelTask: Task<Void, Never>?
    var pulse: Task<Void, Never>?
    var unloadAfterSession = false
    var unloading = false
    var unlockWarmup: Task<Void, Never>?
    var memoryWarningUnloadTask: Task<Void, Never>?
    var trailingStopTask: Task<Void, Never>?
    var underMemoryPressure = false
    var meetingsBase: URL?
    var meetingObservers: [AnyCancellable] = []
    var meetingWasOpen = false
    var meetingFailureSeen: MeetingStretchEnd?
    var meetingEndSeen: MeetingStretchEnd?
    var meetingSaveFailedSeen = false
    /// A lock, sleep or user switch reached a capturing meeting, and whether it was still starting; announced after
    /// unlock or wake, not while the screen locks.
    var boundaryPause: (reason: MeetingStretchEnd, starting: Bool)?
    var recoveryActionEpoch = 0
    var observers: [NSObjectProtocol] = []
    var clockObserver: NSObjectProtocol?
    var memoryPressure: DispatchSourceMemoryPressure?
    var pasteChosenForSession = false
    var fromHoldShortcut = false
    let previewMode: Bool
    /// Synthetic previews and native checks: nothing may touch real preferences or files.
    var isPreview: Bool { previewMode }
    var historyStore: HistoryStore?
    var historyTimer: Timer?
    var notesStore: NotesStore?
    var dictionaryStore: DictionaryStore?
    var pendingNoteGap: String?
    var noteSaveTasks: [UUID: Task<Void, Never>] = [:]
    var updateTimer: Timer?
    var lastNoteCheckpoint = ContinuousClock.now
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
    var pasteFallbackAuthorized: Bool {
        compatibilityPaste && (setupComplete || UserDefaults.standard.object(forKey: Self.pasteFallbackKey) != nil)
    }
    var canStart: Bool { phase == .ready && readyToRecord }
    var readyToRecord: Bool { !isQuitting && !editingShortcut && !insertingLast && !workerBusy && modelInstalled && modelVerified && !modelBusy && microphoneAllowed && selectedInputAvailable }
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

    func refreshInputList() {
        let inputs = CaptureEngine.devices()
        if devices != inputs { devices = inputs }
        let currentDefault = CaptureEngine.deviceInfo(forUID: "")
        if defaultInputDevice != currentDefault { defaultInputDevice = currentDefault }
        // If a muted output device reconnected, automatically restore sound instead of staying stuck muted.
        if outputMuteRestorePending { restoreOutputIfNeeded() }
        // Preserve the user's chosen channel across temporary disconnects rather than silently switching channels.
    }

    func refreshCapturePermissions(mayRegisterShortcut: Bool) {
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
    func openSystemSettings(_ page: String) {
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



    // MARK: Mute while dictating

    var selfBundleID: String { Bundle.main.bundleIdentifier ?? "com.madeordinary.Within" }
    var outputMuteRecord: OutputMuteRecord? {
        get { UserDefaults.standard.data(forKey: "outputMuteRecord").flatMap { try? JSONDecoder().decode(OutputMuteRecord.self, from: $0) } }
        set { if let newValue, let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: "outputMuteRecord") } else { UserDefaults.standard.removeObject(forKey: "outputMuteRecord") } }
    }
    /// Silences the default output only if another app is playing and no other app is using a microphone.
    /// If the process list cannot be read, skips muting conservatively.
    func muteOutputIfNeeded() {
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
    func restoreOutputIfNeeded(manual: Bool = false) {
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
    func recoverOutputMuteAtLaunch() {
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
    func runAutomaticUpdateCheckIfDue() {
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


    func notify() {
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
    func installLifecycleObservers() {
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
    func warmModelIfNeeded() {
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
    func boundaryEnded() {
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
    func announceBoundaryPause() {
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
    func meetingDiagnostic() -> MeetingDiagnostic? {
        guard let end = meetings.lastEnd ?? meetings.startFailure else { return nil }
        let supported: Bool
        if #available(macOS 14.2, *) { supported = true } else { supported = false }
        return MeetingDiagnostic(lastStretchEnd: end, sources: meetings.sourceStates[.others] == nil ? .microphone : .microphoneAndApp,
            youState: meetings.sourceStates[.you] ?? .off, othersState: meetings.sourceStates[.others] ?? .off,
            startFailure: meetings.startFailure, computerAudioSupported: supported, remindersOn: meetingRemindersActive, lastSaveFailed: meetings.notSaved)
    }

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
    func finishDelivery() {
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
