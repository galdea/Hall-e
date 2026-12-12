import SwiftUI
import CoreText

/// Same palette, radii, wordmark and Plex Sans outlines as android/mobile-ui.
enum Grafito {
    static let background = color(0x33353a)
    static let top = color(0x3b3e44)
    static let card = color(0x43464d)
    static let field = color(0x50545c)
    static let text = color(0xeef0f3)
    static let muted = color(0xc3c7ce)
    static let accent = color(0x60a5fa)
    static let paper = color(0xf6f4f0)
    static let ink = color(0x1d1a17)
    static let error = color(0xff9b92)
    private static func color(_ value: Int) -> Color {
        Color(.sRGB, red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255,
              blue: Double(value & 255) / 255)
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
            .foregroundStyle(primary ? Grafito.ink : Grafito.text)
            .padding(.horizontal, 16).frame(minHeight: 38)
            .background(primary ? Grafito.paper : Grafito.field, in: Capsule())
            .contentShape(Capsule())
            .opacity(enabled ? configuration.isPressed ? 0.72 : 1 : 0.5)
    }
}

extension View {
    func grafitoPanel() -> some View {
        self.font(Grafito.font(14)).foregroundStyle(Grafito.text).tint(Grafito.accent)
            .environment(\.colorScheme, .dark)
    }
}
