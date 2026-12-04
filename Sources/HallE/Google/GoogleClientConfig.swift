import Foundation

/// Parsed Google Desktop OAuth client (the `installed` object from the JSON that
/// Google Cloud Console produces for a Desktop app). Non-secret enough to keep
/// in Application Support (0600); it identifies the app, not a user.
struct GoogleClientConfig: Codable, Equatable {
    var clientId: String
    var clientSecret: String
    var authURI: String
    var tokenURI: String

    /// Parse the raw downloaded JSON (either the `{ "installed": {...} }` wrapper
    /// or a bare object).
    static func parse(_ data: Data) throws -> GoogleClientConfig {
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let installed = (obj["installed"] as? [String: Any])
            ?? (obj["web"] as? [String: Any])
            ?? obj
        guard let clientId = installed["client_id"] as? String, !clientId.isEmpty else {
            throw ConfigError.missing("client_id")
        }
        let clientSecret = installed["client_secret"] as? String ?? ""
        let authURI = installed["auth_uri"] as? String ?? "https://accounts.google.com/o/oauth2/v2/auth"
        let tokenURI = installed["token_uri"] as? String ?? "https://oauth2.googleapis.com/token"
        return GoogleClientConfig(clientId: clientId, clientSecret: clientSecret,
                                  authURI: authURI, tokenURI: tokenURI)
    }

    enum ConfigError: Error, LocalizedError {
        case missing(String)
        case notImported
        var errorDescription: String? {
            switch self {
            case .missing(let f): "OAuth client JSON is missing '\(f)'."
            case .notImported: PublicUICopy.text("Connecting Google Calendar is temporarily unavailable.", "Por el momento no se puede conectar Google Calendar.")
            }
        }
    }

    // MARK: - Persistence (Application Support, 0600)

    /// Google refuses a Desktop client's code exchange without `client_secret`, so a config without
    /// one identifies the app but can never finish signing anybody in.
    var canExchange: Bool { !clientSecret.isEmpty }

    static func load(bundledID: String? = Bundle.main.object(forInfoDictionaryKey: "HallEGoogleDesktopClientID") as? String,
                     file: URL = AppPaths.googleClientFile) -> GoogleClientConfig? {
        let stored = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
        guard let id = bundledID else { return stored }
        guard id.hasSuffix(".apps.googleusercontent.com") else { return nil }
        let authURI = "https://accounts.google.com/o/oauth2/v2/auth"
        let tokenURI = "https://oauth2.googleapis.com/token"
        // The bundled identifier carries no secret, so on its own it cannot exchange a code. A client
        // imported or left on this Mac that can exchange wins over it, even when the identifiers
        // differ: a secret-less bundled client would only fail at Google. The bundle still pins both
        // destinations, so an imported file can never redirect the exchange somewhere else.
        let usable = stored.flatMap { local -> GoogleClientConfig? in
            guard local.canExchange, local.tokenURI == tokenURI,
                  local.authURI == authURI || local.authURI == "https://accounts.google.com/o/oauth2/auth"
            else { return nil }
            return GoogleClientConfig(clientId: local.clientId, clientSecret: local.clientSecret,
                                      authURI: authURI, tokenURI: tokenURI)
        }
        return usable ?? GoogleClientConfig(clientId: id, clientSecret: "", authURI: authURI, tokenURI: tokenURI)
    }

    func save() throws {
        let data = try JSONEncoder().encode(self)
        try data.write(to: AppPaths.googleClientFile, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: AppPaths.googleClientFile.path)
    }

    static func importFromJSON(_ data: Data) throws -> GoogleClientConfig {
        let config = try parse(data)
        try config.save()
        return config
    }
}
