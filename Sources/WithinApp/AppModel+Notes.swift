import AppKit
import AVFoundation
import Carbon
import Combine
import WithinAppKit
import WithinCore

@MainActor
extension AppModel {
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
    func scheduleNoteSave(_ id: UUID) {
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
    @discardableResult func persistEdited(_ note: Note) -> Bool {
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
    func refuseDictationDuringNote() {
        message = "Stop your note recording to dictate."; notify(); announce(message)
    }
    func refuseDictationDuringMeeting() {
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
    func loadNotes() {
        guard let notesStore else { return }
        let loaded = notesStore.loadAll()
        notes = loaded.documents
        if loaded.unlistable {
            notesMessage = "Your saved notes folder couldn’t be opened on this Mac. Notes were left untouched."
        } else if loaded.unreadable > 0 {
            notesMessage = "\(loaded.unreadable) saved note(s) couldn’t be read and were left untouched."
        }
    }
    @discardableResult func persistNote(_ note: Note) -> Bool {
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
        let vocabularyTerms = activeVocabularyBiasTerms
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
                try await speech.begin(vocabularyTerms: vocabularyTerms)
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
    func noteLiveUpdate(id: UUID, noteID: UUID, confirmed: String, volatile: String) {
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
    @discardableResult func commitNoteRecording(noteID: UUID, text: String) -> NoteCommit {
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
    func startNotePulse(ring: AudioRing, sampleRate: Double, id: UUID) {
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

}
