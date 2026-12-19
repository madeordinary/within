import AppKit
import AVFoundation
import Carbon
import Combine
import WithinAppKit
import WithinCore

@MainActor
extension AppModel {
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
    func refreshHistorySetAsideCount() {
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
    func writeHistory(_ entries: [HistoryEntry]) -> Bool {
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
    func loadHistory() {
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
    func persistHistory() {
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
    func resolveHistory(_ dictation: UUID, to outcome: HistoryOutcome, text: String, app: String?, practice: Bool) {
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
}
