import Foundation
import Testing
@testable import HallE

@Suite("Grafito · WCAG AA contrast on opaque surfaces")
struct GrafitoContrastTests {
    private static func relativeLuminance(_ hex: Int) -> Double {
        func channel(_ shift: Int) -> Double {
            let srgb = Double((hex >> shift) & 0xFF) / 255.0
            return srgb <= 0.04045 ? srgb / 12.92 : pow((srgb + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    private static func contrastRatio(_ fg: Int, on bg: Int) -> Double {
        let l1 = relativeLuminance(fg)
        let l2 = relativeLuminance(bg)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    @Test func primaryAndSecondaryTextMeetAAAcrossOpaqueSurfacesInBothModes() {
        let surfaces: [(String, (light: Int, dark: Int))] = [
            ("background", Grafito.Hex.background),
            ("top", Grafito.Hex.top),
            ("card", Grafito.Hex.card),
            ("field", Grafito.Hex.field),
            ("selectedFill", Grafito.Hex.selectedFill),
        ]
        let foregrounds: [(String, (light: Int, dark: Int))] = [
            ("text", Grafito.Hex.text),
            ("muted", Grafito.Hex.muted),
            ("accent", Grafito.Hex.accent),
            ("error", Grafito.Hex.error),
        ]
        for (surfaceName, surface) in surfaces {
            for (fgName, fg) in foregrounds {
                let lightRatio = Self.contrastRatio(fg.light, on: surface.light)
                let darkRatio = Self.contrastRatio(fg.dark, on: surface.dark)
                #expect(lightRatio >= 4.5, "Light \(fgName) on \(surfaceName) measured \(lightRatio)")
                #expect(darkRatio >= 4.5, "Dark \(fgName) on \(surfaceName) measured \(darkRatio)")
            }
        }
    }

    @Test func primaryCapsuleAndSecondaryMutedMeetAAInBothModes() {
        #expect(Self.contrastRatio(Grafito.Hex.primaryLabel.light, on: Grafito.Hex.primaryFill.light) >= 10.0)
        #expect(Self.contrastRatio(Grafito.Hex.primaryLabel.dark, on: Grafito.Hex.primaryFill.dark) >= 10.0)
        #expect(Self.contrastRatio(Grafito.Hex.secondaryMuted.light, on: Grafito.Hex.background.light) >= 4.5)
        #expect(Self.contrastRatio(Grafito.Hex.secondaryMuted.dark, on: Grafito.Hex.background.dark) >= 4.5)
        #expect(Self.contrastRatio(0xffffff, on: Grafito.Hex.prominentBlue.light) >= 4.5)
        #expect(Self.contrastRatio(0xffffff, on: Grafito.Hex.prominentBlue.dark) >= 4.5)
    }
}
