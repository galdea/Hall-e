import SwiftUI
import AppKit

/// The finer visual system the Workspace map, catalogue and project sheet use:
/// 13 pt type, hairlines instead of filled blocks, 7/10/14 radii and 28 pt
/// controls. Same palette family as `Grafito`, whose values stay untouched for
/// the screens that still use them (invitations, sign-in, editors).
enum Atlas {
    static let background = pair(0xf6f4f0, 0x2f3136)
    static let top = pair(0xf1eee9, 0x34363c)
    static let card = pair(0xffffff, 0x3a3d44)
    static let field = pair(0xeae7e1, 0x43464e)
    static let hover = pair(0xefebe5, 0x383b42)
    static let selected = pair(0xe6e2da, 0x40434b)
    static let text = pair(0x1d1a17, 0xeef0f3)
    static let dim = pair(0x55524c, 0xc9cdd4)
    static let faint = pair(0x67635c, 0x9da2ab)
    static let accent = pair(0x1d4ed8, 0x60a5fa)
    static let accentText = pair(0x1d4ed8, 0xa5cdfd)
    static let primaryFill = pair(0x1d1a17, 0xf6f4f0)
    static let primaryLabel = pair(0xf6f4f0, 0x1d1a17)
    static let lead = pair(0x8a857c, 0x7f858f)
    static let line = text.opacity(0.09)
    static let lineStrong = text.opacity(0.16)

    static let windowRadius: CGFloat = 14
    static let boxRadius: CGFloat = 10
    static let controlRadius: CGFloat = 7
    static let controlHeight: CGFloat = 28
    static let sidebarWidth: CGFloat = 360

    /// The one easing every Workspace transition uses.
    static func ease(_ duration: Double = 0.55) -> Animation { .timingCurve(0.22, 1, 0.36, 1, duration: duration) }

    static func font(_ size: CGFloat = 13, _ weight: Font.Weight = .regular) -> Font { Grafito.font(size, weight) }

    private static func pair(_ light: Int, _ dark: Int) -> Color {
        Color(NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }
}

struct AtlasButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, ghost, accent }
    var kind: Kind = .secondary
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Atlas.font(12.5, .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 11).frame(height: Atlas.controlHeight)
            .background(background, in: RoundedRectangle(cornerRadius: Atlas.controlRadius))
            .overlay(RoundedRectangle(cornerRadius: Atlas.controlRadius)
                .strokeBorder(kind == .secondary ? Atlas.lineStrong : .clear, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: Atlas.controlRadius))
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
    }

    private var foreground: Color {
        switch kind {
        case .primary: Atlas.primaryLabel
        case .accent: .white
        case .secondary: Atlas.text
        case .ghost: Atlas.dim
        }
    }
    private var background: Color {
        switch kind {
        case .primary: Atlas.primaryFill
        case .accent: Grafito.prominentBlue
        case .secondary, .ghost: .clear
        }
    }
}

/// A plain text field in the Workspace style: field fill, 7 pt radius, accent ring on focus.
struct AtlasField: View {
    let prompt: String
    @Binding var text: String
    var symbol: String? = nil
    var onSubmit: () -> Void = {}
    /// Bump to put the caret in the field (⌘F).
    var focusTrigger = 0
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Atlas.faint) }
            TextField(prompt, text: $text).textFieldStyle(.plain).font(Atlas.font(13))
                .focused($focused).onSubmit(onSubmit)
        }
        .padding(.horizontal, 9).frame(height: Atlas.controlHeight)
        .background(Atlas.field, in: RoundedRectangle(cornerRadius: Atlas.controlRadius))
        .overlay(RoundedRectangle(cornerRadius: Atlas.controlRadius)
            .strokeBorder(focused ? Atlas.accent : .clear, lineWidth: 1))
        .onChange(of: focusTrigger) { _, _ in focused = true }
    }
}

struct AtlasHairline: View {
    var body: some View { Rectangle().fill(Atlas.line).frame(height: 1) }
}

/// Small caps-style section label used across the sheet and the wizard.
struct AtlasSectionLabel: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(Atlas.font(10.5, .medium)).kerning(0.6).foregroundStyle(Atlas.faint)
    }
}

/// A project's mark: its logo when it has one, otherwise its initials on a calm tile.
struct AtlasLogo: View {
    let name: String
    let image: NSImage?
    var size: CGFloat = 24
    var round = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: round ? size / 2 : size * 0.26)
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
            } else {
                Text(Self.initials(name)).font(Atlas.font(size * 0.38, .medium)).foregroundStyle(Atlas.text)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Atlas.field)
            }
        }
        .frame(width: size, height: size).clipShape(shape)
        .overlay(shape.strokeBorder(Atlas.lineStrong, lineWidth: 1))
        .accessibilityHidden(true)
    }

    static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(2)
        if words.count == 1, let word = words.first { return String(word.prefix(2)).uppercased() }
        return words.compactMap(\.first).map { String($0).uppercased() }.joined()
    }
}

extension View {
    /// A menu whose label is drawn as given, not flattened into a system pop-up button.
    func atlasMenu() -> some View {
        menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }
}
