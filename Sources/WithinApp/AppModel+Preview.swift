import AppKit
import AVFoundation
import Carbon
import Combine
import WithinAppKit
import WithinCore

@MainActor
extension AppModel {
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
    func configureMeetingsPreview(_ state: String) {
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
    func configureReminderPreview(_ state: String) {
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
    func configureCapsulePreview(_ state: String) {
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
}
