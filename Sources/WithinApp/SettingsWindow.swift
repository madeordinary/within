import SwiftUI

/// Settings as a page of the main window, chosen in the sidebar, the Within menu or with Command-comma. A row of
/// section tabs sits at the top of the page, so choosing a section never moves anything in the sidebar.
struct SettingsPage: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            SettingsTabs(model: model).padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 10)
            Divider()
            SettingsView(model: model)
        }
        .foregroundStyle(Palette.text).tint(Palette.accent)
        // A hidden developer section never stays chosen; Privacy recounts saved meetings each time it's shown.
        .onAppear { model.selectSettingsSection(nil) }
    }
}

/// One tab per section. While a shortcut is being changed, the section stays put.
struct SettingsTabs: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let sections = SettingsView.sections(for: model)
        // Roomy when it fits, tighter when it doesn't, and scrolling sideways at the narrowest window with every
        // developer section on. Icons, and the Dictionary's warning, stay in every layout.
        ViewThatFits(in: .horizontal) {
            row(sections, padding: 10)
            row(sections, padding: 5)
            ScrollView(.horizontal, showsIndicators: false) { row(sections, padding: 5) }
        }.accessibilityElement(children: .contain).accessibilityLabel("Settings sections")
    }
    private func row(_ sections: [(String, String)], padding: CGFloat) -> some View {
        HStack(spacing: padding == 10 ? 2 : 0) {
            ForEach(sections, id: \.0) { name, icon in
                let selected = model.settingsSection == name
                let attention = name == "Dictionary" && model.dictionaryAttentionLine != nil
                Button { model.selectSettingsSection(name) } label: {
                    VStack(spacing: 3) {
                        Image(systemName: attention ? "exclamationmark.triangle" : icon).font(.system(size: 15))
                            .foregroundStyle(attention ? Palette.warning : selected ? Palette.accent : Palette.secondary)
                            .frame(height: 18).accessibilityHidden(true)
                        // Sized for the bold name, so choosing a tab never changes the row's width.
                        Text(name).font(.system(size: 11, weight: .semibold)).lineLimit(1).fixedSize().hidden()
                            .overlay(Text(name).font(.system(size: 11, weight: selected ? .semibold : .regular)).lineLimit(1).fixedSize())
                    }.padding(.horizontal, padding).padding(.vertical, 6)
                        .foregroundStyle(selected ? Palette.accent : Palette.text)
                        .background(selected ? Palette.tint : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(model.editingShortcut)
                    .accessibilityLabel(attention ? "\(name), needs attention" : name)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(attention ? "Dictionary needs attention" : name)
            }
        }
    }
}

extension AppModel {
    /// Chooses a Settings section when it's shown, otherwise keeps the last one (or General). Not while a shortcut
    /// is being changed: that edit finishes or is canceled first.
    func selectSettingsSection(_ section: String?) {
        let shown = SettingsView.sections(for: self).map(\.0)
        if let section, !editingShortcut, shown.contains(section) { settingsSection = section }
        if !shown.contains(settingsSection) { settingsSection = shown.first ?? "General" }
        if settingsSection == "Privacy" { refreshSavedMeetings() }
    }
}
