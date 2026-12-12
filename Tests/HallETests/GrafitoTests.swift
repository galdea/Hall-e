import AppKit
import Testing
@testable import HallE

@Suite("Grafito project resources")
struct GrafitoTests {
    @MainActor @Test func macIncludesMobileBrandAssets() throws {
        let mark = try #require(Grafito.logo)
        #expect(mark.size.width > mark.size.height)
        _ = Grafito.font(16)
        #expect(NSFont(name: "ImbaContextSans-Regular", size: 16) != nil)
        #expect(AppResources.bundle.url(forResource: "OFL", withExtension: "txt", subdirectory: "Grafito") != nil)
    }
}
