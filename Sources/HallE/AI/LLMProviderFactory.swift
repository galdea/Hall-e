import Foundation

/// Builds the active provider from config + Keychain. Returns DisabledLLMProvider
/// whenever AI is off or the config is incomplete.
enum LLMProviderFactory {
    /// Only safe off the main actor: resolving the key reads the Keychain,
    /// which can wait on a macOS authorization dialog. Main-actor callers use
    /// `makeAsync`.
    static func make(config: LLMProviderConfig = .load()) -> LLMProvider {
        guard config.useAI, config.kind != .disabled else { return DisabledLLMProvider() }
        if let warning = config.adapterWarning { return DisabledLLMProvider(reason: warning) }
        return build(config: config, key: config.kind.needsAPIKey ? config.resolveAPIKey() : nil)
    }

    /// Same decision as `make`, with the Keychain read off the main thread.
    static func makeAsync(config: LLMProviderConfig = .load()) async -> LLMProvider {
        guard config.useAI, config.kind != .disabled else { return DisabledLLMProvider() }
        if let warning = config.adapterWarning { return DisabledLLMProvider(reason: warning) }
        return build(config: config, key: config.kind.needsAPIKey ? await config.resolveAPIKeyAsync() : nil)
    }

    private static func build(config: LLMProviderConfig, key: String?) -> LLMProvider {
        if config.kind.needsAPIKey && (key == nil || key!.isEmpty) {
            Log.ai.warning("AI is enabled but no API key is stored for \(config.kind.rawValue, privacy: .public); AI features are inactive")
            return DisabledLLMProvider(reason: "No API key saved for \(config.kind.displayName)")
        }
        if config.model.isEmpty {
            Log.ai.warning("AI is enabled but no model is set for \(config.kind.rawValue, privacy: .public); AI features are inactive")
            return DisabledLLMProvider(reason: "No model set for \(config.kind.displayName)")
        }

        switch config.kind {
        case .anthropic:
            return AnthropicProvider(config: config, apiKey: key)
        case .gemini:
            return GeminiProvider(config: config, apiKey: key)
        case .openAI, .openRouter, .ollama, .lmStudio, .mistral, .custom:
            return OpenAICompatibleProvider(config: config, apiKey: key)
        case .disabled:
            return DisabledLLMProvider()
        }
    }

    /// A provider built directly for a "test connection" (uses a provided key,
    /// bypassing the useAI gate).
    static func makeForTest(config: LLMProviderConfig, apiKey: String?) -> LLMProvider {
        if let warning = config.adapterWarning { return DisabledLLMProvider(reason: warning) }
        return switch config.kind {
        case .anthropic: AnthropicProvider(config: config, apiKey: apiKey)
        case .gemini: GeminiProvider(config: config, apiKey: apiKey)
        case .disabled: DisabledLLMProvider()
        default: OpenAICompatibleProvider(config: config, apiKey: apiKey)
        }
    }
}
