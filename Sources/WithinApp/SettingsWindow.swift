import AppKit
import Combine
import SwiftUI

/// Settings in their own window, as in most Mac apps. A toolbar of panes stays fixed, the last pane is
/// remembered, and the main window keeps whatever note, meeting or practice it was showing.
@MainActor
final class SettingsWindowController: NSObject, NSToolbarDelegate {
    let window: NSWindow
    private let model: AppModel
    private var sections: [(String, String)] = []
    private var modelChanges: AnyCancellable?

    init(model: AppModel, delegate: NSWindowDelegate) {
        self.model = model
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 600, height: 480)
        window.toolbarStyle = .preference
        window.contentView = NSHostingView(rootView: SettingsWindowView(model: model))
        window.delegate = delegate
        // The toolbar and title come first, so a restored frame already includes the toolbar and doesn't grow.
        refreshToolbar()
        window.title = model.settingsSection
        window.center()
        // Synthetic previews and native checks never write the real window frame.
        if !model.isPreview { window.setFrameAutosaveName("Within.Settings.v1") }
        // Keeps the Dictionary notice current while the window stays open (read after each change lands).
        modelChanges = model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshBadges() }
    }

    /// Selects `section` when it is shown, otherwise keeps the last pane (or General).
    func select(_ section: String?) {
        refreshToolbar()
        if let section, !model.editingShortcut, sections.contains(where: { $0.0 == section }) { model.settingsSection = section }
        if !sections.contains(where: { $0.0 == model.settingsSection }) { model.settingsSection = sections.first?.0 ?? "General" }
        window.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(model.settingsSection)
        window.title = model.settingsSection
        // The window stays loaded between openings, so Privacy recounts saved meetings each time it is shown.
        if model.settingsSection == "Privacy" { model.refreshSavedMeetings() }
    }

    /// The panes follow the hidden developer defaults, so the toolbar is rebuilt only when they change.
    func refreshToolbar() {
        let current = SettingsView.sections(for: model)
        if current.map(\.0) != sections.map(\.0) || window.toolbar == nil {
            sections = current
            let toolbar = NSToolbar(identifier: "Within.Settings.\(current.map(\.0).joined(separator: "."))")
            toolbar.delegate = self
            toolbar.allowsUserCustomization = false
            toolbar.displayMode = .iconAndLabel
            window.toolbar = toolbar
        }
        refreshBadges()
        window.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(model.settingsSection)
    }
    /// The sidebar's Settings row carries the same notice on every macOS version; the toolbar adds it on macOS 26.
    private func refreshBadges() {
        for item in window.toolbar?.items ?? [] where item.itemIdentifier.rawValue == "Dictionary" {
            let attention = model.dictionaryAttentionLine != nil
            item.toolTip = attention ? "Dictionary needs attention" : nil
            if #available(macOS 26, *) {
                item.badge = attention ? .indicator : nil
            } else {
                // Before macOS 26 toolbar items have no badge, so the symbol itself carries the notice.
                let symbol = attention ? "exclamationmark.triangle" : sections.first(where: { $0.0 == "Dictionary" })?.1 ?? "character.book.closed"
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: attention ? "Dictionary, needs attention" : nil)
            }
        }
    }

    @objc private func choose(_ sender: NSToolbarItem) {
        // Editing a shortcut pauses every dictation path; finish or cancel it before changing pane.
        guard !model.editingShortcut else { window.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(model.settingsSection); NSSound.beep(); return }
        model.settingsSection = sender.itemIdentifier.rawValue
        window.title = model.settingsSection
        if model.settingsSection == "Privacy" { model.refreshSavedMeetings() }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { sections.map { NSToolbarItem.Identifier($0.0) } }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { sections.map { NSToolbarItem.Identifier($0.0) } }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { sections.map { NSToolbarItem.Identifier($0.0) } }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let section = sections.first(where: { $0.0 == identifier.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = section.0
        item.image = NSImage(systemSymbolName: section.1, accessibilityDescription: nil)
        item.target = self
        item.action = #selector(choose(_:))
        return item
    }
}

/// The pane content of the Settings window, on the same warm surface as the main window's panel.
struct SettingsWindowView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let waiting = model.editingShortcut && !model.shortcutEditInSettingsWindow
        SettingsView(model: model)
            // Cards keep the tinted look they had inside the main window's panel.
            .environment(\.insetPanel, true)
            .environment(\.inSettingsWindow, true)
            // A shortcut edit in the main window pauses dictation; Settings waits rather than opening a second sheet.
            .disabled(waiting)
            .overlay(alignment: .bottom) {
                if waiting {
                    Text("Finish changing your shortcut in the Within window first.")
                        .font(.system(size: 12, weight: .medium)).padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Palette.tint, in: Capsule()).padding(.bottom, 16)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.surface)
            .foregroundStyle(Palette.text)
            .tint(Palette.accent)
    }
}

private struct InSettingsWindowKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// True inside the Settings window, so a shortcut edit started there is told apart from one in the main window.
    var inSettingsWindow: Bool {
        get { self[InSettingsWindowKey.self] }
        set { self[InSettingsWindowKey.self] = newValue }
    }
}
