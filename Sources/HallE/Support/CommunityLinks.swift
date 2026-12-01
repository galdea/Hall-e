import Foundation

enum CommunityLinks {
    static let github = URL(string: "https://github.com/galdea/Hall-e")!
    static let latestRelease = URL(string: "https://github.com/galdea/Hall-e/releases/latest")!
    // Replace only when the maintainer supplies a donation destination.
    static let support = URL(string: "https://github.com/galdea/Hall-e#support")!
}

/// Inline bilingual copy while shared localization catalogs are being edited separately.
enum PublicUICopy {
    /// Exposed so copy that is formatted rather than written — a date inside a
    /// generated title, say — can pick the matching locale instead of guessing.
    static var isSpanish: Bool {
        let code = AppPreferences.appLanguage
        return code == "es" || (code == "system" && Locale.autoupdatingCurrent.language.languageCode?.identifier == "es")
    }

    static func text(_ english: String, _ spanish: String) -> String {
        isSpanish ? spanish : english
    }
}
