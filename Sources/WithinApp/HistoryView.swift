import SwiftUI
import WithinCore

/// Retention choices as selectable capsules. Setup and Settings include Off; the opt-in card does not.
struct HistoryRetentionPicker: View {
    @Binding var selection: HistoryRetention
    var includeOff = true
    var body: some View {
        HStack(spacing: 8) {
            ForEach(HistoryRetention.allCases.filter { includeOff || $0 != .off }, id: \.self) { option in
                let selected = option == selection
                Button { selection = option } label: {
                    Text(option.title).font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .foregroundStyle(selected ? Palette.onAccent : Palette.text)
                        .background(selected ? Palette.accent : Palette.tint, in: Capsule())
                        .contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.accessibilityElement(children: .contain).accessibilityLabel("Keep dictation history")
    }
}

/// Existing installs get the same explicit choice as setup; nothing is saved until it is made.
struct HistoryOptInCard: View {
    @ObservedObject var model: AppModel
    @State private var choice: HistoryRetention = .week
    /// A choice that would delete dictations an earlier install saved waits for confirmation, as in Settings.
    @State private var confirming: HistoryRetention?
    @State private var shownRemoval = 0
    @State private var unreadable = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Keep a history of your dictations?", systemImage: "clock.arrow.circlepath")
                .font(.system(size: 14, weight: .semibold))
            Text("Find and copy what you said later, even words still waiting for review, and which app they were for. History stays on this Mac, is left out of Time Machine backups and is never uploaded. You choose how long.")
                .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            HistoryRetentionPicker(selection: $choice, includeOff: false)
            HStack(spacing: 10) {
                Button("Keep history") { request(choice) }.primaryAction()
                Button("Not now") { request(.off) }.quietAction()
            }
            if unreadable {
                Text("Within couldn’t read the history an earlier version saved on this Mac, so nothing changed. Try again in a moment.")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.withinSurface(padding: 18)
            .confirmationDialog(confirmationTitle, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })) {
                Button(confirming == .off ? "Delete and turn off" : "Delete older dictations", role: .destructive) {
                    guard let retention = confirming else { return }
                    confirming = nil
                    // A dictation saved while deciding: ask again with the new count.
                    if model.historyRemovalCount(for: retention) > shownRemoval { DispatchQueue.main.async { request(retention) } }
                    else { model.chooseHistoryRetention(retention) }
                }
                Button("Keep them", role: .cancel) { confirming = nil }
            } message: { Text("Removed dictations cannot be recovered.") }
    }
    private var confirmationTitle: String {
        let count = shownRemoval == 1 ? "1 saved dictation" : "\(shownRemoval) saved dictations"
        return confirming == .off ? "Turn off history and delete \(count)?" : "Keep history and delete \(count) older than that?"
    }
    private func request(_ retention: HistoryRetention) {
        // A file that can't be read isn't empty: nothing is chosen, so nothing in it can be deleted later.
        unreadable = !model.prepareFirstHistoryChoice()
        if unreadable { model.announce("Within couldn’t read your earlier history. Nothing changed."); return }
        let removal = model.historyRemovalCount(for: retention)
        if removal > 0 { shownRemoval = removal; confirming = retention } else { model.chooseHistoryRetention(retention) }
    }
}

/// Asked once of installs whose 7-day history may come from an untouched earlier setup. Keeping and turning off
/// get equal weight; turning off asks before deleting saved dictations, as Settings does.
struct HistoryReconfirmCard: View {
    @ObservedObject var model: AppModel
    var openSettings: () -> Void = {}
    @State private var confirmingOff = false
    @State private var shownRemoval = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Keep your dictation history?", systemImage: "clock.arrow.circlepath")
                .font(.system(size: 14, weight: .semibold))
            Text("Within keeps the dictations you insert or copy for 7 days, only on this Mac. Earlier versions turned this on during setup unless you changed it, so Within is asking once. Once you keep it, History also notes each dictation’s app and keeps words waiting for review.")
                .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Keep 7 days") { model.confirmHistoryChoice(); model.announce("History kept for 7 days") }.quietAction()
                Button("Turn off…") { requestOff() }.quietAction()
                Spacer(minLength: 8)
                Button("Other periods…", action: openSettings).buttonStyle(.link).foregroundStyle(Palette.accent)
            }
        }.withinSurface(padding: 18)
            .confirmationDialog(shownRemoval == 1 ? "Turn off history and delete 1 saved dictation?" : "Turn off history and delete \(shownRemoval) saved dictations?",
                                isPresented: $confirmingOff) {
                Button("Delete and turn off", role: .destructive) {
                    // A dictation saved while deciding: ask again with the new count.
                    if model.historyRemovalCount(for: .off) > shownRemoval { DispatchQueue.main.async { requestOff() } }
                    else { model.chooseHistoryRetention(.off); model.announce("History turned off") }
                }
                Button("Keep them", role: .cancel) {}
            } message: { Text("Removed dictations cannot be recovered.") }
    }
    private func requestOff() {
        let removal = model.historyRemovalCount(for: .off)
        if removal > 0 { shownRemoval = removal; confirmingOff = true } else { model.chooseHistoryRetention(.off); model.announce("History turned off") }
    }
}

/// History's own page: search, filters by what happened and by app, and the choice while it's undecided.
struct HistoryPage: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                HistorySection(model: model, openSettings: { model.showHistorySettings?() })
                    .padding(.horizontal, 32).padding(.top, 30).padding(.bottom, 16)
            }
            PrivacyFooter(text: model.privacySummary)
        }.frame(minWidth: 460, minHeight: 420).foregroundStyle(Palette.text).tint(Palette.accent)
            .onAppear { model.pruneHistory() }
    }
}

struct HistorySection: View {
    @ObservedObject var model: AppModel
    var openSettings: () -> Void = {}
    @State private var query = ""
    @State private var outcome: HistoryOutcome?
    @State private var app: String?
    private var keeping: Bool { model.historyRetention?.keepsHistory == true }
    private static let outcomes: [(HistoryOutcome?, String)] = [(nil, "All"), (.inserted, "Inserted"), (.pasted, "Pasted"), (.copied, "Copied"), (.review, "Kept for review")]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("History").font(Typography.display(30)).accessibilityAddTraits(.isHeader)
                Text(keeping ? (model.effectiveRetention == .forever ? "Kept until you delete it · on this Mac" : "Kept \(model.effectiveRetention.title) · on this Mac")
                     : "Dictations you insert, copy or leave for review, only if you choose to keep them.")
                    .font(.system(size: 13)).foregroundStyle(Palette.secondary)
            }
            if keeping && !model.history.isEmpty { filters }
            if !model.historyMessage.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.historyMessage).font(.system(size: 12))
                        .foregroundStyle(model.historyUnreadable || model.historyDeletionPending ? Palette.warning : Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.historyUnreadable {
                        HStack(spacing: 8) {
                            Button("Try again") { model.retryLoadingHistory() }.quietAction()
                            Button("Show in Finder") { model.showHistoryInFinder() }.quietAction()
                            Button("Start fresh") { model.startFreshHistory() }.quietAction()
                        }
                        Text("Start fresh moves the unreadable file aside in your History folder so you can inspect or delete it later.")
                            .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if model.historyDeletionPending {
                        Button("Try removing again") { model.retryDeletingHistory() }.quietAction()
                    }
                }
            }
            if model.historySetAsideCount > 0 {
                HStack(alignment: .center, spacing: 10) {
                    Text(model.historySetAsideCount == 1
                         ? "1 unreadable history copy is kept in your History folder."
                         : "\(model.historySetAsideCount) unreadable history copies are kept in your History folder.")
                        .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Show in Finder") { model.showHistoryInFinder(setAside: true) }.quietAction()
                    Button("Delete copies", role: .destructive) { model.removeUnreadableHistoryCopies() }.quietAction()
                }.withinSurface(padding: 12)
            }
            if model.historyNeedsReconfirmation && keeping {
                HistoryReconfirmCard(model: model, openSettings: openSettings)
            }
            if model.historyRetention == nil {
                HistoryOptInCard(model: model)
            } else if !keeping {
                VStack(alignment: .leading, spacing: 10) {
                    Text("History is off. Dictations aren’t saved.").font(.system(size: 13, weight: .semibold))
                    Text("Turn it on to find and copy earlier dictations here, and see which app each was for. It stays on this Mac, is left out of Time Machine backups and is never uploaded. Home still shows words waiting for review and your latest dictation, from memory.")
                        .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Turn on…", action: openSettings).quietAction()
                }.withinSurface(padding: 16)
            } else if model.history.isEmpty {
                Text(model.historyNeedsReconfirmation ? "Nothing here yet. Words you insert or copy will appear here." : "Nothing here yet. Words you insert, copy or leave for review will appear here.")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary).padding(.vertical, 6)
            } else {
                entries
            }
        }
        // A filtered app whose dictations were all deleted or pruned goes back to every app.
        .onChange(of: model.history) { _, history in
            if let app, !HistoryPolicy.apps(in: history).contains(app) { self.app = nil }
        }
    }

    private var filters: some View {
        let apps = HistoryPolicy.apps(in: model.history)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Palette.secondary).accessibilityHidden(true)
                TextField("Search words and apps", text: $query).textFieldStyle(.plain).accessibilityLabel("Search history")
            }.font(.system(size: 12)).padding(.horizontal, 12).padding(.vertical, 7).frame(maxWidth: 360)
                .withinCapsuleWell()
            // Chips first; at the narrowest window the app menu moves to its own line.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { chips; appMenu(apps) }
                VStack(alignment: .leading, spacing: 8) { HStack(spacing: 8) { chips }; appMenu(apps) }
            }.accessibilityElement(children: .contain).accessibilityLabel("Show")
        }
    }
    @ViewBuilder private var chips: some View {
        ForEach(Self.outcomes, id: \.1) { option, label in
            let selected = option == outcome
            Button { outcome = option } label: {
                Text(label).font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .foregroundStyle(selected ? Palette.onAccent : Palette.text)
                    .background(selected ? Palette.accent : Palette.tint, in: Capsule())
                    .contentShape(Capsule())
            }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).fixedSize()
        }
    }
    @ViewBuilder private func appMenu(_ apps: [String]) -> some View {
        if !apps.isEmpty {
            Picker("App", selection: Binding(get: { activeApp }, set: { app = $0 })) {
                Text("All apps").tag(String?.none)
                ForEach(apps, id: \.self) { Text($0).tag(String?.some($0)) }
            }.pickerStyle(.menu).labelsHidden().fixedSize().accessibilityLabel("Show dictations for")
        }
    }

    /// The chosen app while it still has dictations; a deleted app's filter never hides everything for a frame.
    private var activeApp: String? { app.flatMap { HistoryPolicy.apps(in: model.history).contains($0) ? $0 : nil } }
    @ViewBuilder private var entries: some View {
        let matches = HistoryPolicy.matching(model.history, query: query, outcome: outcome, app: activeApp)
        let filtered = outcome != nil || activeApp != nil
        let days = Dictionary(grouping: matches) { Calendar.current.startOfDay(for: $0.date) }.sorted { $0.key > $1.key }
        if matches.isEmpty {
            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "No dictations match these filters."
                 : filtered ? "No dictations match “\(query)” with these filters." : "No dictations match “\(query)”.")
                .font(.system(size: 12)).foregroundStyle(Palette.secondary)
        }
        LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(days, id: \.key) { day, items in
                VStack(alignment: .leading, spacing: 6) {
                    Text(Self.title(for: day).uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6)
                        .foregroundStyle(Palette.secondary).accessibilityAddTraits(.isHeader)
                    LazyVStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 { Divider().padding(.leading, 84) }
                            HistoryRow(entry: entry, copy: { model.copyHistoryEntry(entry) }, delete: { model.deleteHistoryEntry(entry.id) })
                        }
                    }.withinSurface(padding: 2)
                }
            }
        }
    }

    static func title(for day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }
}

/// Copy and Delete stay visible (dimmed until hover) so keyboard and VoiceOver users can reach them.
struct HistoryRow: View {
    let entry: HistoryEntry
    let copy: () -> Void
    let delete: () -> Void
    @State private var hovering = false
    @State private var expanded = false
    @State private var confirmingDelete = false
    private var canExpand: Bool { entry.text.count > 80 || entry.text.contains("\n") }
    var body: some View {
        let time = entry.date.formatted(date: .omitted, time: .shortened)
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(time).font(.system(size: 11).monospacedDigit()).foregroundStyle(Palette.secondary)
                .frame(width: 58, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.text).font(.system(size: 13)).lineLimit(expanded ? nil : 3).textSelection(.enabled)
                HStack(spacing: 10) {
                    // Where the words went: the app's name and what happened, never anything from the field.
                    if let place = entry.placeLabel {
                        Text(place).font(.system(size: 11)).foregroundStyle(Palette.secondary)
                    }
                    if canExpand {
                        Button(expanded ? "Show less" : "Show more") { expanded.toggle() }
                            .buttonStyle(.link).font(.system(size: 11))
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Button(action: copy) { Image(systemName: "doc.on.doc").frame(width: 24, height: 22) }
                    .help("Copy").accessibilityLabel("Copy dictation from \(time)" + (entry.placeLabel.map { ", \($0)" } ?? ""))
                Button { confirmingDelete = true } label: { Image(systemName: "trash").frame(width: 24, height: 22) }
                    .help("Delete…").accessibilityLabel("Delete dictation from \(time)" + (entry.placeLabel.map { ", \($0)" } ?? ""))
            }.buttonStyle(.borderless).foregroundStyle(hovering ? Palette.text : Palette.secondary)
        }.padding(.horizontal, 14).padding(.vertical, 11).contentShape(Rectangle())
            .onHover { hovering = $0 }
            .accessibilityElement(children: .contain)
            .confirmationDialog("Delete this dictation from history?", isPresented: $confirmingDelete) {
                Button("Delete", role: .destructive, action: delete)
                Button("Keep", role: .cancel) {}
            } message: { Text("Removed dictations cannot be recovered.") }
    }
}
