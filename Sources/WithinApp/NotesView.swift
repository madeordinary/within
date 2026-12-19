import SwiftUI
import WithinCore

/// Notes space: saved notes beside a page you can type into or talk into.
struct NotesView: View {
    @ObservedObject var model: AppModel
    @State private var query = ""
    var body: some View {
        HStack(spacing: 0) {
            noteList.frame(width: 250)
            Divider()
            if let note = model.selectedNote {
                NoteEditor(model: model, note: note).id(note.id)
            } else {
                emptyState
            }
        }
    }

    private var noteList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Notes").font(Typography.display(26)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { model.newNote() } label: { Image(systemName: "square.and.pencil").frame(width: 28, height: 26) }
                    .buttonStyle(.borderless).help("New note").accessibilityLabel("New note")
                    .keyboardShortcut("n", modifiers: .command)
            }
            if !model.notes.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Palette.secondary).accessibilityHidden(true)
                    TextField("Search notes", text: $query).textFieldStyle(.plain).accessibilityLabel("Search notes")
                }.font(.system(size: 12)).padding(.horizontal, 10).padding(.vertical, 6)
                    .withinCapsuleWell()
            }
            if !model.notesMessage.isEmpty, model.selectedNote == nil {
                Text(model.notesMessage).font(.system(size: 11)).foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(NoteText.matching(model.notes, query: query)) { note in row(note) }
                }
            }
        }.padding(.horizontal, 16).padding(.top, 30).padding(.bottom, 12)
    }

    private func row(_ note: Note) -> some View {
        let selected = model.selectedNoteID == note.id
        let recording = model.recordingNoteID == note.id
        return Button { model.selectedNoteID = note.id } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if recording { Circle().fill(Palette.accent).frame(width: 7, height: 7).accessibilityHidden(true) }
                    Text(note.displayTitle).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                }
                Text(note.modified.formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 8)
                .background(selected ? Palette.tint : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityLabel(recording ? "\(note.displayTitle), recording" : note.displayTitle)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Text("A page for your thoughts.").font(Typography.display(28))
            Text("Start a note, press Record and talk. Words appear a few seconds after you speak and are saved only on this Mac.")
                .font(.system(size: 13)).foregroundStyle(Palette.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
            Button("New note") { model.newNote() }.primaryAction()
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(32)
    }
}

struct NoteEditor: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meter: RecordingMeter
    let note: Note
    @State private var confirmingDelete = false
    init(model: AppModel, note: Note) { self.model = model; self.meter = model.meter; self.note = note }
    private var recordingThis: Bool { model.recordingNoteID == note.id }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                TextField("Untitled", text: Binding(get: { model.selectedNote?.title ?? "" }, set: { model.updateNote(note.id, title: $0) }))
                    .textFieldStyle(.plain).font(Typography.display(28)).accessibilityLabel("Note title")
                Button { confirmingDelete = true } label: { Image(systemName: "trash").frame(width: 28, height: 26) }
                    .buttonStyle(.borderless).foregroundStyle(Palette.secondary).help("Delete note")
                    .accessibilityLabel("Delete note").disabled(recordingThis)
            }.padding(.horizontal, 32).padding(.top, 30)
            Text(note.created.formatted(date: .complete, time: .shortened))
                .font(.system(size: 11)).foregroundStyle(Palette.secondary).padding(.horizontal, 32).padding(.top, 4)
            TextEditor(text: Binding(get: { model.selectedNote?.body ?? "" }, set: { model.updateNote(note.id, body: $0) }))
                .font(.system(size: 14)).lineSpacing(4).scrollContentBackground(.hidden)
                .padding(.horizontal, 27).padding(.top, 14)
                .accessibilityLabel("Note text")
            recorder.padding(.horizontal, 24).padding(.bottom, 18).padding(.top, 8)
        }.confirmationDialog("Delete this note?", isPresented: $confirmingDelete) {
            Button("Delete note", role: .destructive) { model.deleteNote(note.id) }
            Button("Keep note", role: .cancel) {}
        } message: { Text("It will be removed from this Mac. It cannot be undone.") }
    }

    @ViewBuilder private var recorder: some View {
        VStack(alignment: .leading, spacing: 10) {
            if recordingThis {
                ScrollViewReader { proxy in
                    ScrollView {
                        (Text(model.liveConfirmed) + Text(model.liveVolatile.isEmpty ? "" : " " + model.liveVolatile).foregroundColor(Palette.secondary))
                            .font(.system(size: 14)).frame(maxWidth: .infinity, alignment: .leading).id("tail")
                        if model.liveConfirmed.isEmpty && model.liveVolatile.isEmpty {
                            Text(model.phase == .preparing ? "Getting ready…" : model.phase == .transcribing ? "Saving your words…" : "Listening… words appear here in short bursts, a few seconds behind you.")
                                .font(.system(size: 13)).foregroundStyle(Palette.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.frame(maxHeight: 110)
                        .onChange(of: model.liveVolatile) { _, _ in proxy.scrollTo("tail", anchor: .bottom) }
                }.accessibilityElement(children: .combine).accessibilityLabel("Live transcript")
                HStack(spacing: 12) {
                    LevelBars(levels: LevelBars.seed(Double(meter.level)), color: Palette.accent).accessibilityHidden(true)
                    Text(model.phase == .transcribing ? "Saving…" : String(format: "Recording · %d:%02d", Int(meter.elapsed) / 60, Int(meter.elapsed) % 60))
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                    Spacer()
                    Button("Stop") { model.stop() }.primaryAction().disabled(model.phase != .recording && model.phase != .preparing)
                        .accessibilityLabel("Stop recording and save")
                }
            } else {
                HStack(spacing: 12) {
                    // While a meeting is open the hint and a tooltip give the reason Record is disabled; otherwise there is no tooltip.
                    let meeting = model.activeCapture == .meeting
                    Button { model.startNoteRecording(note.id) } label: { Label("Record", systemImage: "mic.fill") }
                        .primaryAction().disabled(!model.canStart || model.isRecordingNote || meeting)
                        .accessibilityHint(meeting ? AppModel.meetingNoteRefusal : "Starts the microphone and adds your words to this note")
                        .help(meeting ? AppModel.meetingNoteRefusal : "")
                    Text(model.selectedInputName).font(.system(size: 12)).foregroundStyle(Palette.secondary).lineLimit(1)
                    Spacer()
                    if model.savingNoteIDs.contains(note.id) {
                        Label("Saving…", systemImage: "clock").font(.system(size: 11)).foregroundStyle(Palette.secondary)
                            .lineLimit(1).fixedSize()
                    } else if !model.unsavedNoteIDs.contains(note.id) {
                        Label("Saved on this Mac", systemImage: "lock.shield").font(.system(size: 11)).foregroundStyle(Palette.secondary)
                            .lineLimit(1).fixedSize()
                    }
                }
                // A disabled Record says why.
                if model.activeCapture == .meeting && model.notesMessage != AppModel.meetingNoteRefusal {
                    Text(AppModel.meetingNoteRefusal).font(.system(size: 11)).foregroundStyle(Palette.secondary)
                }
            }
            // Save state is per note, recording or not; a failed write gets its own row so narrow windows keep the retry.
            if model.unsavedNoteIDs.contains(note.id) {
                HStack(spacing: 8) {
                    Label("This note isn’t saved on this Mac yet.", systemImage: "exclamationmark.triangle")
                        .font(.system(size: 11)).foregroundStyle(Palette.warning)
                    Spacer(minLength: 4)
                    Button("Try again") { model.retrySavingNote(note.id) }.quietAction()
                }
            }
            // The save-failure text belongs to one note and is shown by the row above, never under another note.
            if !model.notesMessage.isEmpty, model.notesMessage != AppModel.noteSaveFailure {
                Text(model.notesMessage).font(.system(size: 11)).foregroundStyle(Palette.warning)
            }
        }.padding(14).withinWell()
    }
}
