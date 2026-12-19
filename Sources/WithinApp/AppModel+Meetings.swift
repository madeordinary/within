import AppKit
import AVFoundation
import Carbon
import Combine
import WithinAppKit
import WithinCore

@MainActor
extension AppModel {
    // MARK: Meetings

    /// Views that read `activeCapture` redraw as the meeting's phase changes. After each change lands, the
    /// status menu follows, the Dictation message is reset when a meeting closes, and errors are recorded.
    func observeMeetings() {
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
    static let meetingCaptureErrors: Set<MeetingStretchEnd> = [.speechError, .processingFellBehind, .microphoneStalled, .computerAudioStalled]
    func meetingStateChanged() {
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
    static func newestFirst(_ meetings: [Meeting]) -> [Meeting] { meetings.sorted { $0.created > $1.created } }
    /// The controller's copy is the truth for the meeting it shows; the library keeps one for its row and search.
    func keepShownMeetingInLibrary() {
        guard showsMeetingsSpace, let shown = meetings.meeting, !meetingsDeleted.contains(shown.id) else { return }
        if let index = meetingLibrary.firstIndex(where: { $0.id == shown.id }) {
            if meetingLibrary[index] != shown { meetingLibrary[index] = shown }
        } else { meetingLibrary = Self.newestFirst(meetingLibrary + [shown]) }
    }
    func forgetMeeting(_ id: UUID) {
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
    var meetingApp: MeetingApp? { includeZoomSound && meetingAppSoundSupported ? .zoom : nil }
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
    func meetingStore(_ base: URL) -> MeetingStore { MeetingStore(meetingsIn: base, excludedFromBackup: !meetingBackups) }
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
    func updateMeetingWatcher() { meetingWatcher.update(on: meetingRemindersActive) }
    func observeMeetingWatcher() {
        meetingWatcher.captureActive = { [weak self] in self?.meetingReminderBlocked ?? true }
        meetingWatcher.pausedMeeting = { [weak self] in self?.meetings.phase == .paused }
        meetingWatcher.onChange = { [weak self] in self?.meetingReminderChanged() }
        meetingWatcherObserver = meetingWatcher.$shown.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    /// Each reminder starts with the sources setup would use and is announced; the sheet closes with it.
    func meetingReminderChanged() {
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
    func reminderStartFailed(_ failure: String?, announcing: Bool = true) {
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

}

/// A meeting's stretches hold the one session the way a note recording does, so every guard on `phase` and
/// `workerBusy` applies while it captures.
extension AppModel: MeetingHost {
    var microphoneAuthorized: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    var vocabularyBiasTerms: [String] { activeVocabularyBiasTerms }
    var modelManifest: ModelManifest { manifest }
    func modelDirectory() async -> URL { await store.directory }

    /// What holds capture, in order, before whether Within is ready.
    func meetingStartRefusal() -> String? {
        if let holder = meetingCaptureHolder { return holder }
        refreshPermissions()
        return meetingReadinessRefusal
    }
    var meetingCaptureHolder: String? {
        if isQuitting { return "Within is quitting." }
        if isTestingMicrophone { return "Stop the microphone test first." }
        if isRecordingNote { return "Stop your note recording to start meeting notes." }
        if phase == .preparing || phase == .recording || phase == .transcribing { return "Finish dictating to start meeting notes." }
        if phase == .recovery { return "Review your pending dictation first." }
        if hasActivePracticeSession || editingShortcut { return "Finish practice or the shortcut change first." }
        return nil
    }
    var meetingReadinessRefusal: String? {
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

