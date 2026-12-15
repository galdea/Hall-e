import SwiftUI
import AppKit

enum HalleUI {
    static let cornerRadius: CGFloat = 10
    static let sectionSpacing: CGFloat = 18
    /// Text-safe warning colour: system orange fails AA as small text on light
    /// windows (~2.2:1). Light #a24b00 >= 4.6:1 on window/control backgrounds,
    /// dark #ff9f0a >= 5.5:1.
    static let warningText = adaptive(light: (0xa2, 0x4b, 0x00), dark: (0xff, 0x9f, 0x0a))
    /// Text-safe success colour. Light #17692b >= 5.5:1, dark #30d158 >= 5.6:1.
    static let successText = adaptive(light: (0x17, 0x69, 0x2b), dark: (0x30, 0xd1, 0x58))

    private static func adaptive(light: (Int, Int, Int), dark: (Int, Int, Int)) -> Color {
        func ns(_ c: (Int, Int, Int)) -> NSColor {
            NSColor(srgbRed: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: 1)
        }
        return Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ns(dark) : ns(light)
        })
    }
}

enum HalleStatusTone {
    case neutral, info, success, warning, error, recording
    var color: Color {
        switch self {
        case .neutral: .secondary
        case .info: .accentColor
        case .success: .green
        case .warning: .orange
        case .error, .recording: .red
        }
    }
}

struct HalleStatusBadge: View {
    let text: String
    var tone: HalleStatusTone = .neutral
    var body: some View {
        // The label stays primary text (AA in light and dark); the tone lives in
        // the dot and a faint tint, so orange/green never carry small text.
        HStack(spacing: 5) {
            Circle().fill(tone.color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(text).font(.caption2.weight(.medium))
                .lineLimit(1).truncationMode(.tail)
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(tone.color.opacity(0.10), in: Capsule())
        .overlay(Capsule().strokeBorder(tone.color.opacity(0.35)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

struct HalleCard<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: HalleUI.cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: HalleUI.cornerRadius).stroke(.separator.opacity(0.55)))
    }
}

struct HalleEmptyState: View {
    let symbol: String
    let title: String
    let detail: String
    var body: some View {
        // An empty detail renders nothing rather than a blank line.
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            if !detail.isEmpty { Text(detail) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
