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
    /// letting the window look hung.
    @State private var awaitingKeychain = false

    var body: some View {
        Form {
            Section("Provider") {
                Picker("Provider", selection: $config.kind) {
                    ForEach(ProviderKind.allCases) { Text($0.displayName).tag($0) }
                }
                .onChange(of: config.kind) { _, kind in
                    if config.baseURL.isEmpty || !kind.baseURLEditable { config.baseURL = kind.defaultBaseURL }
                    if config.model.isEmpty { config.model = kind.defaultModel }
                    Task { @MainActor in await refreshKeyStatus() }
                }

                if config.kind != .disabled {
                    TextField("Base URL", text: $config.baseURL)
                        .disabled(!config.kind.baseURLEditable)
                        .foregroundStyle(config.kind.baseURLEditable ? .primary : .secondary)
                    TextField("Model", text: $config.model)
                }
            }

            if config.kind != .disabled && config.kind.needsAPIKey {
                Section("API Key") {
                    HStack(spacing: 6) {
                        // Reveal toggle: paste works reliably in a plain TextField,
                        // and the explicit Paste button is a guaranteed path
                        // regardless of the macOS SecureField paste quirk.
                        if revealKey {
                            TextField("API key…", text: $apiKeyInput)
                        } else {
                            SecureField("API key…", text: $apiKeyInput)
                        }
                        Button {
                            revealKey.toggle()
                        } label: {
                            Image(systemName: revealKey ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless).help(revealKey ? "Hide" : "Show")
                        Button("Paste") {
                            if let s = NSPasteboard.general.string(forType: .string) { apiKeyInput = s }
                        }
                        .help("Paste from clipboard")
                        Button("Save") { Task { @MainActor in await saveKey() } }
                            .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    HStack {
                        Image(systemName: keyIsSet ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(keyIsSet ? .green : .secondary)
                        Text(keyIsSet ? "Key stored in macOS Keychain" : "No key stored")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if keyIsSet {
                            Button("Clear") { Task { @MainActor in await clearKey() } }.foregroundStyle(.red)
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
                Section("Connection") {
                    Button {
                        Task { await testConnection() }
                    } label: {
                        if testing { HStack { ProgressView().controlSize(.small); Text("Testing…") } }
                        else { Text("Test Connection") }
                    }
                    .disabled(testing)
                    if let testResult {
                        Text(testResult).font(.caption)
                            .foregroundStyle(testResult.hasPrefix("✓") ? .green : .red)
                            .textSelection(.enabled)
                    }
                }
            }

            Section("Privacy") {
                Toggle("Use AI features", isOn: $config.useAI)
                Toggle("Allow cloud processing of transcripts and imported conversations",
                       isOn: $config.allowCloudTranscriptProcessing)
                    .disabled(!config.useAI)
                Toggle("Prefer local processing when available", isOn: $config.preferLocal)
                Text("Off by default. When disabled, remote providers receive project notes with raw transcript sections removed, but not imported ChatGPT, Codex, or WhatsApp conversation text. Local Ollama and LM Studio providers can use that local context without uploading it.")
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

    private func refreshKeyStatus() async {
        // resolveAPIKeyAsync also migrates keys stored by older builds under the
        // host-derived account. It runs off the main thread: a Keychain read can
        // wait on a macOS authorization dialog.
        awaitingKeychain = true
        let resolved = await config.resolveAPIKeyAsync()
        awaitingKeychain = false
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
        awaitingKeychain = true
        try? await KeychainStore.setAsync(trimmed, account: config.keychainAccount)
        awaitingKeychain = false
        apiKeyInput = ""
        revealKey = false
        await refreshKeyStatus()
    }
    private func clearKey() async {
        awaitingKeychain = true
        await KeychainStore.deleteAsync(account: config.keychainAccount)
        if config.legacyKeychainAccount != config.keychainAccount {
            await KeychainStore.deleteAsync(account: config.legacyKeychainAccount)
        }
        awaitingKeychain = false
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
