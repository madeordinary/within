import AppKit
import SwiftUI
import WithinCore

/// Application content colors: Paper & cobalt. Window chrome, focus and control behavior stay native.
/// Paper surfaces and near-black ink are neutral; cobalt is the one signature color, kept for the brand mark, selection
/// and the primary action. Every text pair here passes 4.5:1 in light and dark (checked by the native checks).
enum Palette {
    static func rgb(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255,
                blue: Double(value & 255) / 255, alpha: 1)
    }
    static func adaptive(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        }
    }
    /// The page under the content: the main window's panel.
    static let canvasColor = adaptive(0xFAF8F3, 0x15161A)
    /// Cards and wells on the canvas, always with a `line` border.
    static let surfaceColor = adaptive(0xFFFFFF, 0x1F2026)
    static let accentColor = adaptive(0x2346D8, 0x8FA6FF)
    static let onAccentColor = adaptive(0xFFFFFF, 0x0D1330)
    static let textColor = adaptive(0x1A1A1A, 0xF3F1EC)
    static let secondaryColor = adaptive(0x5C5A55, 0xA7A6A1)
    static let tintColor = adaptive(0xE6EBFC, 0x232842)
    static let lineColor = adaptive(0xE3DFD6, 0x34353D)
    static let warningColor = adaptive(0x8A4B00, 0xF0C064)
    static let dangerColor = adaptive(0xA3322B, 0xF2A69E)
    /// The window behind the sidebar, a step away from the canvas.
    static let sidebarColor = adaptive(0xF2EEE5, 0x0F1013)

    static let canvas = Color(nsColor: canvasColor)
    static let surface = Color(nsColor: surfaceColor)
    static let accent = Color(nsColor: accentColor)
    static let onAccent = Color(nsColor: onAccentColor)
    static let text = Color(nsColor: textColor)
    static let secondary = Color(nsColor: secondaryColor)
    static let tint = Color(nsColor: tintColor)
    static let line = Color(nsColor: lineColor)
    static let warning = Color(nsColor: warningColor)
    static let keyColor = adaptive(0xFFFFFF, 0x2A2B31)
    static let key = Color(nsColor: keyColor)
    static let danger = Color(nsColor: dangerColor)
    static let sidebar = Color(nsColor: sidebarColor)

    /// The recording pill is always dark, over any app, so its colors are fixed: the palette's dark-mode cobalt for
    /// listening and a result that worked, its dark-mode amber for a caution.
    static let pillInkColor = rgb(0x131314)
    static let pillAccentColor = rgb(0x8FA6FF)
    static let pillCautionColor = rgb(0xF0C064)
    static let pillInk = Color(nsColor: pillInkColor)
    static let pillAccent = Color(nsColor: pillAccentColor)
    static let pillCaution = Color(nsColor: pillCautionColor)

    /// WCAG contrast between two colors as they resolve in one appearance.
    static func contrast(_ first: NSColor, _ second: NSColor, dark: Bool) -> Double {
        var result = 1.0
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            func luminance(_ color: NSColor) -> Double {
                guard let c = color.usingColorSpace(.sRGB) else { return 0 }
                func channel(_ v: CGFloat) -> Double { let v = Double(v); return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
                return 0.2126 * channel(c.redComponent) + 0.7152 * channel(c.greenComponent) + 0.0722 * channel(c.blueComponent)
            }
            let a = luminance(first), b = luminance(second)
            result = (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }
        return result
    }
}

enum Typography {
    /// New York, Apple's system serif, for page headlines only. Body text stays SF.
    static func display(_ size: CGFloat = 30) -> Font { .system(size: size, weight: .regular, design: .serif) }
}

/// Capsule buttons: accent-filled for the one primary action, quiet tint for the rest.
struct CapsuleButtonStyle: ButtonStyle {
    var prominent = true
    func makeBody(configuration: Configuration) -> some View { CapsuleLabel(configuration: configuration, prominent: prominent) }
    private struct CapsuleLabel: View {
        let configuration: Configuration
        let prominent: Bool
        private var destructive: Bool { configuration.role == .destructive }
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label.font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 16).padding(.vertical, 8)
                .foregroundStyle(prominent ? Palette.onAccent : destructive ? Palette.danger : Palette.text)
                .background(prominent ? Palette.accent : Palette.tint, in: Capsule())
                .opacity(enabled ? (configuration.isPressed ? 0.78 : 1) : 0.38)
                .contentShape(Capsule())
        }
    }
}

extension View {
    func primaryAction() -> some View { buttonStyle(CapsuleButtonStyle(prominent: true)) }
    func quietAction() -> some View { buttonStyle(CapsuleButtonStyle(prominent: false)) }
    func withinSurface(padding: CGFloat = 20) -> some View { modifier(SurfaceStyle(padding: padding)) }
    /// A white well with a hairline border, for text and search fields that sit straight on the canvas.
    func withinWell(cornerRadius: CGFloat = 14) -> some View {
        background(Palette.surface, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(Palette.line))
    }
    func withinCapsuleWell() -> some View {
        background(Palette.surface, in: Capsule()).overlay(Capsule().strokeBorder(Palette.line))
    }
}

private struct InsetPanelKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// True inside the main window's content panel, where groups sit on the lighter panel.
    var insetPanel: Bool {
        get { self[InsetPanelKey.self] }
        set { self[InsetPanelKey.self] = newValue }
    }
}

/// White cards with a hairline border on the paper canvas, so a card reads as a card without relying on shade alone.
/// Outside the content panel (sheets and setup) they also lift slightly.
private struct SurfaceStyle: ViewModifier {
    let padding: CGFloat
    @Environment(\.insetPanel) private var insetPanel
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: insetPanel ? 14 : 18, style: .continuous)
        content.frame(maxWidth: .infinity, alignment: .leading).padding(padding)
            .background(Palette.surface, in: shape)
            .overlay(shape.strokeBorder(Palette.line))
            .shadow(color: .black.opacity(insetPanel ? 0 : 0.04), radius: 10, y: 3)
    }
}

/// Physical-looking keys for the chosen shortcut; the accessible name stays the full binding.
struct Keycaps: View {
    let shortcut: DictationShortcut
    var large = false
    private var keys: [(glyph: String, name: String?)] {
        if shortcut.isModifierOnly {
            let side = shortcut.keyLabel.split(separator: " ").first.map(String.init) ?? ""
            let glyph = [59: "⌃", 62: "⌃", 58: "⌥", 61: "⌥", 54: "⌘", 55: "⌘", 56: "⇧", 60: "⇧"][Int(shortcut.keyCode)] ?? ""
            return [(glyph, "\(side.lowercased()) \(shortcut.keyLabel.split(separator: " ").last.map { $0.lowercased() } ?? "")")]
        }
        let mods = [(DictationShortcut.control, "⌃"), (DictationShortcut.option, "⌥"), (DictationShortcut.shift, "⇧"), (DictationShortcut.command, "⌘")]
            .filter { shortcut.modifiers & $0.0 != 0 }.map { ($0.1, String?.none) }
        return mods + [(shortcut.keyLabel, nil)]
    }
    var body: some View {
        HStack(spacing: large ? 10 : 6) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in Keycap(glyph: key.glyph, name: key.name, large: large) }
        }.accessibilityElement(children: .ignore).accessibilityLabel(shortcut.accessibilityName)
    }
}

private struct Keycap: View {
    let glyph: String
    let name: String?
    let large: Bool
    var body: some View {
        let height: CGFloat = large ? 56 : 32
        let shape = RoundedRectangle(cornerRadius: large ? 11 : 7, style: .continuous)
        Group {
            if let name {
                VStack(alignment: .leading, spacing: 0) {
                    HStack { Spacer(minLength: 0); Text(glyph).font(.system(size: large ? 15 : 10, weight: .medium)) }
                    Spacer(minLength: 0)
                    Text(name).font(.system(size: large ? 12 : 9, weight: .medium)).lineLimit(1).fixedSize()
                }.padding(.horizontal, large ? 11 : 7).padding(.vertical, large ? 8 : 4)
                    .frame(minWidth: large ? 116 : 72, minHeight: height, maxHeight: height)
            } else {
                Text(glyph).font(.system(size: large ? 22 : 13, weight: .medium)).lineLimit(1).fixedSize()
                    .padding(.horizontal, glyph.count > 1 ? (large ? 16 : 9) : 0)
                    .frame(minWidth: height, minHeight: height, maxHeight: height)
            }
        }.fixedSize(horizontal: true, vertical: false).foregroundStyle(Palette.text)
            .background {
                ZStack {
                    shape.fill(Palette.line).offset(y: large ? 3 : 2)
                    shape.fill(Palette.key)
                    shape.stroke(Palette.line.opacity(0.8), lineWidth: 1)
                }
            }.padding(.bottom, large ? 3 : 2)
    }
}

struct Brand: View {
    private static let mark: NSImage = {
        guard let url = Bundle.module.url(forResource: "within-mark", withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return NSImage() }
        return image
    }()
    var compact = false
    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: Self.mark).renderingMode(.template).resizable().scaledToFit()
                .frame(width: compact ? 27 : 42, height: compact ? 27 : 42)
                .foregroundStyle(Palette.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("within").font(.system(size: compact ? 17 : 29, weight: .semibold)).tracking(-0.6)
                Text("by Made Ordinary").font(.system(size: compact ? 9 : 10)).foregroundStyle(Palette.secondary)
            }
        }.accessibilityElement(children: .combine)
    }
}

struct PrivacyFooter: View {
    var text = "On your Mac. No recordings or dictation history saved."
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield").accessibilityHidden(true)
            Text(text)
        }.font(.system(size: 11)).foregroundStyle(Palette.secondary)
            .frame(maxWidth: .infinity).padding(.vertical, 14)
    }
}

struct PermissionRow: View {
    /// `unknown` is for a permission Within can't read, such as System Audio Recording: no state is claimed, and the
    /// button opens System Settings.
    enum Display { case allowed, needed, unknown }
    let title: String
    let detail: String
    let display: Display
    let action: () -> Void
    init(title: String, detail: String, allowed: Bool, action: @escaping () -> Void) {
        self.init(title: title, detail: detail, display: allowed ? .allowed : .needed, action: action)
    }
    init(title: String, detail: String, display: Display, action: @escaping () -> Void) {
        self.title = title; self.detail = detail; self.display = display; self.action = action
    }
    var body: some View {
        let allowed = display == .allowed
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: allowed ? "checkmark.circle.fill" : display == .unknown ? "info.circle" : "lock.circle")
                .foregroundStyle(allowed ? Palette.accent : Palette.secondary).font(.system(size: 18)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if allowed { Label("Allowed", systemImage: "checkmark").font(.system(size: 11)).foregroundStyle(Palette.accent) }
            else if display == .unknown { Button("Open System Settings…", action: action).accessibilityLabel("Open System Settings for \(title)") }
            else { Button("Allow…", action: action).accessibilityLabel("Allow \(title)") }
        }.padding(.vertical, 4)
    }
}

/// A native disclosure whose whole label row also opens and closes it. On macOS, DisclosureGroup otherwise answers
/// only clicks on its small arrow, which makes a row that looks clickable feel broken. The arrow keeps the system's
/// keyboard focus and VoiceOver disclosure behavior; the label only widens the mouse target.
struct WithinDisclosure<Header: View, Content: View>: View {
    @Binding var isExpanded: Bool
    @ViewBuilder var header: () -> Header
    @ViewBuilder var content: () -> Content
    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) { content() } label: {
            header().frame(maxWidth: .infinity, minHeight: 28, alignment: .leading).contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() } }
        }
    }
}

struct ModelPanel: View {
    @ObservedObject var model: AppModel
    @State private var showingRemove = false
    @State private var showingDetails = false
    var allowRemoval = true
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Speech on your Mac", systemImage: "internaldrive").font(.system(size: 14, weight: .semibold))
                Spacer()
                if model.modelInstalled { Label("Installed", systemImage: "checkmark.circle").font(.system(size: 11)).foregroundStyle(Palette.accent) }
            }
            Text(model.modelMessage).font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            if model.modelBusy {
                if model.modelDownloading {
                    ProgressView(value: model.downloadProgress).accessibilityLabel("Model download progress")
                    Button("Cancel download", action: model.cancelDownload)
                } else { ProgressView().controlSize(.small).accessibilityLabel("Preparing local model") }
            } else if !model.modelInstalled {
                Text("Download 632 MB from Hugging Face. The host receives your IP address. After installation, transcription runs offline.")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button(model.hasPartialModelDownload ? "Resume download" : "Download local model", action: model.downloadModel).primaryAction()
                        .disabled(model.workerBusy || model.phase != .ready || model.meetings.isOpen)
                        .accessibilityHint(model.meetings.isOpen ? AppModel.meetingDownloadRefusal : "")
                    if model.hasPartialModelDownload {
                        Button("Clear partial download", action: model.clearPartialModelDownload).quietAction()
                            .disabled(model.workerBusy || model.phase != .ready || model.meetings.isOpen)
                    }
                }
                if model.meetings.isOpen { meetingReason(AppModel.meetingDownloadRefusal) }
            } else if allowRemoval {
                Button("Remove model…", role: .destructive) { showingRemove = true }
                    .disabled(model.workerBusy || model.phase != .ready || model.meetings.isOpen)
                    .accessibilityHint(model.meetings.isOpen ? AppModel.meetingModelRefusal : "")
                if model.meetings.isOpen { meetingReason(AppModel.meetingModelRefusal) }
            }
            WithinDisclosure(isExpanded: $showingDetails) {
                Text("Model details & licenses").font(.system(size: 12))
            } content: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Parakeet TDT 0.6B v3 · used for English\n632 MB · CC BY 4.0\nCore ML conversion by Fluid Inference")
                    Text("Stored in ~/Library/Application Support/Within/Models")
                    Link("Model source & attribution ↗", destination: URL(string: "https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml")!).foregroundStyle(Palette.accent)
                    Text("Opening the link connects to Hugging Face in your browser.")
                }.font(.system(size: 11)).foregroundStyle(Palette.secondary).padding(.top, 8)
            }
        }.confirmationDialog("Remove the local speech model?", isPresented: $showingRemove) {
            Button("Remove model", role: .destructive, action: model.removeModel)
            Button("Keep model", role: .cancel) {}
        } message: { Text("You’ll need to download it again to dictate. Your preferences stay on this Mac.") }
    }
    /// Why a model button is disabled during a meeting, under it, so the status line keeps describing the model.
    private func meetingReason(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
