import SwiftUI
import AppKit

struct AISettingsView: View {
    @State private var config = LLMProviderConfig.load()
    @State private var apiKeyInput = ""
    @State private var keyIsSet = false
    @State private var revealKey = false
    @State private var testResult: String?
    @State private var testing = false

    var body: some View {
        Form {
            Section(AISettingsCopy.provider) {
                Picker(AISettingsCopy.provider, selection: $config.kind) {
                    ForEach(ProviderKind.allCases) { Text($0.displayName).tag($0) }
                }
                .onChange(of: config.kind) { _, kind in
                    if config.baseURL.isEmpty || !kind.baseURLEditable { config.baseURL = kind.defaultBaseURL }
                    if config.model.isEmpty { config.model = kind.defaultModel }
                    refreshKeyStatus()
                }

                if config.kind != .disabled {
                    TextField(PublicUICopy.text("Base URL", "URL base"), text: $config.baseURL)
                        .disabled(!config.kind.baseURLEditable)
                        .foregroundStyle(config.kind.baseURLEditable ? .primary : .secondary)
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
                        Button(PublicUICopy.text("Save", "Guardar")) { saveKey() }
                            .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    HStack {
                        Image(systemName: keyIsSet ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(keyIsSet ? .green : .secondary)
                        Text(keyIsSet ? PublicUICopy.text("Key stored in macOS Keychain", "Clave guardada en el Llavero de macOS")
                                      : PublicUICopy.text("No key stored", "Ninguna clave guardada"))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if keyIsSet { Button(PublicUICopy.text("Clear", "Borrar")) { clearKey() }.foregroundStyle(.red) }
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
            refreshKeyStatus()
        }
    }

    private func refreshKeyStatus() {
        // resolveAPIKey also migrates keys stored by older builds under the
        // host-derived account.
        keyIsSet = config.resolveAPIKey() != nil
    }

    /// Heal configs pointing at models Google has since retired.
    private func migrateStaleModel() {
        let retired = ["gemini-1.5-flash", "gemini-1.5-pro", "gemini-pro"]
        if config.kind == .gemini, retired.contains(config.model) {
            config.model = config.kind.defaultModel
            config.save()
        }
    }
    private func saveKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try? KeychainStore.set(trimmed, account: config.keychainAccount)
        apiKeyInput = ""
        revealKey = false
        refreshKeyStatus()
    }
    private func clearKey() {
        KeychainStore.delete(account: config.keychainAccount)
        if config.legacyKeychainAccount != config.keychainAccount {
            KeychainStore.delete(account: config.legacyKeychainAccount)
        }
        refreshKeyStatus()
    }

    private func testConnection() async {
        testing = true; testResult = nil
        defer { testing = false }
        config.save()
        let key = config.kind.needsAPIKey ? config.resolveAPIKey() : nil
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
