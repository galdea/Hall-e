import SwiftUI
import AppKit
import CoreText

/// Same palette, radii, wordmark and Plex Sans outlines as android/mobile-ui.
/// Every surface colour follows the system appearance: Grafito is a light and a
/// dark theme, never a dark island inside a light window. Text pairs are kept at
/// WCAG AA (>= 4.5:1) on `background`, `top`, `card` and `field` in both modes.
enum Grafito {
    enum Hex {
        static let background = (light: 0xf6f4f0, dark: 0x33353a)
        static let top = (light: 0xefece6, dark: 0x3b3e44)
        static let card = (light: 0xffffff, dark: 0x43464d)
        static let field = (light: 0xe8e5df, dark: 0x50545c)
        static let hoverFill = (light: 0xece8e1, dark: 0x40434a)
        static let selectedFill = (light: 0xe0dcd4, dark: 0x4b4f58)
        static let divider = (light: 0xd0cbc2, dark: 0x565a63)
        static let text = (light: 0x1d1a17, dark: 0xeef0f3)
        /// Light: 7.8:1 on card, 6.2:1 on field. Dark: 6.7:1 on card, 5.3:1 on field.
        static let muted = (light: 0x55524c, dark: 0xd4d7dc)
        /// Out-of-month numerals: readable >= 4.5:1 on `background` in both modes without translucency loss.
        static let secondaryMuted = (light: 0x67635c, dark: 0xb0b5be)
        /// Light: 6.7:1 on card, 5.3:1 on field. Dark: 5.7:1 on card, 4.6:1 on field.
        static let accent = (light: 0x1d4ed8, dark: 0xa5cdfd)
        /// Prominent button fill with white label: 6.7:1 (light) and 5.17:1 (dark).
        static let prominentBlue = (light: 0x1d4ed8, dark: 0x2563eb)
        /// Light: 6.5:1 on card. Dark: 6.2:1 on card, 5.0:1 on field.
        static let error = (light: 0xb91c1c, dark: 0xffc2bb)
        static let primaryFill = (light: 0x1d1a17, dark: 0xf6f4f0)
        static let primaryLabel = (light: 0xf6f4f0, dark: 0x1d1a17)
    }

    static let background = adaptive(Hex.background)
    static let top = adaptive(Hex.top)
    static let card = adaptive(Hex.card)
    static let field = adaptive(Hex.field)
    static let hoverFill = adaptive(Hex.hoverFill)
    static let selectedFill = adaptive(Hex.selectedFill)
    static let divider = adaptive(Hex.divider)
    static let text = adaptive(Hex.text)
    static let muted = adaptive(Hex.muted)
    static let secondaryMuted = adaptive(Hex.secondaryMuted)
    static let accent = adaptive(Hex.accent)
    static let prominentBlue = adaptive(Hex.prominentBlue)
    static let error = adaptive(Hex.error)
    static let paper = color(Hex.background.light)
    static let ink = color(Hex.text.light)
    /// The primary capsule inverts the surface so it stays the strongest element.
    static let primaryFill = adaptive(Hex.primaryFill)
    static let primaryLabel = adaptive(Hex.primaryLabel)

    private static func color(_ value: Int) -> Color { Color(nsColor(value)) }
    private static func nsColor(_ value: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }
    private static func adaptive(_ pair: (light: Int, dark: Int)) -> Color {
        Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? nsColor(pair.dark) : nsColor(pair.light)
        })
    }
    static let logo: NSImage? = AppResources.bundle.url(forResource: "imba", withExtension: "svg", subdirectory: "Grafito")
        .flatMap { NSImage(contentsOf: $0) }
    private static let face: String? = {
        guard let url = AppResources.bundle.url(forResource: "ImbaContextSans", withExtension: "ttf", subdirectory: "Grafito"),
              let data = CGDataProvider(url: url as CFURL), let font = CGFont(data),
              let name = font.postScriptName else { return nil }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        return name as String
    }()
    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        guard let face else { return .system(size: size, weight: weight) }
        return .custom(face, size: size, relativeTo: .body).weight(weight)
    }
}

struct GrafitoAction: ButtonStyle {
    var primary = true
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(Grafito.font(14, .medium))
            .foregroundStyle(primary ? Grafito.primaryLabel : Grafito.text)
            .padding(.horizontal, 16).frame(minHeight: 38)
            .background(primary ? Grafito.primaryFill : Grafito.field, in: Capsule())
            .contentShape(Capsule())
            .opacity(enabled ? configuration.isPressed ? 0.72 : 1 : 0.5)
    }
}

extension View {
    /// Grafito typography and tint; the colour scheme stays the system's.
    func grafitoPanel() -> some View {
        self.font(Grafito.font(14)).foregroundStyle(Grafito.text).tint(Grafito.accent)
    }
}
