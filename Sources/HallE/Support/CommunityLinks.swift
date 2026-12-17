import Foundation

enum CommunityLinks {
    static let github = URL(string: "https://github.com/galdea/Imba-Context")!
    static let latestRelease = URL(string: "https://github.com/galdea/Imba-Context/releases/latest")!
    // Replace only when the maintainer supplies a donation destination.
    static let support = URL(string: "https://github.com/galdea/Imba-Context#support")!
}

/// Inline bilingual copy while shared localization catalogs are being edited separately.
enum PublicUICopy {
    /// Test seam: renders copy in one language for the duration of a closure
    /// without writing the shared `appLanguage` preference, so suites running in
    /// parallel never see each other's language.
    @TaskLocal static var languageOverride: String?

    /// `"system"`, `"en"` or `"es"` — the override when one is installed,
    /// otherwise the language chosen in Settings.
    static var languageCode: String { languageOverride ?? AppPreferences.appLanguage }

    /// Resolves `"system"` against the machine's language, so callers that bake
    /// copy into system objects (notification categories, menus) agree with the
    /// SwiftUI views. Exposed so copy that is formatted rather than written — a
    /// date inside a generated title, say — can pick the matching locale
    /// instead of guessing.
    static var isSpanish: Bool {
        let code = languageCode
        return code == "es" || (code == "system" && Locale.autoupdatingCurrent.language.languageCode?.identifier == "es")
    }

    static func text(_ english: String, _ spanish: String) -> String {
        isSpanish ? spanish : english
    }
}
