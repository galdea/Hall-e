import Foundation

enum ProviderKind: String, Codable, CaseIterable, Identifiable {
    case disabled, openAI, openRouter, ollama, lmStudio, anthropic, gemini, mistral, custom
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .disabled: "Disabled"
        case .openAI: "OpenAI"
        case .openRouter: "OpenRouter"
        case .ollama: "Ollama (local)"
        case .lmStudio: "LM Studio (local)"
        case .anthropic: "Anthropic"
        case .gemini: "Google Gemini"
        case .mistral: "Mistral AI"
        case .custom: "Custom (OpenAI-compatible)"
        }
    }

    /// Default base URL for the kind (editable for local/custom).
    var defaultBaseURL: String {
        switch self {
        case .openAI: "https://api.openai.com/v1"
        case .openRouter: "https://openrouter.ai/api/v1"
        case .ollama: "http://localhost:11434/v1"
        case .lmStudio: "http://localhost:1234/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .mistral: "https://api.mistral.ai/v1"
        case .custom, .disabled: ""
        }
    }

    var defaultModel: String {
        switch self {
        case .openAI: "gpt-4o-mini"
        case .openRouter: "openai/gpt-4o-mini"
        case .ollama: "llama3.1"
        case .lmStudio: "local-model"
        case .anthropic: "claude-3-5-haiku-latest"
        case .gemini: "gemini-2.5-flash"
        case .mistral: "mistral-small-latest"
        case .custom, .disabled: ""
        }
    }

    /// Whether to send `response_format: json_object` (some local servers 400 on it).
    var supportsJSONMode: Bool {
        switch self { case .openAI, .openRouter, .gemini, .mistral: true; default: false }
    }

    var needsAPIKey: Bool {
        switch self { case .ollama, .lmStudio, .disabled: false; default: true }
    }

    var baseURLEditable: Bool {
        switch self { case .ollama, .lmStudio, .custom: true; default: false }
    }
}

/// LLM configuration. Deliberately contains NO API key — keys live only in the
/// Keychain, keyed by `keychainAccount`.
struct LLMProviderConfig: Codable, Equatable {
    var kind: ProviderKind = .disabled
    var baseURL: String = ""
    var model: String = ""
    var temperature: Double = 0.2
    var maxTokens: Int = 2048
    var timeoutSeconds: Double = 60
    var useAI: Bool = false
    var allowCloudTranscriptProcessing: Bool = false
    var preferLocal: Bool = true

    /// Per-provider Keychain account. Custom providers bind to the normalized origin
    /// so changing the custom endpoint never sends a saved key to a different host.
    var keychainAccount: String {
        if kind == .custom, let origin = Self.normalizedOrigin(effectiveBaseURL) {
            return KeychainStore.llmKeyAccount(providerKind: kind.rawValue, host: origin)
        }
        return KeychainStore.llmKeyAccount(providerKind: kind.rawValue, host: kind.rawValue)
    }

    /// Account used by older builds (derived from the editable base-URL host).
    var legacyKeychainAccount: String {
        let host = URL(string: baseURL)?.host ?? kind.rawValue
        return KeychainStore.llmKeyAccount(providerKind: kind.rawValue, host: host)
    }

    /// Reads the API key, migrating a legacy host-keyed entry to the stable
    /// account the first time it's seen.
    ///
    /// Blocks on the Keychain, so only off-main callers may use it; anything
    /// reachable from the main actor uses `resolveAPIKeyAsync`.
    func resolveAPIKey() -> String? {
        if let key = KeychainStore.get(account: keychainAccount), !key.isEmpty { return key }
        guard legacyKeychainAccount != keychainAccount,
              let legacy = KeychainStore.get(account: legacyKeychainAccount), !legacy.isEmpty
        else { return nil }
        try? KeychainStore.set(legacy, account: keychainAccount)
        return legacy
    }

    /// `resolveAPIKey` with every Keychain call on the Keychain queue, so a
    /// macOS authorization dialog cannot freeze the window that asked.
    func resolveAPIKeyAsync() async -> String? {
        if let key = await KeychainStore.valueAsync(account: keychainAccount), !key.isEmpty { return key }
        guard legacyKeychainAccount != keychainAccount,
              let legacy = await KeychainStore.valueAsync(account: legacyKeychainAccount), !legacy.isEmpty
        else { return nil }
        try? await KeychainStore.setAsync(legacy, account: keychainAccount)
        return legacy
    }

    static func load() -> LLMProviderConfig {
        AppPreferences.codable(LLMProviderConfig.self, forKey: AppPreferences.llmProviderConfigKey) ?? LLMProviderConfig()
    }
    func save() { AppPreferences.setCodable(self, forKey: AppPreferences.llmProviderConfigKey) }
}

// MARK: - Where a request actually goes

extension LLMProviderConfig {
    /// The base URL a request really uses. Every adapter resolves it this way,
    /// so the consent checks and the wire agree on one value.
    var effectiveBaseURL: String {
        baseURL.isEmpty ? kind.defaultBaseURL : baseURL
    }

    /// True only when the configured endpoint is this Mac's own loopback
    /// address. The provider *kind* proves nothing: `baseURL` is user-editable
    /// for exactly the kinds named "local", so a cloud endpoint can survive a
    /// switch to "Ollama (local)". A host elsewhere on the local network is not
    /// this Mac either, so it counts as remote and needs the cloud consent.
    var staysOnThisMac: Bool {
        Self.isLoopbackEndpoint(effectiveBaseURL)
    }

    /// True when raw transcripts and imported conversation text may reach the
    /// configured provider: either it runs on this Mac, or the user gave the
    /// explicit cloud-processing consent.
    var allowsSensitiveTranscriptContent: Bool {
        staysOnThisMac || allowCloudTranscriptProcessing
    }

    /// Adopt a newly picked provider. The base URL always follows the kind:
    /// keeping the previous one is how `https://api.openai.com/v1` survived a
    /// switch to "Ollama (local)".
    mutating func applyKindChange(to newKind: ProviderKind) {
        kind = newKind
        baseURL = newKind.defaultBaseURL
        if model.isEmpty || (!newKind.baseURLEditable && !isCompatibleModel) {
            model = newKind.defaultModel
        }
    }

    // Never redirect a saved custom key to a different provider.
    var isCompatibleModel: Bool {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let host = URL(string: effectiveBaseURL)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        switch host {
        case "api.anthropic.com": return kind == .anthropic && name.hasPrefix("claude")
        case "generativelanguage.googleapis.com": return name.hasPrefix("gemini-")
        case "api.mistral.ai", "api.openai.com":
            return !name.hasPrefix("gemini-") && !name.hasPrefix("claude")
                && !(host == "api.mistral.ai" && name.hasPrefix("gpt-"))
                && !(host == "api.openai.com" && name.hasPrefix("mistral"))
        default: return true
        }
    }

    var adapterWarning: String? {
        guard kind != .disabled, !isCompatibleModel else { return nil }
        return PublicUICopy.text("Check the provider, URL and model before connecting.",
                                 "Revisa el proveedor, la URL y el modelo antes de conectar.")
    }

    /// True when `effectiveBaseURL` is a safe `https` URL (or loopback `http` URL) with a non-empty host.
    var hasValidHTTPBaseURL: Bool {
        Self.isValidHTTPURL(effectiveBaseURL)
    }

    static func normalizedOrigin(_ raw: String) -> String? {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.user == nil, components.password == nil,
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        if let port = components.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    static func isValidHTTPURL(_ raw: String) -> Bool {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.user == nil, components.password == nil,
              let host = components.host, !host.isEmpty else { return false }
        if scheme == "http" {
            return isLoopbackEndpoint(raw)
        }
        return true
    }

    /// Whether `raw` is an `http(s)` URL whose host is this machine's loopback
    /// interface. Textual match only — no DNS — and anything unparseable, or
    /// carrying userinfo, is treated as remote.
    static func isLoopbackEndpoint(_ raw: String) -> Bool {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              // Userinfo hides the real host behind an "@"; never accept it.
              components.user == nil, components.password == nil,
              var host = components.host?.lowercased(), !host.isEmpty
        else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1" { return true }
        return isIPv4Loopback(host)
    }

    /// 127.0.0.0/8, written out in full. No DNS: a name is matched as text.
    private static func isIPv4Loopback(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  let value = Int(part), (0...255).contains(value) else { return nil }
            return value
        }
        return octets.count == 4 && octets[0] == 127
    }
}
