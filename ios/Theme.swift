import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Language

/// Spanish or English, following the system language (Info.plist lists both in CFBundleLocalizations).
/// Any other system language falls back to English, the development region.
enum AppLanguage {
    static let isSpanish: Bool = {
        let preferred = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en"
        return preferred.lowercased().hasPrefix("es")
    }()
}

/// Returns the Spanish or English copy for the current system language.
func tr(_ es: String, _ en: String) -> String { AppLanguage.isSpanish ? es : en }

/// The default local folder keeps its stored Spanish name on disk; only its label is translated.
func folderLabel(_ name: String) -> String {
    folderID(name) == Library.defaultProject ? tr("Mis reuniones", "My meetings") : name
}

/// The stored folder name used for comparisons. An empty selection means the default folder.
/// Compare these, never `folderLabel`, so a folder literally named "My meetings" stays distinct
/// from the translated default folder.
func folderID(_ name: String) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? Library.defaultProject : trimmed
}

extension Meeting {
    /// The user-given name, or the recording date when the recording was never renamed.
    var displayTitle: String { title ?? date.formatted(date: .abbreviated, time: .shortened) }
}

// MARK: - Grafito palette (Light + Dark, follows the system)

extension Color {
    init(rgb value: Int) {
        self.init(red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }

    private static func adaptive(light: Int, dark: Int) -> Color {
        #if canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
        #else
        return Color(rgb: dark)
        #endif
    }

    /// Screen background: paper in Light, graphite in Dark.
    static let canvas = adaptive(light: 0xf6f4f0, dark: 0x33353a)
    /// Cards, chips and rows on top of `canvas`.
    static let surface = adaptive(light: 0xffffff, dark: 0x43464d)
    /// Primary text and the logo strokes.
    static let ink = adaptive(light: 0x1d1a17, dark: 0xeef0f3)
    /// Secondary text.
    static let inkSecondary = adaptive(light: 0x5a5e66, dark: 0xc3c7ce)
    /// The single accent blue (logo dots, prominent buttons, links). Darker in Light for contrast on paper.
    static let accent = adaptive(light: 0x1d64d8, dark: 0x60a5fa)
    /// Record indicator.
    static let record = adaptive(light: 0xd32f2f, dark: 0xff5a4f)
    /// Main record button: inverse of the canvas so it stays the strongest element in both modes.
    static let primaryFill = adaptive(light: 0x1d1a17, dark: 0xf6f4f0)
    static let onPrimary = adaptive(light: 0xf6f4f0, dark: 0x1d1a17)
    static let danger = adaptive(light: 0xc62828, dark: 0xff7b72)
    static let success = adaptive(light: 0x2e7d32, dark: 0x6fcf7a)
}

// MARK: - Status messages

/// Distinguishes errors (red + warning icon) from confirmations (green icon, secondary text).
struct StatusMessage: View {
    enum Kind { case error, success, info }
    let text: String
    var kind: Kind = .info

    init(_ text: String, kind: Kind = .info) {
        self.text = text
        self.kind = kind
    }

    var body: some View {
        Label {
            Text(text).foregroundStyle(kind == .error ? Color.danger : Color.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: icon).foregroundStyle(iconColor)
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(kind == .error ? tr("Error: ", "Error: ") + text : text)
    }

    private var icon: String {
        switch kind {
        case .error: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle"
        }
    }

    private var iconColor: Color {
        switch kind {
        case .error: return .danger
        case .success: return .success
        case .info: return .inkSecondary
        }
    }
}

// MARK: - Markdown

/// Renders the small Markdown subset used by shared summaries: headings, bullet lists and inline
/// emphasis/code. Links are shown as text but not opened, and unparseable lines fall back to plain text.
struct MarkdownText: View {
    let source: String

    private enum Block {
        case heading(Int, String)
        case bullet(String)
        case paragraph(String)
        case gap
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Self.blocks(source).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let text):
                    Self.inline(text).font(level <= 2 ? .headline : .subheadline.bold()).padding(.top, 4)
                case .bullet(let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "•")
                        Self.inline(text).fixedSize(horizontal: false, vertical: true)
                    }
                case .paragraph(let text):
                    Self.inline(text).fixedSize(horizontal: false, vertical: true)
                case .gap:
                    Color.clear.frame(height: 2)
                }
            }
        }
    }

    private static func blocks(_ source: String) -> [Block] {
        var result = [Block]()
        for raw in source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if case .gap = result.last {} else if !result.isEmpty { result.append(.gap) }
                continue
            }
            let hashes = line.prefix { $0 == "#" }.count
            if (1...6).contains(hashes), line.dropFirst(hashes).first == " " {
                result.append(.heading(hashes, String(line.dropFirst(hashes + 1))))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                result.append(.bullet(String(line.dropFirst(2))))
            } else {
                result.append(.paragraph(line))
            }
        }
        return result
    }

    private static func inline(_ text: String) -> Text {
        guard var attributed = try? AttributedString(
            markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return Text(verbatim: text)
        }
        for run in attributed.runs where run.link != nil { attributed[run.range].link = nil }
        return Text(attributed)
    }
}

struct SelectionCheckmarkIcon: View {
    enum Shape {
        case square
        case circle

        func symbolName(isSelected: Bool) -> String {
            switch self {
            case .square:
                return isSelected ? "checkmark.square.fill" : "square"
            case .circle:
                return isSelected ? "checkmark.circle.fill" : "circle"
            }
        }
    }

    let isSelected: Bool
    var shape: Shape = .circle
    var selectedColor: Color = .accentColor
    var unselectedColor: Color = .secondary

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Image(systemName: shape.symbolName(isSelected: isSelected))
                .id(isSelected)
                .foregroundStyle(isSelected ? selectedColor : unselectedColor)
                .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.85)))
        }
        .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.75), value: isSelected)
        .accessibilityHidden(true)
    }
}
