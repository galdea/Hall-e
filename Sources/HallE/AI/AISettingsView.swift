import SwiftUI
import AppKit

struct AISettingsView: View {
    @State private var config = LLMProviderConfig.load()
    @State private var apiKeyInput = ""
    @State private var keyIsSet = false
    @State private var revealKey = false
    @State private var testResult: String?
    @State private var testing = false
    /// macOS may be showing a Keychain authorization dialog. Say so rather than
    /// letting the window look hung — but only after a short delay, so an
    /// instant answer does not flash a warning.
    @State private var awaitingKeychain = false
    @State private var keychainWaitTask: Task<Void, Never>?
    /// The account the newest key lookup is for. A quick provider switch can
    /// make an older lookup finish last; its answer is dropped.
    @State private var keyStatusAccount: String?

    var body: some View {
        Form {
            Section(AISettingsCopy.provider) {
                Picker(AISettingsCopy.provider, selection: $config.kind) {
                    ForEach(ProviderKind.allCases) { Text($0.displayName).tag($0) }
                }
                .onChange(of: config.kind) { _, kind in
                    config.applyKindChange(to: kind)
                    Task { @MainActor in await refreshKeyStatus() }
                }

                if config.kind != .disabled {
                    TextField(PublicUICopy.text("Base URL", "URL base"), text: $config.baseURL)
                        .disabled(!config.kind.baseURLEditable)
                        .foregroundStyle(config.kind.baseURLEditable ? .primary : .secondary)
                    if !config.baseURL.isEmpty && !config.hasValidHTTPBaseURL {
                        Text(PublicUICopy.text(
                            "Invalid base URL — must start with http:// or https://",
                            "URL base inválida — debe comenzar con http:// o https://"
                        ))
                        .font(.caption)
                        .foregroundStyle(.red)
                    }
                    TextField(PublicUICopy.text("Model", "Modelo"), text: $config.model)
                }
            }

            if config.kind != .disabled && config.kind.needsAPIKey {
                Section(PublicUICopy.text("API Key", "Clave de API")) {
                    HStack(spacing: 6) {
                        // Reveal toggle: paste works reliably in a plain TextField,
                        // and the explicit Paste button is a guaranteed path
                        // regardless of the macOS SecureField paste quirk.
                        if revealKey {
                            TextField(AISettingsCopy.apiKeyPrompt, text: $apiKeyInput)
                        } else {
                            SecureField(AISettingsCopy.apiKeyPrompt, text: $apiKeyInput)
                        }
                        Button {
                            revealKey.toggle()
                        } label: {
                            Image(systemName: revealKey ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless).help(revealKey ? PublicUICopy.text("Hide", "Ocultar") : PublicUICopy.text("Show", "Mostrar"))
                        Button(PublicUICopy.text("Paste", "Pegar")) {
                            if let s = NSPasteboard.general.string(forType: .string) { apiKeyInput = s }
                        }
                        .help(PublicUICopy.text("Paste from clipboard", "Pegar desde el portapapeles"))
                        Button(PublicUICopy.text("Save", "Guardar")) { Task { @MainActor in await saveKey() } }
                            .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    HStack {
                        Image(systemName: keyIsSet ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(keyIsSet ? .green : .secondary)
                        Text(keyIsSet ? PublicUICopy.text("Key stored in macOS Keychain", "Clave guardada en el Llavero de macOS")
                                      : PublicUICopy.text("No key stored", "Ninguna clave guardada"))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if keyIsSet {
                            Button(PublicUICopy.text("Clear", "Borrar")) { Task { @MainActor in await clearKey() } }.foregroundStyle(.red)
                        }
                    }
                    if awaitingKeychain {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(PublicUICopy.text("Waiting for Keychain access…", "Esperando el acceso al Llavero…"))
                                .font(.caption)
                        }
                    }
                }
            }

            if config.kind != .disabled {
                Section(PublicUICopy.text("Connection", "Conexión")) {
                    Button {
                        Task { await testConnection() }
                    } label: {
                        if testing { HStack { ProgressView().controlSize(.small); Text(PublicUICopy.text("Testing…", "Probando…")) } }
                        else { Text(AISettingsCopy.testConnection) }
                    }
                    .disabled(testing)
                    if let testResult {
                        Text(testResult).font(.caption)
                            .foregroundStyle(testResult.hasPrefix("✓") ? .green : .red)
                            .textSelection(.enabled)
                    }
                }
            }

            Section(PublicUICopy.text("Privacy", "Privacidad")) {
                Toggle(PublicUICopy.text("Use AI features", "Usar las funciones de IA"), isOn: $config.useAI)
                Toggle(PublicUICopy.text("Allow cloud processing of transcripts and imported conversations",
                                         "Permitir el procesamiento en la nube de transcripciones y conversaciones importadas"),
                       isOn: $config.allowCloudTranscriptProcessing)
                    .disabled(!config.useAI)
                Toggle(PublicUICopy.text("Prefer local processing when available", "Preferir el procesamiento local cuando esté disponible"), isOn: $config.preferLocal)
                Text(PublicUICopy.text("Off by default. When disabled, remote providers receive project notes with raw transcript sections removed, but not imported ChatGPT, Codex, or WhatsApp conversation text. Local Ollama and LM Studio providers can use that local context without uploading it.",
                                       "Desactivado de forma predeterminada. Cuando está desactivado, los proveedores remotos reciben las notas de proyecto sin las secciones de transcripción en bruto, pero no el texto de las conversaciones importadas de ChatGPT, Codex o WhatsApp. Los proveedores locales Ollama y LM Studio sí pueden usar ese contexto local sin subirlo."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: config) { _, c in c.save() }
        .onAppear {
            migrateStaleModel()
            Task { @MainActor in await refreshKeyStatus() }
        }
    }

    /// The Keychain usually answers instantly. Announce the wait only when it
    /// does not, so saving a key does not flicker a dialog warning.
    private func beginKeychainWait() {
        keychainWaitTask?.cancel()
        keychainWaitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            awaitingKeychain = true
        }
    }

    private func endKeychainWait() {
        keychainWaitTask?.cancel()
        keychainWaitTask = nil
        awaitingKeychain = false
    }

    private func refreshKeyStatus() async {
        // resolveAPIKeyAsync also migrates keys stored by older builds under the
        // host-derived account. It runs off the main thread: a Keychain read can
        // wait on a macOS authorization dialog.
        let account = config.keychainAccount
        keyStatusAccount = account
        beginKeychainWait()
        let resolved = await config.resolveAPIKeyAsync()
        // A provider picked while this was in flight owns the answer now.
        guard keyStatusAccount == account else { return }
        endKeychainWait()
        keyIsSet = resolved != nil
    }

    /// Heal configs pointing at models Google has since retired.
    private func migrateStaleModel() {
        let retired = ["gemini-1.5-flash", "gemini-1.5-pro", "gemini-pro"]
        if config.kind == .gemini, retired.contains(config.model) {
            config.model = config.kind.defaultModel
            config.save()
        }
    }
    private func saveKey() async {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        beginKeychainWait()
        try? await KeychainStore.setAsync(trimmed, account: config.keychainAccount)
        endKeychainWait()
        apiKeyInput = ""
        revealKey = false
        await refreshKeyStatus()
    }
    private func clearKey() async {
        beginKeychainWait()
        await KeychainStore.deleteAsync(account: config.keychainAccount)
        if config.legacyKeychainAccount != config.keychainAccount {
            await KeychainStore.deleteAsync(account: config.legacyKeychainAccount)
        }
        endKeychainWait()
        await refreshKeyStatus()
    }

    private func testConnection() async {
        testing = true; testResult = nil
        defer { testing = false }
        config.save()
        let key = config.kind.needsAPIKey ? await config.resolveAPIKeyAsync() : nil
        let provider = LLMProviderFactory.makeForTest(config: config, apiKey: key)
        do {
            let r = try await provider.testConnection()
            testResult = "✓ \(r.latencyMs) ms — \(r.detail)"
        } catch {
            testResult = "✗ \(error.localizedDescription)"
        }
    }
}

/// The few strings on the AI pane that are written in more than one place — the
/// section title the picker repeats, the key field's prompt behind the reveal
/// toggle — so the two spellings can never drift apart.
enum AISettingsCopy {
    static var provider: String { PublicUICopy.text("Provider", "Proveedor") }
    static var apiKeyPrompt: String { PublicUICopy.text("API key…", "Clave de API…") }
    static var testConnection: String { PublicUICopy.text("Test Connection", "Probar la conexión") }
}
