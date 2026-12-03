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
                        .foregroundStyle(selected ? Palette.canvas : Palette.text)
                        .background(selected ? AnyShapeStyle(Palette.text) : AnyShapeStyle(Palette.tint.opacity(0.7)), in: Capsule())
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

struct HistorySection: View {
    @ObservedObject var model: AppModel
    var openSettings: () -> Void = {}
    @State private var query = ""
    private var keeping: Bool { model.historyRetention?.keepsHistory == true }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("History").font(Typography.display(22)).accessibilityAddTraits(.isHeader)
                if keeping {
                    Text(model.effectiveRetention == .forever ? "Kept until you delete it · on this Mac" : "Kept \(model.effectiveRetention.title) · on this Mac")
                        .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                }
                Spacer(minLength: 8)
                if keeping && !model.history.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(Palette.secondary).accessibilityHidden(true)
                        TextField("Search", text: $query).textFieldStyle(.plain).accessibilityLabel("Search history")
                    }.font(.system(size: 12)).padding(.horizontal, 10).padding(.vertical, 6).frame(width: 180)
                        .background(Palette.canvas.opacity(0.75), in: Capsule())
                }
            }
            if !model.historyMessage.isEmpty {
                Text(model.historyMessage).font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }
            if model.historyNeedsReconfirmation && keeping {
                HistoryReconfirmCard(model: model, openSettings: openSettings)
            }
            if model.historyRetention == nil {
                HistoryOptInCard(model: model)
            } else if !keeping {
                HStack {
                    Text("History is off. Dictations aren’t saved.").font(.system(size: 12)).foregroundStyle(Palette.secondary)
                    Spacer()
                    Button("Turn on…", action: openSettings).quietAction()
                }
            } else if model.history.isEmpty {
                Text(model.historyNeedsReconfirmation ? "Nothing here yet. Words you insert or copy will appear here." : "Nothing here yet. Words you insert, copy or leave for review will appear here.")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary).padding(.vertical, 6)
            } else {
                entries
            }
        }
    }

    @ViewBuilder private var entries: some View {
        let matches = HistoryPolicy.matching(model.history, query: query)
        let days = Dictionary(grouping: matches) { Calendar.current.startOfDay(for: $0.date) }.sorted { $0.key > $1.key }
        if matches.isEmpty {
            Text("No dictations match “\(query)”.").font(.system(size: 12)).foregroundStyle(Palette.secondary)
        }
        ForEach(days, id: \.key) { day, items in
            VStack(alignment: .leading, spacing: 6) {
                Text(Self.title(for: day).uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6)
                    .foregroundStyle(Palette.secondary).accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { Divider().padding(.leading, 84) }
                        HistoryRow(entry: entry, copy: { model.copyHistoryEntry(entry) }, delete: { model.deleteHistoryEntry(entry.id) })
                    }
                }.withinSurface(padding: 2)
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
    var body: some View {
        let time = entry.date.formatted(date: .omitted, time: .shortened)
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(time).font(.system(size: 11).monospacedDigit()).foregroundStyle(Palette.secondary)
                .frame(width: 58, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.text).font(.system(size: 13)).lineLimit(3).textSelection(.enabled)
                // Where the words went: the app's name and what happened, never anything from the field.
                if let place = entry.placeLabel {
                    Text(place).font(.system(size: 11)).foregroundStyle(Palette.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 2) {
                Button(action: copy) { Image(systemName: "doc.on.doc").frame(width: 24, height: 22) }
                    .help("Copy").accessibilityLabel("Copy dictation from \(time)" + (entry.placeLabel.map { ", \($0)" } ?? ""))
                Button(action: delete) { Image(systemName: "trash").frame(width: 24, height: 22) }
                    .help("Delete").accessibilityLabel("Delete dictation from \(time)" + (entry.placeLabel.map { ", \($0)" } ?? ""))
            }.buttonStyle(.borderless).foregroundStyle(hovering ? Palette.text : Palette.secondary)
        }.padding(.horizontal, 14).padding(.vertical, 11).contentShape(Rectangle())
            .onHover { hovering = $0 }
            .accessibilityElement(children: .contain)
    }
}
