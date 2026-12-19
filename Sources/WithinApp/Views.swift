import AppKit
import SwiftUI
import WithinCore

enum AppPage { case home, history, notes, meetings, settings, help, setup, recovery }

/// Presentation state is transient; navigating never starts capture or clears words.
@MainActor
final class AppNavigation: ObservableObject {
    @Published private(set) var page: AppPage = .home
    @Published private(set) var practiceExpanded = false
    @Published var setupStep = 0
    private var history: [AppPage] = []
    var backDestination: AppPage { history.last ?? .home }
    var showsPractice: Bool { page == .home && practiceExpanded }

    @discardableResult
    func navigate(to destination: AppPage, practice: Bool? = nil, back: Bool = false,
                  model: AppModel, blocked: Bool, confirmPracticeExit: () -> Bool) -> Bool {
        guard !blocked, !model.editingShortcut else { return false }
        let leavesPractice = destination != .home || practice == false
        guard !leavesPractice || allowPracticeExit(model: model, confirm: confirmPracticeExit) else { return false }
        guard destination != .recovery || model.hasWordsToReview else { return false }
        guard destination != .meetings || model.showsMeetingsSpace else { return false }
        if destination == .home { history.removeAll() }
        else if destination != page {
            if back { _ = history.popLast() } else { history.append(page) }
        }
        page = destination
        if let practice { practiceExpanded = practice }
        return true
    }

    func allowPracticeExit(model: AppModel, confirm: () -> Bool) -> Bool {
        guard model.hasActivePracticeSession else { return true }
        let id = model.session.id
        guard confirm() else { return false }
        // A result or a later session can arrive while a native alert is open.
        if model.shouldCancelPracticeOnClose(sessionID: id) { model.cancel() }
        return model.phase != .recovery && !model.hasActivePracticeSession
    }

    func recoveryDismissed() { page = .home; history.removeAll() }
}

struct AppWindowView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var navigation: AppNavigation
    var togglePractice: (Bool) -> Void
    /// Sidebar choices route through the app delegate so dialog, shortcut-editing and practice-exit guards apply.
    var navigate: (AppPage) -> Void = { _ in }
    var openSettings: (String?) -> Void = { _ in }
    var body: some View {
        Group {
            if navigation.page == .setup {
                SetupView(model: model, done: { model.showMain?() }, step: $navigation.setupStep)
            } else {
                HStack(spacing: 0) {
                    SidebarView(model: model, page: navigation.page, navigate: navigate, openSettings: openSettings)
                    let panel = RoundedRectangle(cornerRadius: 12, style: .continuous)
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .environment(\.insetPanel, true)
                        .background(Palette.canvas, in: panel).clipShape(panel)
                        .overlay(panel.strokeBorder(Palette.line))
                        .padding(.vertical, 10).padding(.trailing, 10)
                }.background(Palette.sidebar)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.canvas).foregroundStyle(Palette.text).tint(Palette.accent)
    }
    @ViewBuilder private var content: some View {
        switch navigation.page {
        case .home, .setup:
            MainView(model: model, practiceExpanded: navigation.practiceExpanded, togglePractice: togglePractice, showMeeting: { navigate(.meetings) },
                     showHistory: { navigate(.history) })
        case .history: HistoryPage(model: model)
        case .settings: SettingsPage(model: model)
        case .notes: NotesView(model: model)
        case .meetings: MeetingsView(model: model, meetings: model.meetings)
        case .help: HelpView(model: model)
        case .recovery: RecoveryView(model: model)
        }
    }
}

/// Spaces appear only once they work: Home, History and Notes, and Meetings only behind its developer default. No placeholder
/// tabs. Words waiting for review are part of Home, so Home carries their notice instead of a row that comes and goes.
struct SidebarView: View {
    @ObservedObject var model: AppModel
    let page: AppPage
    var navigate: (AppPage) -> Void
    var openSettings: (String?) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Brand(compact: true).padding(.horizontal, 10).padding(.top, 46).padding(.bottom, 22)
            item("Home", icon: "house", selected: page == .home, emphasized: model.hasWordsToReview,
                 badge: model.hasWordsToReview ? "To review" : nil) { navigate(.home) }
            item("History", icon: "clock.arrow.circlepath", selected: page == .history) { navigate(.history) }
            item("Notes", icon: "note.text", selected: page == .notes, emphasized: model.isRecordingNote) { navigate(.notes) }
            if model.showsMeetingsSpace {
                item("Meetings", icon: "person.2.wave.2", selected: page == .meetings, emphasized: model.activeCapture == .meeting,
                     badge: Self.meetingsBadge(phase: model.meetings.phase, toReview: model.meetingsToReview.count)) { navigate(.meetings) }
            }
            Spacer(minLength: 24)
            // Settings is a page; its sections are tabs on the page, so this row never expands or moves the rows below.
            item("Settings", icon: "gearshape", selected: page == .settings, attention: model.dictionaryAttentionLine != nil) { openSettings(nil) }
            item("Help", icon: "questionmark.circle", selected: page == .help) { navigate(.help) }
        }.padding(.horizontal, 10).padding(.bottom, 14).frame(width: 196)
    }
    /// The Meetings row's words, which are also its accessibility value: the open meeting's state, or how many
    /// meetings Within recovered at launch that haven't been opened yet.
    static func meetingsBadge(phase: MeetingLifecycle.Phase, toReview: Int) -> String? {
        switch phase {
        case .preparing, .recording: return "Recording"
        case .pausing, .paused: return "Paused"
        case .finishing: return "Finishing"
        case .discarding: return "Discarding"
        case .idle, .finished: return toReview > 0 ? "\(toReview) to review" : nil
        }
    }
    private func item(_ title: String, icon: String, selected: Bool, indent: Bool = false, emphasized: Bool = false,
                      filled: Bool = true, attention: Bool = false, badge: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon).frame(width: 18)
                    .foregroundStyle(selected || emphasized ? Palette.accent : Palette.secondary)
                // The text badge is the notice; the dot alone is colour only.
                if let badge {
                    HStack(spacing: 4) {
                        Text(title).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(badge).font(.system(size: 9, weight: .semibold)).lineLimit(1).fixedSize()
                            .foregroundStyle(emphasized ? Palette.accent : Palette.secondary)
                            .padding(.horizontal, 4).padding(.vertical, 2).background(selected ? Palette.surface : Palette.tint, in: Capsule())
                            .accessibilityHidden(true)
                    }
                } else {
                    Text(title)
                    Spacer(minLength: 0)
                    if emphasized { Circle().fill(Palette.accent).frame(width: 7, height: 7).accessibilityHidden(true) }
                }
                if attention {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(Palette.warning)
                        .accessibilityLabel("Needs attention")
                }
            }.font(.system(size: indent ? 12 : 13, weight: selected ? .semibold : .regular))
                .padding(.leading, indent ? 20 : 10).padding(.trailing, 10).padding(.vertical, indent ? 5 : 7)
                .background(selected && filled ? Palette.tint : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).modifier(SidebarBadgeValue(badge: badge))
    }
}

/// Only a row with a badge gets an accessibility value; every other row stays exactly as it was.
private struct SidebarBadgeValue: ViewModifier {
    let badge: String?
    func body(content: Content) -> some View {
        if let badge { content.accessibilityValue(badge) } else { content }
    }
}

/// Home: what needs you first. Words waiting for review, then the latest dictation, then today's last few. How
/// dictation is set up is one line here; changing it happens in Settings. Setup controls appear only when they need you.
struct MainView: View {
    @ObservedObject var model: AppModel
    var practiceExpanded = false
    var togglePractice: (Bool) -> Void = { _ in }
    /// Opens the Meetings space while a meeting is open.
    var showMeeting: (() -> Void)?
    var showHistory: () -> Void = {}
    @FocusState private var changeFocus: LastDictationChangeRow.Control?
    /// VoiceOver's cursor on the row; keyboard focus alone can't reach buttons while keyboard navigation is off.
    @AccessibilityFocusState private var changeVoiceOverFocus: LastDictationChangeRow.Control?
    @State private var statusFocusRequest = 0
    private var needsSetup: Bool { !model.modelInstalled || !model.microphoneAllowed }
    private var title: String {
        if model.activeCapture == .meeting { return model.meetings.homeStatus }
        switch model.phase {
        case .preparing: return "Getting ready to listen"
        case .recording: return model.audioFlowing ? "Listening to you" : "Starting your microphone"
        case .transcribing: return "Finishing your words"
        case .recovery: return "Your words are waiting"
        case .ready:
            if needsSetup { return "Make yourself at home" }
            if !model.selectedInputAvailable { return "Your microphone is unavailable" }
            if model.modelBusy || model.workerBusy { return "Preparing local speech" }
            if !model.modelVerified { return "Your model needs attention" }
            if model.dictationShortcut.isModifierOnly && !model.accessibilityAllowed { return "Allow access for your shortcut" }
            return model.shortcutAvailable ? "Ready to dictate" : "Choose an available shortcut"
        }
    }
    private var subtitle: String {
        if model.activeCapture == .meeting { return "Dictation is off until you finish the meeting." }
        switch model.phase {
        case .preparing: return model.isPracticeSession ? "Your words will appear in the practice area below." : "Your words will go to the text field you chose."
        case .recording:
            if model.isRecordingNote { return "Speak into your note. Choose Stop in Notes when you’re done." }
            return model.mode == .hold ? "Release your shortcut to finish, or Escape to cancel."
                : model.mode == .hybrid ? "Release or press your shortcut again to finish, or Escape to cancel."
                : "Press your shortcut again to finish, or Escape to cancel."
        case .transcribing: return model.isPracticeSession ? "Your practice words are finishing on this Mac." : "Keep your cursor in place while transcription finishes."
        case .recovery: return model.heldWords.count < AppModel.heldWordsLimit
            ? "Your words are still here. Review them, or use your shortcut to start another dictation."
            : "Your words are still here. Review them before starting again."
        case .ready:
            if needsSetup { return "A few choices, then a little more room to think." }
            if !model.selectedInputAvailable { return "Reconnect your microphone, or choose an input below." }
            if model.modelBusy || model.workerBusy { return "Your microphone stays off while local speech gets ready." }
            if !model.modelVerified { return "Review your local model before you dictate." }
            if !model.shortcutAvailable { return "You can still use the Start button in Practice." }
            return practiceExpanded ? "Try a few words below, or choose a text field in another app." : "Choose a text field in another app, then use your shortcut."
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(title).font(Typography.display(30)).accessibilityAddTraits(.isHeader)
                        Text(subtitle)
                            .font(.system(size: 13)).foregroundStyle(Palette.secondary)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        SessionStatusView(model: model, focusRequest: statusFocusRequest, showMeeting: showMeeting, reviewOnPage: true)
                        if !needsSetup { HomeSetupLine(model: model) }
                    }
                    // The dictionary can't do what the user set up; the words are written as transcribed.
                    if let line = model.dictionaryAttentionLine {
                        HStack(spacing: 10) {
                            Label(line, systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(Palette.warning)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("Open dictionary", action: model.openDictionarySettings).quietAction()
                        }
                    }
                    if model.hasWordsToReview { HomeReviewSection(model: model) }
                    if let release = model.availableUpdate {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.down.circle").foregroundStyle(Palette.accent).accessibilityHidden(true)
                            Text("\(release.title) is available.").font(.system(size: 12, weight: .medium))
                            Spacer()
                            Button("View") { model.showAboutSettings?() }.quietAction()
                        }.withinSurface(padding: 12)
                    }
                    if model.modelInstalled && !model.modelBusy && !model.modelVerified {
                        ModelPanel(model: model).withinSurface()
                    }
                    if needsSetup {
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Local model & permissions").fontWeight(.semibold)
                                Text("Nothing records until you start.").font(.system(size: 12)).foregroundStyle(Palette.secondary)
                            }
                            Spacer()
                            Button("Continue setup") { model.showSetup?() }.primaryAction()
                        }.withinSurface()
                    } else {
                        // Only what needs fixing shows here; everything else about setup lives in Settings.
                        if !model.selectedInputAvailable {
                            MicrophoneControls(model: model).withinSurface(padding: 14)
                        }
                        if !model.accessibilityAllowed {
                            PermissionRow(title: "Accessibility", detail: "Allow insertion into other apps. Practice and Copy are available without it.", allowed: false, action: model.requestAccessibility)
                        }
                        if !model.shortcutAvailable && !(model.dictationShortcut.isModifierOnly && !model.accessibilityAllowed) {
                            HStack(spacing: 10) {
                                Label("This shortcut is in use. Choose another in Settings or use the menu bar.", systemImage: "exclamationmark.triangle")
                                    .font(.system(size: 12)).foregroundStyle(Palette.warning).fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 8)
                                Button("Choose…") { model.showGeneralSettings?() }.quietAction()
                                    .accessibilityLabel("Choose another shortcut in Settings")
                            }
                        }
                    }
                    let recent = model.recentDictation.flatMap { $0.isExpired(at: Date()) ? nil : $0 }
                    let showsChange = model.lastDictationChange != nil || model.lastChangeExpiredWhileFocused
                    // The original transcription sits under the card only when it belongs to the same dictation.
                    let changeIsLatest = recent != nil && model.lastDictationChange?.sessionID == recent?.sessionID
                    if recent != nil || showsChange {
                        VStack(alignment: .leading, spacing: 8) {
                            HomeSectionTitle(recent != nil ? "Latest" : "Original transcription")
                            if let recent {
                                LatestDictationCard(model: model, recent: recent) { statusFocusRequest += 1 }
                            }
                            if showsChange {
                                if recent != nil && !changeIsLatest { HomeSectionTitle("Original transcription").padding(.top, 8) }
                                LastDictationChangeRow(model: model, focus: $changeFocus, voiceOverFocus: $changeVoiceOverFocus) { statusFocusRequest += 1 }
                                    .id("lastChange")
                            }
                        }
                    }
                    if !needsSetup || model.historyRetention != nil {
                        HomeHistorySummary(model: model, showHistory: showHistory, openSettings: { model.showHistorySettings?() })
                    }
                    WithinDisclosure(isExpanded: Binding(get: { practiceExpanded }, set: togglePractice)) {
                        Label("Try dictation here", systemImage: "mic").font(.system(size: 13, weight: .semibold))
                    } content: {
                        PracticeView(model: model, embedded: true).padding(.top, 14)
                    }.withinSurface(padding: 14).id("practice")
                }.padding(.horizontal, 32).padding(.top, 30).padding(.bottom, 16)
            }
            .onChange(of: practiceExpanded) { _, expanded in
                if expanded { proxy.scrollTo("practice", anchor: .top) }
            }
            .onAppear {
                if practiceExpanded { proxy.scrollTo("practice", anchor: .top) }
                if model.lastChangeFocusRequested { focusLastChange(proxy) }
            }
            .onChange(of: model.lastChangeFocusRequested) { _, requested in if requested { focusLastChange(proxy) } }
            .onChange(of: changeFocus) { lastChangeFocusChanged() }
            .onChange(of: changeVoiceOverFocus) { lastChangeFocusChanged() }
            }
            PrivacyFooter(text: model.privacySummary)
        }.frame(minWidth: 460, minHeight: 460).foregroundStyle(Palette.text).tint(Palette.accent)
            .onAppear { model.refreshPermissions(); model.pruneHistory() }
    }
    /// From the menu bar: shows the row with Copy original transcription focused. Nothing is copied.
    private func focusLastChange(_ proxy: ScrollViewProxy) {
        model.lastChangeFocusRequested = false
        guard model.lastDictationChange != nil else { return }
        proxy.scrollTo("lastChange", anchor: .top); changeFocus = .copy; changeVoiceOverFocus = .copy
    }
    /// Keyboard or VoiceOver focus on the row defers the 5-minute removal until both have left.
    private func lastChangeFocusChanged() {
        if changeFocus == nil && changeVoiceOverFocus == nil { model.lastChangeRowLostFocus() } else { model.lastChangeRowHasFocus = true }
    }
}


/// A small heading for a part of Home: "Waiting for review", "Latest", "Today".
struct HomeSectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 12, weight: .bold)).foregroundStyle(Palette.secondary).accessibilityAddTraits(.isHeader)
    }
}

/// How dictation is set up, in one line: the shortcut and gesture, the microphone, and cleanup when it's on.
struct HomeSetupLine: View {
    @ObservedObject var model: AppModel
    static func summary(_ model: AppModel) -> String {
        [model.shortcutLabel + (model.mode == .hold ? ", hold to talk" : model.mode == .hybrid ? ", tap or hold" : ", press to start"), model.microphoneName,
         model.cleanupEnabled ? "Clean up my words on" : nil].compactMap { $0 }.joined(separator: " · ")
    }
    var body: some View {
        HStack(spacing: 8) {
            Text(Self.summary(model)).font(.system(size: 12)).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle)
            Button("Change…") { model.showGeneralSettings?() }.buttonStyle(.link).font(.system(size: 12)).foregroundStyle(Palette.accent).fixedSize()
                .accessibilityLabel("Change the shortcut in Settings")
        }
    }
}

/// Words waiting for review, at the top of Home: the pending dictation with Insert, Copy and Discard, and a line for
/// earlier words. The review page keeps the rest: the original transcription and each earlier dictation.
struct HomeReviewSection: View {
    @ObservedObject var model: AppModel
    /// The dictation a Discard confirmation was opened for: a newer one reaching review meanwhile is never discarded.
    @State private var discardingSession: UUID?
    private var busy: Bool { model.workerBusy || model.returning || model.insertingLast }
    private var reviewLabel: String {
        let extras = [model.session.dictionaryChanges.isEmpty ? nil : "both versions of these words", model.heldWords.isEmpty ? nil : "earlier words"].compactMap { $0 }
        return extras.isEmpty ? "Review" : "Review, with " + extras.joined(separator: " and ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HomeSectionTitle("Waiting for review")
            if model.phase == .recovery { pending }
            if !model.heldWords.isEmpty { earlier }
        }
        .confirmationDialog("Discard these words?", isPresented: Binding(get: { discardingSession != nil }, set: { if !$0 { discardingSession = nil } })) {
            Button("Discard words", role: .destructive) {
                if let id = discardingSession, model.session.isCurrent(id) { model.discardPendingWords() }
                discardingSession = nil
            }
            Button("Keep words", role: .cancel) { discardingSession = nil }
        } message: { Text("This removes the pending dictation. It cannot be undone.") }
        .onChange(of: model.session.id) { discardingSession = nil }
        .onChange(of: model.boundaryCount) { discardingSession = nil }
    }
    private var pending: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Label("Waiting", systemImage: "exclamationmark.circle").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.warning)
                if let app = model.recoveryAppName {
                    Text("· Meant for \(app)").font(.system(size: 12)).foregroundStyle(Palette.secondary)
                }
            }
            if !model.recoveryDetail.isEmpty {
                Text(model.recoveryDetail).font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text(model.pendingText).font(.system(size: 15)).lineSpacing(3).lineLimit(4).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).accessibilityLabel("Pending dictation").accessibilityValue(model.pendingText)
            // Insert and Copy use whichever version is showing; the review page switches between them.
            if !model.session.dictionaryChanges.isEmpty {
                Text(model.session.showingOriginal ? "Showing the original transcription."
                     : "\(AppModel.changeSummary(model.session.dictionaryChanges)). Showing \(AppModel.editedName(model.session.dictionaryChanges)).")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
            // At the narrowest window the review link moves under the actions instead of squeezing them.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions; Spacer(minLength: 8); reviewLink }
                VStack(alignment: .leading, spacing: 8) { HStack(spacing: 8) { actions }; reviewLink }
            }
            Text("Copy uses your clipboard. Other apps, clipboard managers, and Universal Clipboard may read or sync these words.")
                .font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
        }.withinSurface(padding: 16)
    }
    @ViewBuilder private var actions: some View {
        Button("Insert into \(model.targetName)", action: model.returnToOriginal).lineLimit(1).truncationMode(.middle)
            .buttonStyle(CapsuleButtonStyle(prominent: model.canReturn)).disabled(!model.canReturn || model.workerBusy)
        Button("Copy") { model.copyPending() }.fixedSize().buttonStyle(CapsuleButtonStyle(prominent: !model.canReturn)).disabled(busy)
        Button("Discard…", role: .destructive) { discardingSession = model.session.id }.fixedSize().quietAction().disabled(busy)
    }
    private var reviewLink: some View {
        Button("Review…") { model.showRecovery?() }.buttonStyle(.link).foregroundStyle(Palette.accent).fixedSize()
            .accessibilityLabel(reviewLabel)
    }
    private var earlier: some View {
        HStack(spacing: 10) {
            Image(systemName: "tray.full").foregroundStyle(Palette.secondary).accessibilityHidden(true)
            Text(model.heldWords.count == 1 ? "1 earlier dictation is waiting." : "\(model.heldWords.count) earlier dictations are waiting.")
                .font(.system(size: 12))
            Spacer(minLength: 8)
            Button("Review…") { model.showRecovery?() }.quietAction().accessibilityLabel("Review earlier words")
        }.withinSurface(padding: 12)
    }
}

/// The newest dictation, in memory for five minutes: where it went, its words, Copy, and how to insert it again.
/// Insert Last Dictation types into the app in front, so it runs from the menu bar or ⌃⌘V, never from this window.
struct LatestDictationCard: View {
    @ObservedObject var model: AppModel
    let recent: RecentDictation
    /// Called when the card goes (5 minutes, lock, sleep) while VoiceOver is on its Copy button, so VoiceOver moves to
    /// the status line instead of losing its place.
    var removedWhileFocused: () -> Void = {}
    @AccessibilityFocusState private var copyVoiceOverFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text([recent.placeLabel, recent.date.formatted(date: .omitted, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            Text(recent.text).font(.system(size: 14)).lineSpacing(2).lineLimit(3).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(alignment: .center, spacing: 12) {
                Button("Copy", action: { model.copyRecentDictation() }).quietAction().accessibilityLabel("Copy last dictation")
                    .accessibilityFocused($copyVoiceOverFocused)
                if model.showsPersonalDictionary {
                    Button("Fix a word…", action: model.openDictionarySettings).quietAction()
                        .help("Teach Within how to spell a word in Settings → Dictionary")
                }
                Text(model.insertLastShortcutActive ? "To insert it again, click into a text field and press ⌃⌘V."
                     : "To insert it again, click into a text field, then choose Insert Last Dictation in the menu bar.")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text((recent.keptInHistory ? "This card is kept in memory for 5 minutes; History keeps its own entry." : "Kept in memory for 5 minutes, never saved.")
                 + " Copy uses your clipboard; other apps and Universal Clipboard may read or sync it.")
                .font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
        }.withinSurface(padding: 14)
            .accessibilityElement(children: .contain).accessibilityLabel("Last dictation")
            .onDisappear { if copyVoiceOverFocused { removedWhileFocused() } }
    }
}

/// Home's view of History: the one-time choice while it's undecided, then today's last three dictations.
/// With History off, Home says nothing more; the History page explains how to turn it on.
struct HomeHistorySummary: View {
    @ObservedObject var model: AppModel
    var showHistory: () -> Void
    var openSettings: () -> Void
    private var keeping: Bool { model.historyRetention?.keepsHistory == true }
    var body: some View {
        if model.historyRetention == nil {
            HistoryOptInCard(model: model)
        } else if model.historyNeedsReconfirmation && keeping {
            HistoryReconfirmCard(model: model, openSettings: openSettings)
        } else if keeping {
            let today = model.history.filter { Calendar.current.isDateInToday($0.date) }.sorted { $0.date > $1.date }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    HomeSectionTitle("Today")
                    Spacer()
                    Button("See all in History", action: showHistory).buttonStyle(.link).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                }
                if !model.historyMessage.isEmpty {
                    Text(model.historyMessage).font(.system(size: 11)).foregroundStyle(Palette.secondary)
                }
                if today.isEmpty {
                    Text("Nothing yet today. Words you insert, copy or leave for review appear here and in History.")
                        .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(today.prefix(3).enumerated()), id: \.element.id) { index, entry in
                            if index > 0 { Divider().padding(.leading, 84) }
                            HistoryRow(entry: entry, copy: { model.copyHistoryEntry(entry) }, delete: { model.deleteHistoryEntry(entry.id) })
                        }
                    }.withinSurface(padding: 2)
                }
            }
        }
    }
}

/// The original transcription after your spellings left Within. Kept in memory only, for up to five minutes.
struct LastDictationChangeRow: View {
    enum Control { case copy, hide }
    @ObservedObject var model: AppModel
    var focus: FocusState<Control?>.Binding
    var voiceOverFocus: AccessibilityFocusState<Control?>.Binding
    /// Called when the row removes itself, so focus can move to the status line.
    var removed: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let change = model.lastDictationChange {
                Text("\(AppModel.changeSummary(change.changes)) in a dictation at \(change.time.formatted(date: .omitted, time: .shortened)).")
                    .font(.system(size: 12, weight: .medium))
                Group {
                    DictionaryPairsText(changes: change.changes)
                    Text("Kept in memory until a newer dictation changes words, for up to 5 minutes.")
                }.font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                // The limit passed while a button here had focus: the words are gone; the row goes when focus leaves.
                Text("The original transcription is no longer kept.").font(.system(size: 12, weight: .medium))
            }
            if model.lastChangeCopyFailed {
                Text("Copy failed. The original transcription is still here.").font(.system(size: 11)).foregroundStyle(Palette.warning)
            }
            HStack(spacing: 10) {
                Button("Copy original transcription") {
                    model.copyLastOriginal()
                    if model.lastDictationChange == nil { removed() }
                }.quietAction().focused(focus, equals: .copy).accessibilityFocused(voiceOverFocus, equals: .copy)
                Button("Hide") { model.dismissLastDictationChange(); removed() }.quietAction()
                    .accessibilityLabel("Hide changes").focused(focus, equals: .hide).accessibilityFocused(voiceOverFocus, equals: .hide)
            }
            Text("Copy uses your clipboard. Other apps, clipboard managers, and Universal Clipboard may read or sync these words.")
                .font(.system(size: 11)).foregroundStyle(Palette.secondary)
        }.withinSurface(padding: 12)
            .onDisappear { model.lastChangeRowLostFocus() }
    }
}

/// Dictionary changes as "gira → Jira" on screen and "gira changed to Jira" for VoiceOver: up to three, then "and 2 more".
struct DictionaryPairsText: View {
    var prefix = ""
    let changes: [DictionaryChange]
    private func pairs(_ joiner: String) -> String {
        var seen = Set<[String]>()
        // A word Clean up my words removed reads "“uh” removed ×3"; a dictionary change reads "gira → Jira".
        let counts = Dictionary(changes.map { ([$0.transcribed, $0.written], 1) }, uniquingKeysWith: +)
        let pairs = changes.filter { seen.insert([$0.transcribed, $0.written]).inserted }.map { change -> String in
            let times = counts[[change.transcribed, change.written], default: 1]
            let pair = change.isCleanup ? "“\(change.transcribed)” removed" : change.transcribed + joiner + change.written
            return times > 1 ? (joiner == " → " ? "\(pair) ×\(times)" : "\(pair) \(times) times") : pair
        }
        let shown = pairs.prefix(3).joined(separator: ", ")
        return prefix + (pairs.count > 3 ? "\(shown), and \(pairs.count - 3) more." : shown + ".")
    }
    var body: some View { Text(pairs(" → ")).accessibilityLabel(pairs(" changed to ")) }
}

struct SessionStatusView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meter: RecordingMeter
    /// Changing it moves VoiceOver to the status message after a control removed itself.
    var focusRequest = 0
    /// The meeting's own screen; the only control while a meeting is open.
    var showMeeting: (() -> Void)?
    /// Home shows waiting words in their own section, so its status line doesn't repeat a Review button.
    var reviewOnPage = false
    init(model: AppModel, focusRequest: Int = 0, showMeeting: (() -> Void)? = nil, reviewOnPage: Bool = false) {
        self.model = model; self.meter = model.meter
        self.focusRequest = focusRequest; self.showMeeting = showMeeting; self.reviewOnPage = reviewOnPage
    }
    @AccessibilityFocusState private var messageFocused: Bool
    /// Dictation's Stop and Cancel would end a meeting's session, so a meeting gets its own status and none of them.
    static func showsDictationControls(_ model: AppModel) -> Bool { model.activeCapture != .meeting }
    var body: some View {
        if !Self.showsDictationControls(model) {
            // No Stop or Cancel: the meeting's own screen has Pause, Finish and Discard.
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    MeetingStatusText(meetings: model.meetings)
                    if !model.message.isEmpty {
                        Text(model.message).font(.system(size: 12)).foregroundStyle(Palette.secondary).lineLimit(2)
                            .accessibilityFocused($messageFocused)
                    }
                }.padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Palette.tint.opacity(0.5), in: Capsule())
                Spacer(minLength: 6)
                if let showMeeting, model.showsMeetingsSpace { Button("Show meeting", action: showMeeting).primaryAction() }
            }.onChange(of: focusRequest) { messageFocused = true }
        } else {
            dictationStatus
        }
    }
    /// The message beside the microphone state, without a closing "Microphone off." the label already shows.
    static func statusDetail(_ message: String, microphoneOffShown: Bool) -> String {
        guard microphoneOffShown, message.hasSuffix("Microphone off.") else { return message }
        return String(message.dropLast("Microphone off.".count)).trimmingCharacters(in: .whitespaces)
    }
    private var dictationStatus: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                let micActive = model.phase == .recording || model.isTestingMicrophone
                Image(systemName: micActive ? "mic.fill" : model.phase == .recovery ? "text.bubble" : "mic.slash")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(micActive ? Palette.accent : Palette.secondary)
                    .accessibilityHidden(true)
                Text(model.isTestingMicrophone ? "Testing microphone" : model.phase == .recording ? (model.audioFlowing ? "Microphone on · \(Int(meter.elapsed))s" : "Starting microphone…") : "Microphone off")
                    .font(.system(size: 12, weight: .semibold))
                let detail = Self.statusDetail(model.message, microphoneOffShown: !micActive)
                if !detail.isEmpty {
                    Text(detail).font(.system(size: 12)).foregroundStyle(Palette.secondary).lineLimit(2)
                }
            }.accessibilityElement(children: .combine).accessibilityFocused($messageFocused)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Palette.tint.opacity(0.5), in: Capsule())
            Spacer(minLength: 6)
            if model.isActive {
                if model.isRecordingNote {
                    Button("Stop & Save", action: model.stop).primaryAction()
                } else {
                    Button("Stop", action: model.stop).primaryAction()
                    Button("Cancel", action: model.cancel).quietAction()
                }
            }
            else if !reviewOnPage, model.phase == .recovery || (!model.heldWords.isEmpty && !model.workerBusy) { Button("Review words") { model.showRecovery?() }.primaryAction() }
            else if model.workerBusy { ProgressView().controlSize(.small).accessibilityLabel("Finishing current work") }
        }.onChange(of: focusRequest) { messageFocused = true }
    }
}

extension MeetingController {
    /// Home's words for an open meeting. Draining after the sources stopped never reads as listening.
    var homeStatus: String {
        switch phase {
        case .pausing: return "Pausing meeting notes"
        case .finishing: return "Finishing meeting notes"
        case .discarding: return "Discarding meeting notes"
        case .paused: return "Meeting notes are paused"
        default: return "Meeting notes are on"
        }
    }
    /// A stretch starting or recording; the microphone is off while one drains or the meeting is paused.
    var listening: Bool { phase == .preparing || phase == .recording }
}

/// The Home status while meeting notes are open, read from the controller so its time keeps up on its own.
private struct MeetingStatusText: View {
    @ObservedObject var meetings: MeetingController
    private var state: String { meetings.homeStatus }
    var body: some View {
        let seconds = max(0, Int(meetings.elapsed))
        HStack(spacing: 8) {
            Image(systemName: meetings.listening ? "mic.fill" : "mic.slash")
                .font(.system(size: 11, weight: .medium)).foregroundStyle(meetings.listening ? Palette.accent : Palette.secondary)
                .accessibilityHidden(true)
            Text("\(state) · \(seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%d:%02d", seconds / 60, seconds % 60))")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .accessibilityLabel("\(state), \(Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide)))")
        }
    }
}

struct SetupView: View {
    @ObservedObject var model: AppModel
    var done: () -> Void = {}
    @Binding var step: Int
    @State private var pendingHistoryChoice: HistoryRetention?
    @State private var pendingHistoryRemoval = 0
    @State private var historyUnreadable = false
    private let steps = ["Welcome", "Microphone", "Local speech", "Shortcut", "Choices"]
    private var lastStep: Int { steps.count - 1 }
    /// Shows Off until the person picks a period. Picking one applies it at once, as in Settings; finishing records
    /// Off only when nothing was ever chosen, so an earlier choice stays as it was.
    private var chosenHistory: HistoryRetention { model.historyRetention ?? .off }
    private var chosenUpdates: Bool { model.automaticUpdateChecks ?? false }
    /// The update choice applies when tapped, as history does, so a later change in Settings is never written over.
    /// Finishing only records Off when nothing was ever chosen.
    private func saveChoices() {
        if model.automaticUpdateChecks == nil { model.setAutomaticUpdateChecks(false) }
        model.recordHistoryOffIfUnchosen()
    }
    private var canContinue: Bool {
        if step == 1 { return model.microphoneAllowed && model.selectedInputAvailable }
        // Step 2 (Local speech) never blocks continuing so users can finish setup while the model downloads.
        return true
    }
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    ForEach(steps.indices, id: \.self) { index in
                        Capsule().fill(index <= step ? Palette.text : Palette.line.opacity(0.6)).frame(height: 4)
                    }
                }.accessibilityElement(children: .ignore)
                    .accessibilityLabel("Setup progress")
                    .accessibilityValue("Step \(step + 1) of \(steps.count): \(steps[step])")
                HStack {
                    Text(steps[step]).fontWeight(.medium)
                    Spacer()
                    Text("\(step + 1) of \(steps.count)")
                }
                .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }.padding(.horizontal, 28).padding(.top, 24).padding(.bottom, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if step == 0 {
                        Brand().padding(.vertical, 8)
                        heading("Your voice, on your Mac.", detail: "Dictate into the text field you choose. Let’s set up your microphone and a shortcut that feels right.")
                        VStack(alignment: .leading, spacing: 20) {
                            welcomeRow("desktopcomputer", title: "Transcribed here", detail: "One model download, then speech to text on your Mac.")
                            welcomeRow("mic", title: "You start every recording", detail: "Setup and permissions never turn on your microphone.")
                            welcomeRow("lock.shield", title: "No account. History only if you choose.", detail: "Audio stays in memory. Saved words never leave this Mac. Copy is always your choice.")
                        }.withinSurface()
                    } else if step == 1 {
                        heading("Choose your microphone.", detail: "Use your Mac’s mic, a headset, or an external microphone. You can change this again before you practice.")
                        VStack(alignment: .leading, spacing: 16) {
                            MicrophoneControls(model: model)
                            Divider()
                            PermissionRow(title: "Microphone access", detail: "Lets Within hear you when you start dictation. Allowing access doesn’t start a recording.", allowed: model.microphoneAllowed, action: model.requestMicrophone)
                        }.withinSurface()
                        PermissionRow(title: "Type into other apps", detail: "Accessibility places words at your cursor and enables modifier-only shortcuts. You can practice with the Start button without it.", allowed: model.accessibilityAllowed, action: model.requestAccessibility)
                            .withinSurface()
                    } else if step == 2 {
                        heading(model.modelVerified ? "Local speech is ready." : "Keep transcription local.", detail: model.modelVerified ? "Your speech model is installed. You can dictate without an internet connection." : "Download the speech model once. Your recordings and transcripts aren’t sent to a transcription service.")
                        ModelPanel(model: model, allowRemoval: !model.modelVerified).withinSurface()
                        if model.modelDownloading {
                            Label("You can continue setup while the model finishes downloading.", systemImage: "arrow.down.circle")
                                .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                        }
                    } else if step == 3 {
                        heading("Make the shortcut yours.", detail: "Choose a key and how it behaves. Then try a few words on Home.")
                        ActivationControls(model: model).withinSurface()
                        MicrophoneControls(model: model).withinSurface()
                        if !model.microphoneAllowed {
                            PermissionRow(title: "Microphone access", detail: "Allow access before starting Practice.", allowed: false, action: model.requestMicrophone)
                        } else if !model.modelVerified || model.modelBusy {
                            HStack {
                                Text("Local speech needs to be ready before you practice.").foregroundStyle(Palette.secondary)
                                Spacer()
                                Button("Review model") { step = 2 }
                            }
                        } else {
                            Label("Opening the practice area won’t start recording.", systemImage: "mic.slash")
                                .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                        }
                    } else {
                        heading("Three last choices.", detail: "You can change any of these later in Settings.")
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Paste when Within can’t type directly").font(.system(size: 13, weight: .semibold))
                                    Text("Within types directly into standard Mac apps and Claude. With this on, Chrome, Slack, VS Code, ChatGPT, and other web apps get a brief paste instead, and Within puts back what you had copied (kept off Universal Clipboard; copied passwords or private clipboard items are cleared instead of restored). Turn it off to review words instead.")
                                        .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 12)
                                Toggle("Paste when Within can’t type directly", isOn: $model.compatibilityPaste)
                                    .labelsHidden().toggleStyle(.switch)
                            }
                        }.withinSurface()
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Keep a history of your dictations?").font(.system(size: 13, weight: .semibold))
                            Text("Find and copy past dictations later. History stays on this Mac, is left out of Time Machine backups and is never uploaded.")
                                .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                            HistoryRetentionPicker(selection: Binding(get: { chosenHistory }, set: requestHistoryChoice))
                            if historyUnreadable {
                                Text(AppModel.unreadableHistory).font(.system(size: 12)).foregroundStyle(Palette.warning)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text(chosenHistory.keepsHistory ? (model.historyNeedsReconfirmation ? "Within keeps the words you insert or copy. Practice, canceled and discarded words aren’t kept." : "Within keeps the words you insert or copy, and words waiting for review, with the name of the app they were meant for. Discarded, practice and canceled words aren’t kept.") : "Nothing will be saved.")
                                .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                        }.withinSurface()
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Check for updates?").font(.system(size: 13, weight: .semibold))
                            Text("A weekly check sends one request to GitHub. No dictation, notes or usage data. Updates never install themselves.")
                                .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                ForEach([(false, "Only when I ask"), (true, "Weekly")], id: \.0) { value, label in
                                    let selected = chosenUpdates == value
                                    Button { model.setAutomaticUpdateChecks(value) } label: {
                                        Text(label).font(.system(size: 12, weight: selected ? .semibold : .regular))
                                            .padding(.horizontal, 12).padding(.vertical, 7)
                                            .foregroundStyle(selected ? Palette.onAccent : Palette.text)
                                            .background(selected ? Palette.accent : Palette.tint, in: Capsule())
                                            .contentShape(Capsule())
                                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }.accessibilityElement(children: .contain).accessibilityLabel("Update checks")
                        }.withinSurface()
                    }
                }.font(.system(size: 13)).padding(.horizontal, 28).padding(.top, 10).padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(spacing: 12) {
                if step < lastStep {
                    Button { model.refreshPermissions(); step += 1 } label: {
                        Text(step == 0 ? "Get started" : "Continue").frame(maxWidth: .infinity).padding(.vertical, 5)
                    }.primaryAction().disabled(!canContinue).keyboardShortcut(.defaultAction)
                } else {
                    Button { saveChoices(); model.completeSetup(); done(); model.showPractice?() } label: {
                        Text("Try dictation").frame(maxWidth: .infinity).padding(.vertical, 5)
                    }.primaryAction()
                        .disabled(!model.canStart).keyboardShortcut(.defaultAction)
                }
                HStack {
                    if step > 0 { Button("Back") { step -= 1 }.buttonStyle(.link).foregroundStyle(Palette.accent) }
                    Spacer()
                    if step == lastStep { Button("Finish without practicing") { saveChoices(); model.completeSetup(); done() }.buttonStyle(.link).foregroundStyle(Palette.accent) }
                }.font(.system(size: 12))
            }.padding(.horizontal, 28).padding(.vertical, 20)
        }.frame(minWidth: 540, minHeight: 520).background(Palette.canvas).foregroundStyle(Palette.text).tint(Palette.accent)
            .onAppear { model.refreshPermissions() }
            .confirmationDialog(historyPrompt, isPresented: Binding(get: { pendingHistoryChoice != nil }, set: { if !$0 { pendingHistoryChoice = nil } })) {
                Button(pendingHistoryChoice == .off ? "Delete and turn off" : "Delete older dictations", role: .destructive) {
                    guard let choice = pendingHistoryChoice else { return }
                    pendingHistoryChoice = nil
                    // More dictations crossed the cutoff while deciding: ask again with the new count.
                    let removal = model.historyRemovalCount(for: choice)
                    if removal > pendingHistoryRemoval { DispatchQueue.main.async { requestHistoryChoice(choice) } }
                    else { model.chooseHistoryRetention(choice) }
                }
                Button("Keep them", role: .cancel) { pendingHistoryChoice = nil }
            } message: { Text("Removed dictations cannot be recovered.") }
    }
    /// Reopened setup asks before a shorter period would delete saved dictations, as Settings does.
    private func requestHistoryChoice(_ retention: HistoryRetention) {
        // Re-tapping the value already shown (Off while nothing was chosen) changes nothing.
        guard retention != chosenHistory else { return }
        // A file an earlier install left that can't be read isn't empty: nothing is chosen, so nothing in it is replaced.
        historyUnreadable = !model.prepareFirstHistoryChoice()
        if historyUnreadable { model.announce("Within couldn’t read your earlier history. Nothing changed."); return }
        let removal = model.historyRemovalCount(for: retention)
        if removal > 0 { pendingHistoryRemoval = removal; pendingHistoryChoice = retention } else { model.chooseHistoryRetention(retention) }
    }
    private var historyPrompt: String {
        guard let pendingHistoryChoice else { return "" }
        let removed = pendingHistoryRemoval
        let noun = removed == 1 ? "1 saved dictation" : "\(removed) saved dictations"
        return pendingHistoryChoice == .off ? "Turn off history and delete \(noun)?" : "Keep \(pendingHistoryChoice.title) and delete \(noun)?"
    }
    private func heading(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(Typography.display(30)).accessibilityAddTraits(.isHeader)
            Text(detail).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func welcomeRow(_ icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: icon).font(.system(size: 17)).foregroundStyle(Palette.accent).frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(detail).font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct PracticeView: View {
    @ObservedObject var model: AppModel
    var embedded = false
    var done: () -> Void = {}
    @FocusState private var editorFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !embedded { Text("Try your first words.").font(Typography.display(28)) }
            Text(model.mode == .hold ? "With this practice area open and Within active, hold \(model.shortcutLabel), speak, then release. Or choose Start practice below."
                 : model.mode == .hybrid ? "With this practice area open and Within active, tap \(model.shortcutLabel) to start and stop, or hold while speaking. Or choose Start practice below."
                 : "With this practice area open and Within active, press \(model.shortcutLabel) to start and again to finish. Or choose Start practice below.")
                .font(.system(size: 13)).foregroundStyle(Palette.secondary)
            if !embedded {
                MicrophoneControls(model: model)
                SessionStatusView(model: model)
            }
            ZStack(alignment: .topLeading) {
                if model.practiceText.isEmpty {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Try saying").font(.system(size: 11, weight: .medium))
                        Text("“A little more room to think.”").font(.system(size: 18))
                        Text("Your words will appear here when you finish.").font(.system(size: 12))
                    }.foregroundStyle(Palette.secondary).padding(.horizontal, 18).padding(.vertical, 20)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                TextEditor(text: $model.practiceText).font(.system(size: 16)).scrollContentBackground(.hidden)
                    .padding(12).focused($editorFocused)
                    .accessibilityLabel("Practice text")
                    .accessibilityHint(model.practiceText.isEmpty ? "Try saying: A little more room to think. Your words appear here after you finish. Kept until you clear them or quit." : "Kept until you clear these words or quit.")
            }.frame(minHeight: 140).background(embedded ? Palette.canvas : Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.line))
            if let change = model.practiceChange {
                VStack(alignment: .leading, spacing: 8) {
                    DictionaryPairsText(prefix: "\(AppModel.changeSummary(change.changes)): ", changes: change.changes)
                        .font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                    if change.restorable {
                        Button("Use original transcription") { model.useOriginalPracticeText(); editorFocused = true }.quietAction()
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Original transcription").font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.secondary)
                            Text(change.original).font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }.accessibilityElement(children: .combine)
                    }
                }
            }
            HStack {
                if model.isActive && model.isPracticeSession {
                    Button("Stop and transcribe", action: model.stop).primaryAction()
                    Button("Cancel", action: model.cancel).quietAction()
                } else {
                    Button("Start practice") { model.start(practice: true) }.primaryAction().disabled(!model.canStartDictationHoldingWords)
                }
                Spacer()
                Button("Clear", action: model.clearPractice).quietAction()
                    .disabled((model.practiceText.isEmpty && model.practiceChange == nil) || model.workerBusy)
                if !embedded { Button("Done", action: done).disabled(model.hasActivePracticeSession) }
            }
            Text("Practice stays here until you clear it or quit. It’s never added to history.").font(.system(size: 11)).foregroundStyle(Palette.secondary)
        }.padding(embedded ? 0 : 28).frame(minWidth: embedded ? 0 : 540, minHeight: embedded ? 0 : 460).background(embedded ? Color.clear : Palette.canvas).foregroundStyle(Palette.text).tint(Palette.accent)
    }
}

struct RecoveryView: View {
    @ObservedObject var model: AppModel
    @FocusState private var copyFocused: Bool
    /// The dictation a Discard confirmation was opened for: a newer one reaching review meanwhile is never discarded.
    @State private var discardingSession: UUID?
    @State private var discardingHeld: AppModel.HeldWords.ID?
    var body: some View {
        Group {
            // Without earlier words the page is laid out as it always was; with them it scrolls.
            if model.heldWords.isEmpty {
                content.padding(32).frame(minWidth: 460, minHeight: 420).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView { content.padding(32).frame(maxWidth: .infinity, alignment: .topLeading) }.frame(minWidth: 460, minHeight: 420)
            }
        }
            .foregroundStyle(Palette.text).tint(Palette.accent)
            .onAppear { copyFocused = true }
            .confirmationDialog("Discard these words?", isPresented: Binding(get: { discardingSession != nil }, set: { if !$0 { discardingSession = nil } })) {
                Button("Discard words", role: .destructive) {
                    if let id = discardingSession, model.session.isCurrent(id) { model.discardPendingWords() }
                    discardingSession = nil
                }
                Button("Keep words", role: .cancel) { discardingSession = nil }
            } message: { Text("This removes the pending dictation. It cannot be undone.") }
            .onChange(of: model.session.id) { discardingSession = nil }
            // While a dictation runs, Escape belongs to it; with this question open it must only close the question.
            .onChange(of: discardingHeld) { _, held in if held != nil { model.suspendEscapeShortcut() } else { model.resumeEscapeShortcut() } }
            .onDisappear { if discardingHeld != nil { discardingHeld = nil; model.resumeEscapeShortcut() } }
            .confirmationDialog("Discard these earlier words?", isPresented: Binding(get: { discardingHeld != nil }, set: { if !$0 { discardingHeld = nil } })) {
                Button("Discard words", role: .destructive) { if let id = discardingHeld { model.discardHeld(id) }; discardingHeld = nil }
                Button("Keep words", role: .cancel) { discardingHeld = nil }
            } message: { Text("This removes these words. It cannot be undone.") }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 18) {
            if model.phase == .recovery { pending }
            else {
                Text("Your earlier words are here.").font(Typography.display(30)).accessibilityAddTraits(.isHeader)
                Text("These were waiting for review when you started another dictation. They stay here until you copy or discard them, or quit Within.")
                    .font(.system(size: 13)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !model.heldWords.isEmpty { earlier }
        }
    }

    @ViewBuilder private var pending: some View {
        Text("Your words are here.").font(Typography.display(30)).accessibilityAddTraits(.isHeader)
        Text(model.recoveryDetail).font(.system(size: 13)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
        if model.suggestsPasteFallback {
            HStack(spacing: 8) {
                Text("Within can paste into apps like this instead.").font(.system(size: 12)).foregroundStyle(Palette.secondary)
                Button("Turn on paste…") { model.showPrivacySettings?() }.buttonStyle(.link).font(.system(size: 12))
                    .foregroundStyle(Palette.accent).fixedSize()
                    .accessibilityHint("Opens Settings, Privacy, where you can let Within paste when it can’t type directly.")
            }
        }
        if let app = model.recoveryAppName {
            Text("Meant for \(app)").font(.system(size: 12)).foregroundStyle(Palette.secondary)
        }
        ScrollView {
            Text(model.pendingText).textSelection(.enabled).font(.system(size: 16)).lineSpacing(5)
                .frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }.frame(minHeight: 120, maxHeight: 260).withinWell()
            .accessibilityLabel("Pending dictation")
            .accessibilityValue(model.session.alternateTranscript == nil ? "" : model.session.showingOriginal ? "Original transcription"
                : AppModel.editedName(model.session.dictionaryChanges).prefix(1).uppercased() + AppModel.editedName(model.session.dictionaryChanges).dropFirst())
        if !model.session.dictionaryChanges.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: model.session.dictionaryChanges.allSatisfy(\.isCleanup) ? "eraser" : "character.book.closed")
                    .foregroundStyle(Palette.secondary).accessibilityHidden(true)
                Group {
                    if model.session.showingOriginal { Text("Showing the original transcription.") }
                    else {
                        DictionaryPairsText(prefix: "\(AppModel.changeSummary(model.session.dictionaryChanges)): ",
                            changes: model.session.dictionaryChanges)
                    }
                }.font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(model.session.showingOriginal ? "Use \(AppModel.editedName(model.session.dictionaryChanges))" : "Use original transcription", action: model.switchPendingWords)
                    .quietAction().disabled(model.workerBusy || model.returning || model.insertingLast)
            }
        }
        Text("These words stay here if you leave this page, close Within’s window or start another dictation.")
            .font(.system(size: 12)).foregroundStyle(Palette.secondary)
        HStack {
            Button("Return to \(model.targetName) and Insert", action: model.returnToOriginal).quietAction()
                .disabled(!model.canReturn || model.workerBusy)
            Spacer()
            Button("Copy") { model.copyPending() }.primaryAction().focused($copyFocused)
                .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(model.workerBusy || model.returning || model.insertingLast)
            Button("Discard…", role: .destructive) { discardingSession = model.session.id }.quietAction().disabled(model.workerBusy || model.returning || model.insertingLast)
        }
        Text("Copy uses your clipboard. Other apps, clipboard managers, and Universal Clipboard may read or sync these words.")
            .font(.system(size: 11)).foregroundStyle(Palette.secondary)
    }

    /// Words that were waiting when another dictation started, newest first. Return isn't offered: their field was released.
    private var earlier: some View {
        VStack(alignment: .leading, spacing: 10) {
            // On its own page the title already says it.
            if model.phase == .recovery {
                Text("Earlier words").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader).padding(.top, 8)
            }
            if !model.heldMessage.isEmpty {
                Text(model.heldMessage).font(.system(size: 12)).foregroundStyle(Palette.secondary)
            }
            let newestFirst = Array(model.heldWords.reversed())
            ForEach(Array(newestFirst.enumerated()), id: \.element.id) { position, held in
                let time = held.date.formatted(date: .omitted, time: .shortened)
                // Two items from the same minute still read differently.
                let place = held.appName.map { "Meant for \($0) · \(time)" } ?? time
                let name = "earlier dictation \(position + 1) of \(newestFirst.count), from \(time)" + (held.appName.map { ", meant for \($0)" } ?? "")
                VStack(alignment: .leading, spacing: 10) {
                    Text(held.text).textSelection(.enabled).font(.system(size: 14)).lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let caution = held.caution {
                        Label(caution, systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(Palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Text(place).font(.system(size: 11)).foregroundStyle(Palette.secondary)
                        Spacer()
                        if held.alternate != nil {
                            Button(held.showingOriginal ? "Use \(AppModel.editedName(held.changes))" : "Use original transcription") { model.switchHeldWords(held.id) }
                                .quietAction().accessibilityLabel(held.showingOriginal ? "Use \(AppModel.editedName(held.changes)) in \(name)" : "Use original transcription in \(name)")
                        }
                        // Each item stands alone: a note recording or another dictation doesn't hold these up.
                        Button("Copy") { model.copyHeld(held.id) }.quietAction().accessibilityLabel("Copy \(name)")
                        Button("Discard…", role: .destructive) { discardingHeld = held.id }.quietAction().accessibilityLabel("Discard \(name)")
                    }
                }.padding(16).withinWell(cornerRadius: 12)
                    .accessibilityElement(children: .contain).accessibilityLabel(name.prefix(1).capitalized + name.dropFirst())
            }
            if model.phase != .recovery {
                Text("Copy uses your clipboard. Other apps, clipboard managers, and Universal Clipboard may read or sync these words.")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }
        }
    }
}

struct PillView: View {
    static let width: CGFloat = 340
    static let height: CGFloat = 52
    @ObservedObject var model: AppModel
    @ObservedObject var meter: RecordingMeter
    @State private var levels: [CGFloat] = []
    init(model: AppModel) { self.model = model; self.meter = model.meter }
    private let ink = Palette.pillInk
    private let go = Palette.pillAccent
    private let caution = Palette.pillCaution
    /// While listening, a known reason Within won't type into the app in front replaces "Listening".
    private var status: String {
        if model.phase == .recording {
            if model.audioFlowing {
                return model.typingHint ?? (model.inputVeryQuiet ? "Listening · very quiet" : "Listening")
            }
            return model.activeInputIsBluetooth ? "Starting Bluetooth mic…" : "Starting mic…"
        }
        return model.phase == .preparing ? "Preparing…" : "Finishing…"
    }
    /// After a dictation: the result for a moment, in place of the recording controls.
    private var outcome: AppModel.PillOutcome? { Self.outcome(for: model) }
    /// A new recording always shows its own controls, never the last result.
    static func outcome(for model: AppModel) -> AppModel.PillOutcome? { model.activeCapture == .none ? model.pillOutcome : nil }
    static func outcomeLook(_ outcome: AppModel.PillOutcome) -> (symbol: String, text: String) {
        switch outcome {
        case .inserted: ("checkmark.circle.fill", "Inserted")
        case .pasted: ("doc.on.clipboard.fill", "Pasted")
        case .review: ("tray.full.fill", "Not inserted · click to review")
        case .uncertain: ("questionmark.circle.fill", "Check the field · click to review")
        case .noSpeech: ("mic.slash", "No speech heard")
        case .failed: ("exclamationmark.triangle.fill", "Didn’t finish · open Within")
        case .checkField: ("questionmark.circle.fill", "Check the field")
        case .notInserted: ("xmark.circle.fill", "Nothing was inserted")
        }
    }
    var body: some View {
        if let outcome { outcomeBody(outcome) } else { recordingBody }
    }
    @ViewBuilder private func outcomeBody(_ outcome: AppModel.PillOutcome) -> some View {
        Group {
            if outcome == .review || outcome == .uncertain {
                // The words are waiting and Within's window stays put; clicking the pill opens them and dismisses the pill.
                Button { model.clearPillOutcome(); model.showRecovery?() } label: { outcomeLabel(outcome) }.buttonStyle(.plain)
                    .help("Open your words in Within")
                    .accessibilityLabel(outcome == .review ? "Not inserted. Review your words" : "Check the field. Review your words")
            } else if outcome == .failed {
                Button { model.clearPillOutcome(); model.showMain?() } label: { outcomeLabel(outcome) }.buttonStyle(.plain)
                    .help("Open Within to see what happened")
                    .accessibilityLabel("Didn’t finish. Open Within")
            } else { outcomeLabel(outcome) }
        }.onHover { model.setPillHovered($0) }
    }
    private func outcomeLabel(_ outcome: AppModel.PillOutcome) -> some View {
        let look = Self.outcomeLook(outcome)
        return HStack(spacing: 10) {
            Image(systemName: look.symbol).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(outcome == .inserted || outcome == .pasted ? go : outcome == .noSpeech ? .white.opacity(0.7) : caution)
                .accessibilityHidden(true)
            Text(look.text).font(.system(size: 13, weight: .medium)).lineLimit(1)
        }.frame(width: Self.width, height: Self.height)
            .foregroundStyle(.white)
            .background(ink, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.1)))
            .environment(\.colorScheme, .dark)
            .contentShape(Capsule())
            // VoiceOver already heard the result as an announcement.
            .accessibilityElement(children: .combine)
    }
    private var recordingBody: some View {
        HStack(spacing: 12) {
            if model.phase == .recording && model.audioFlowing {
                LevelBars(levels: levels.isEmpty ? LevelBars.seed(Double(meter.level)) : levels, color: model.typingHint == nil ? go : caution)
                    .accessibilityElement().accessibilityLabel("Microphone level")
                    .accessibilityValue("\(Int(meter.level * 100)) percent")
            } else {
                ProgressView().controlSize(.small).tint(.white).frame(width: 60)
            }
            Text(status).font(.system(size: 13, weight: .medium)).lineLimit(1).layoutPriority(1)
                .help(model.phase == .recording && model.typingHint != nil ? AppModel.typingHintSpoken : "")
            Spacer(minLength: 4)
            if model.phase == .recording && model.audioFlowing {
                Text(String(format: "%d:%02d", Int(meter.elapsed) / 60, Int(meter.elapsed) % 60))
                    .font(.system(size: 13, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1).fixedSize()
            }
            if model.phase == .recording {
                Button(action: model.stop) {
                    RoundedRectangle(cornerRadius: 2.5).fill(ink).frame(width: 10, height: 10)
                        .frame(width: 30, height: 30).background(go, in: Circle())
                }.buttonStyle(.plain).help("Stop and transcribe").accessibilityLabel("Stop and transcribe")
            }
            Button(action: model.cancel) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                    .frame(width: 30, height: 30).background(.white.opacity(0.12), in: Circle())
            }.buttonStyle(.plain).help("Cancel dictation").accessibilityLabel("Cancel dictation")
                // Once a paste has gone it can't be taken back.
                .disabled(model.deliveryIrreversible).opacity(model.deliveryIrreversible ? 0.4 : 1)
        }.padding(.leading, 18).padding(.trailing, 11).frame(width: Self.width, height: Self.height)
            .foregroundStyle(.white)
            .background(ink, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.1)))
            .environment(\.colorScheme, .dark)
            .onChange(of: model.audioFlowing) { _, flowing in
                if !flowing { levels = [] }
            }
            .onChange(of: meter.elapsed) { _, _ in
                guard model.phase == .recording && model.audioFlowing else { return }
                levels = Array((levels.isEmpty ? LevelBars.seed(0) : levels).dropFirst()) + [CGFloat(meter.level)]
            }
    }
}

/// A short rolling history of the in-memory input level; nothing is stored.
struct LevelBars: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static let count = 14
    let levels: [CGFloat]
    let color: Color
    static func seed(_ level: Double) -> [CGFloat] {
        (0..<count).map { CGFloat(level * (0.45 + 0.55 * abs(sin(Double($0) * 1.7)))) }
    }
    var body: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(Array(levels.suffix(Self.count).enumerated()), id: \.offset) { _, level in
                Capsule().fill(color).frame(width: 2.5, height: max(3, min(22, 3 + level * 26)))
            }
        }.frame(width: 60, height: 24).animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: levels)
    }
}

struct DiagnosticsView: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    @State private var saveMessage = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Review diagnostics").font(.system(size: 24, weight: .semibold))
            Text("Nothing is sent automatically. This is the complete report that will be saved, including content-free timings for up to the last 30 dictations since Within opened.").font(.system(size: 12)).foregroundStyle(Palette.secondary)
            ScrollView { Text(text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12) }
                .frame(height: 330).withinWell(cornerRadius: 8)
            if !saveMessage.isEmpty { Text(saveMessage).font(.system(size: 12)) }
            HStack {
                Button("Save report…") {
                    let panel = NSSavePanel(); panel.nameFieldStringValue = "Within-diagnostics.json"
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    do { try text.write(to: url, atomically: true, encoding: .utf8); saveMessage = "Saved to the location you chose." }
                    catch { saveMessage = "The report couldn’t be saved. Choose another location and try again." }
                }.primaryAction()
                Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(26).frame(width: 530).background(Palette.canvas).foregroundStyle(Palette.text)
    }
}
