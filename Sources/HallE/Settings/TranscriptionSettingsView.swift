import SwiftUI
import Speech
import AppKit

/// Copy this pane builds in code rather than writing into the view body:
/// alert bodies, clipboard and Keychain failures, and the cloud confirmation
/// message. Kept at file scope so a test can read it without a window.
enum TranscriptionSettingsCopy {
    static var clipboardEmpty: String {
        PublicUICopy.text("Copy your API key from the provider’s website first, then press Paste.",
                          "Primero copia tu clave API desde el sitio del proveedor y luego presiona Pegar.")
    }

    static func keychainRemoveFailed(_ provider: String) -> String {
        PublicUICopy.text("macOS Keychain could not remove the \(provider) key. Please try again.",
                          "El Llavero de macOS no pudo eliminar la clave de \(provider). Inténtalo de nuevo.")
    }

    static var deepgramAudioConfirmation: String {
        PublicUICopy.text("Meeting audio will be sent to Deepgram. Confirm participant notice/consent as required.",
                          "El audio de la reunión se enviará a Deepgram. Confirma el aviso o consentimiento de los participantes según corresponda.")
    }

    static var elevenLabsAudioConfirmation: String {
        PublicUICopy.text("Meeting audio will be sent to ElevenLabs (Scribe v2) for transcription and speaker diarization. Confirm participant notice/consent as required.",
                          "El audio de la reunión se enviará a ElevenLabs (Scribe v2) para transcripción y separación de hablantes. Confirma el aviso o consentimiento de los participantes según corresponda.")
    }

    static var speechmaticsAudioConfirmation: String {
        PublicUICopy.text("Meeting audio will be sent to Speechmatics in the selected region and may remain there for up to 7 days. Confirm participant notice/consent, region, and that Model Training is off.",
                          "El audio de la reunión se enviará a Speechmatics en la región seleccionada y puede permanecer allí hasta 7 días. Confirma el aviso o consentimiento de los participantes, la región y que Model Training esté desactivado.")
    }
}

struct TranscriptionSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var engine = AppPreferences.transcriptionEngine
    @State private var language = AppPreferences.transcriptionLanguage
    @State private var durablePipelineEnabled = ImbaDurablePipelineFlag.isEnabled()
    @State private var accountCloudEnabled = AppPreferences.allowAccountCloudTranscription
    @State private var accountModel = AccountAgendaModel.shared
    @State private var speechAuthorized = SFSpeechRecognizer.authorizationStatus() == .authorized
    @State private var elevenLabsKey = ""
    @State private var elevenLabsKeyStored = false
    @State private var elevenLabsAudioEnabled = AppPreferences.allowElevenLabsAudioTranscription
    @State private var elevenLabsVerified = false
    @State private var deepgramKey = ""
    /// Resolved asynchronously in `onAppear`: asking the Keychain anything on
    /// the main actor can freeze the whole app behind an authorization dialog.
    @State private var deepgramKeyStored = false
    @State private var speechmaticsKey = ""
    @State private var speechmaticsKeyStored = false
    @State private var speechmaticsRegion = AppPreferences.speechmaticsRegion
    @State private var speechmaticsTrainingOff = AppPreferences.speechmaticsModelTrainingConfirmedOff
    @State private var speechmaticsAudioEnabled = AppPreferences.allowSpeechmaticsAudioTranscription
    @State private var cloudAudioEnabled = AppPreferences.allowCloudAudioTranscription
    @State private var monthlyLimit = AppPreferences.deepgramMonthlyLimitUSD
    @State private var cloudConfirmation: CloudConfirmation?
    @State private var keyError: String?
    @State private var cloudExpanded = false
    @State private var speechLocale: String?
    @State private var deepgramVerified = false
    @State private var speechmaticsVerified = false
    @State private var checkingTarget: CloudCredentialTarget?
    @State private var credentialCheckTask: Task<Void, Never>?
    @State private var credentialCheckID: UUID?
    /// True while a Keychain answer is outstanding *and* slow. macOS may be
    /// showing an authorization dialog; the window stays responsive and says
    /// what it is waiting for instead of appearing hung. Raised only after a
    /// short delay, so the ordinary instant answer does not flash a warning.
    @State private var awaitingKeychain = false
    @State private var keychainWaitTask: Task<Void, Never>?
    @State private var credentialRefreshID: UUID?

    private enum CloudConfirmation: String, Identifiable {
        case elevenLabsAudio, deepgramAudio, speechmaticsAudio
        var id: String { rawValue }
    }

    private var speechLanguage: String { language.sfSpeechCode }
    private func copy(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        Form {
            if accountModel.account != nil {
                Section(copy("Imba-Context account cloud transcription", "Transcripción en la nube con tu cuenta Imba-Context")) {
                    Toggle(copy("Automatically transcribe finished recordings with your Imba-Context account",
                                "Transcribir automáticamente las grabaciones terminadas con tu cuenta Imba-Context"),
                           isOn: $accountCloudEnabled)
                        .onChange(of: accountCloudEnabled) { _, value in
                            AppPreferences.allowAccountCloudTranscription = value
                        }
                    Text((accountModel.features.audioStorage || accountModel.features.directCloudTranscription)
                         ? copy("When Automatic is selected below, finished recordings are uploaded to your Imba-Context account and transcribed by ElevenLabs, and the transcript syncs to your phone. Turn this off, or pick On this Mac, to keep transcription here.",
                                "Cuando eliges Automático abajo, las grabaciones terminadas se envían a tu cuenta Imba-Context y las transcribe ElevenLabs, y la transcripción se sincroniza con tu teléfono. Desactívalo, o elige En este Mac, para transcribir aquí.")
                         : copy("Cloud transcription isn’t available on your account. Imba-Context will use Apple Speech on this Mac, or an API key below.",
                                "La transcripción en la nube no está disponible en tu cuenta. Imba-Context usará Apple Speech en este Mac o una clave API de abajo."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section(copy("Transcription", "Transcripción")) {
                Picker(copy("Provider", "Proveedor"), selection: $engine) {
                    ForEach(TranscriptionEnginePreference.allCases) { value in
                        Text(value.displayName).tag(value)
                    }
                }
                .onChange(of: engine) { _, value in
                    AppPreferences.transcriptionEngine = value
                    // Picking a cloud provider shows where its key goes,
                    // instead of a choice that silently needs a hidden step.
                    if [.elevenlabs, .deepgram, .speechmatics].contains(value) { cloudExpanded = true }
                }

                DisclosureGroup(copy("Advanced: on-device language", "Avanzado: idioma en este dispositivo")) {
                    Picker(copy("Apple Speech language", "Idioma de Apple Speech"), selection: $language) {
                        ForEach(TranscriptionLanguagePreference.allCases) { value in
                            Text(value.displayName).tag(value)
                        }
                    }
                    .onChange(of: language) { _, value in
                        AppPreferences.transcriptionLanguage = value
                        refreshSpeechReadiness()
                    }
                    Text(copy("Apple Speech uses one language at a time. Cloud providers can recognize English and Spanish in the same meeting.", "Apple Speech usa un idioma a la vez. Los proveedores en la nube pueden reconocer inglés y español en una misma reunión."))
                        .font(.caption).foregroundStyle(.secondary)
                }

                Text(copy("Automatic uses a connected cloud provider when one is available, otherwise Apple Speech on this Mac. On this Mac keeps new transcription here.", "Automático usa un proveedor en la nube conectado cuando hay uno disponible; si no, Apple Speech en este Mac. En este Mac mantiene aquí las nuevas transcripciones."))
                    .font(.caption).foregroundStyle(.secondary)

                Toggle(copy("Review notes before saving them",
                            "Revisar las notas antes de guardarlas"),
                       isOn: $durablePipelineEnabled)
                    .onChange(of: durablePipelineEnabled) { _, value in
                        UserDefaults.standard.set(value, forKey: ImbaDurablePipelineFlag.defaultsKey)
                    }
                Text(copy("Keeps the transcript if the summary fails, and waits for your review before saving the note.",
                          "Conserva la transcripción si falla el resumen y espera tu revisión antes de guardar la nota."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            localSpeechSection
            Section {
                Button(cloudExpanded ? copy("Hide cloud accounts", "Ocultar cuentas en la nube") : copy("Connect optional cloud transcription", "Conectar transcripción opcional en la nube")) {
                    cloudExpanded.toggle()
                }
                // Outside the collapsed block on purpose: the first Keychain
                // answer is what decides whether that block opens, so the wait
                // has to be visible before it does.
                if awaitingKeychain {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(copy("Waiting for Keychain access…", "Esperando el acceso al Llavero…"))
                    }
                    Text(copy("macOS may be asking you to allow Imba-Context to use your saved key. Answer that dialog to continue; Imba-Context stays usable meanwhile.",
                              "macOS puede estar pidiéndote permiso para que Imba-Context use tu clave guardada. Responde ese diálogo para continuar; mientras tanto puedes seguir usando Imba-Context."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if cloudExpanded {

            Section("ElevenLabs") {
                setupInstructions(provider: "ElevenLabs", signup: "https://elevenlabs.io/app/speech-to-text",
                                  guide: "https://elevenlabs.io/docs/api-reference/speech-to-text/convert",
                                  detail: copy("Create an API key with Speech to Text permission, copy the secret key, then return here.", "Crea una clave API con permiso de Speech to Text, copia la clave secreta y vuelve aquí."))
                HStack {
                    SecureField(copy("ElevenLabs API key", "Clave API de ElevenLabs"), text: $elevenLabsKey)
                    Button(copy("Paste", "Pegar")) { pasteKey(into: $elevenLabsKey) }
                    Button(elevenLabsKeyStored ? copy("Replace & test", "Reemplazar y probar") : copy("Save & test", "Guardar y probar")) { saveElevenLabsKey() }
                        .disabled(elevenLabsKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if elevenLabsKeyStored {
                        Button(copy("Remove", "Eliminar"), role: .destructive) {
                            Task { @MainActor in
                                guard await removeKey(target: .elevenlabs) else { return }
                                credentialRefreshID = nil
                                elevenLabsKeyStored = false
                                elevenLabsVerified = false
                            }
                        }
                    }
                }.disabled(checkingTarget != nil)
                if elevenLabsKeyStored {
                    Button(copy("Test saved ElevenLabs key", "Probar la clave guardada de ElevenLabs")) { checkKey(target: .elevenlabs) }
                        .disabled(checkingTarget != nil)
                }
                Toggle(copy("Allow meeting audio to be uploaded to ElevenLabs", "Permitir que el audio de las reuniones se envíe a ElevenLabs"), isOn: Binding(
                    get: { elevenLabsAudioEnabled },
                    set: { enabled in
                        if enabled { cloudConfirmation = .elevenLabsAudio }
                        else { revokeElevenLabsConsent() }
                    }))
                setupStatus(elevenLabsVerified && elevenLabsAudioEnabled,
                            ready: copy("ElevenLabs key checked and audio processing allowed.", "Clave de ElevenLabs verificada y procesamiento de audio permitido."),
                            pending: !elevenLabsVerified ? copy("Test your key to finish connection setup.", "Prueba tu clave para terminar de conectar.") : copy("Allow audio processing to finish setup.", "Permite el procesamiento de audio para terminar la configuración."))
            }

            Section("Deepgram") {
                setupInstructions(provider: "Deepgram", signup: "https://console.deepgram.com/",
                                  guide: "https://developers.deepgram.com/docs/create-additional-api-keys",
                                  detail: copy("Sign up, open API Keys in your project, and create a key named Imba-Context with transcription access. Copy the secret key when it is shown, then return here.", "Regístrate, abre API Keys en tu proyecto y crea una clave llamada Imba-Context con acceso a transcripción. Copia la clave secreta cuando se muestre y vuelve aquí."))
                HStack {
                    SecureField(copy("Deepgram API key", "Clave API de Deepgram"), text: $deepgramKey)
                    Button(copy("Paste", "Pegar")) { pasteKey(into: $deepgramKey) }
                    Button(deepgramKeyStored ? copy("Replace & test", "Reemplazar y probar") : copy("Save & test", "Guardar y probar")) { saveDeepgramKey() }
                        .disabled(deepgramKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if deepgramKeyStored {
                        Button(copy("Remove", "Eliminar"), role: .destructive) {
                            Task { @MainActor in
                                guard await removeKey(target: .deepgram) else { return }
                                // Outrank any refresh still in flight, or its
                                // older answer would mark the key stored again.
                                credentialRefreshID = nil
                                deepgramKeyStored = false
                                deepgramVerified = false
                            }
                        }
                    }
                }.disabled(checkingTarget != nil)
                if deepgramKeyStored {
                    Button(copy("Test saved Deepgram key", "Probar la clave guardada de Deepgram")) { checkKey(target: .deepgram) }
                        .disabled(checkingTarget != nil)
                }
                Toggle(copy("Allow meeting audio to be uploaded to Deepgram", "Permitir que el audio de las reuniones se envíe a Deepgram"), isOn: Binding(
                    get: { cloudAudioEnabled },
                    set: { enabled in
                        if enabled { cloudConfirmation = .deepgramAudio }
                        else { revokeAudioConsent() }
                    }))
                Text(copy("Audio is sent only for transcription. Speaker 1, Speaker 2, and similar labels distinguish voices; they do not identify people by name. Model improvement is opted out.", "El audio se envía solo para transcribir. Las etiquetas como Speaker 1 y Speaker 2 distinguen voces; no identifican a las personas por nombre. La mejora de modelos está desactivada."))
                    .font(.caption).foregroundStyle(.secondary)

                setupStatus(deepgramVerified && cloudAudioEnabled,
                            ready: copy("Deepgram key checked and audio processing allowed.", "Clave de Deepgram verificada y procesamiento de audio permitido."),
                            pending: !deepgramVerified ? copy("Test your key to finish connection setup.", "Prueba tu clave para terminar de conectar.") : copy("Allow audio processing to finish setup.", "Permite el procesamiento de audio para terminar la configuración."))

            }

            Section("Speechmatics") {
                setupInstructions(provider: "Speechmatics", signup: "https://portal.speechmatics.com/",
                                  guide: "https://docs.speechmatics.com/get-started/authentication",
                                  detail: copy("Sign up, open API Keys, and create a key for Imba-Context. Copy it, then return here. In your portal settings, turn Model Training off before enabling transcription.", "Regístrate, abre API Keys y crea una clave para Imba-Context. Cópiala y vuelve aquí. En los ajustes de tu portal, desactiva Model Training antes de activar la transcripción."))
                HStack {
                    SecureField(copy("Speechmatics API key", "Clave API de Speechmatics"), text: $speechmaticsKey)
                    Button(copy("Paste", "Pegar")) { pasteKey(into: $speechmaticsKey) }
                    Button(speechmaticsKeyStored ? copy("Replace & test", "Reemplazar y probar") : copy("Save & test", "Guardar y probar")) { saveSpeechmaticsKey() }
                        .disabled(speechmaticsKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || speechmaticsRegion?.isSupported != true)
                    if speechmaticsKeyStored {
                        Button(copy("Remove", "Eliminar"), role: .destructive) {
                            Task { @MainActor in
                                beginKeychainWait()
                                let removed = await KeychainStore.deleteAsync(
                                    account: KeychainStore.speechmaticsTranscriptionAccount)
                                endKeychainWait()
                                guard removed else {
                                    keyError = TranscriptionSettingsCopy.keychainRemoveFailed("Speechmatics")
                                    return
                                }
                                for region in SpeechmaticsRegion.allCases {
                                    CloudCredentialValidation.invalidate(target: .speechmatics(region))
                                }
                                credentialRefreshID = nil
                                speechmaticsKeyStored = false
                                speechmaticsVerified = false
                            }
                        }
                    }
                }.disabled(checkingTarget != nil)
                if speechmaticsKeyStored {
                    Button(copy("Test saved Speechmatics key", "Probar la clave guardada de Speechmatics")) {
                        if let region = speechmaticsRegion { checkKey(target: .speechmatics(region)) }
                    }.disabled(checkingTarget != nil || speechmaticsRegion?.isSupported != true)
                }
                Text(speechmaticsVerified ? copy("Saved key accepted in the selected Speechmatics region.", "Speechmatics aceptó la clave guardada en la región seleccionada.") : copy("Choose a region below, then save and test your key.", "Elige una región abajo y luego guarda y prueba tu clave."))
                    .font(.caption).foregroundStyle(speechmaticsVerified ? .green : .secondary)

                Text(copy("Choose where Speechmatics processes your audio. Keep the same region for existing jobs.", "Elige dónde procesa Speechmatics tu audio. Mantén la misma región para los trabajos existentes."))
                    .font(.caption).foregroundStyle(.secondary)
                Picker(copy("Processing region", "Región de procesamiento"), selection: $speechmaticsRegion) {
                    Text(copy("Select a region", "Selecciona una región")).tag(SpeechmaticsRegion?.none)
                    ForEach(SpeechmaticsRegion.supportedRegions) { region in
                        Text(region.displayName).tag(Optional(region))
                    }
                }
                .onChange(of: speechmaticsRegion) { _, value in
                    if value != AppPreferences.speechmaticsRegion { revokeSpeechmaticsConsent() }
                    AppPreferences.speechmaticsRegion = value
                    Task { @MainActor in await refreshCredentialChecks() }
                }
                .disabled(checkingTarget != nil)

                Toggle(copy("I confirmed Model Training is off in Speechmatics", "Confirmo que Model Training está desactivado en Speechmatics"), isOn: $speechmaticsTrainingOff)
                    .onChange(of: speechmaticsTrainingOff) { _, value in
                        AppPreferences.speechmaticsModelTrainingConfirmedOff = value
                        if !value { revokeSpeechmaticsConsent() }
                    }

                Toggle(copy("Allow meeting audio to be uploaded to Speechmatics", "Permitir que el audio de las reuniones se envíe a Speechmatics"), isOn: Binding(
                    get: { speechmaticsAudioEnabled },
                    set: { enabled in
                        if enabled { cloudConfirmation = .speechmaticsAudio }
                        else { revokeSpeechmaticsConsent() }
                    }))
                    .disabled(speechmaticsRegion?.isSupported != true || !speechmaticsTrainingOff)
                Text(copy("Works on its own, or as the backup in Automatic mode. Multilingual transcription with anonymous speaker labels. Audio and job data may remain in your selected region for up to 7 days.", "Funciona por sí solo o como respaldo en el modo Automático. Transcripción multilingüe con etiquetas anónimas de hablantes. El audio y los datos del trabajo pueden permanecer en la región elegida hasta 7 días."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                if let checkingTarget {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(copy("Checking \(checkingTarget.name)…", "Verificando \(checkingTarget.name)…"))
                    }
                }
                Text(copy("One provider is enough. Save & test checks the key without uploading audio or creating a paid job.", "Basta con un proveedor. Guardar y probar verifica la clave sin subir audio ni crear un trabajo pagado."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section(copy("Monthly spending limit", "Límite mensual de gasto")) {
                HStack {
                    Text(copy("Limit", "Límite"))
                    Spacer()
                    TextField("USD", value: $monthlyLimit, format: .number.precision(.fractionLength(0...2)))
                        .frame(width: 80).multilineTextAlignment(.trailing)
                        .onChange(of: monthlyLimit) { _, value in
                            if value.isFinite, value >= 1 { AppPreferences.deepgramMonthlyLimitUSD = value }
                        }
                    Text("USD").font(.caption).foregroundStyle(.secondary)
                }
                Text(copy("Shared by Deepgram and Speechmatics. It is an estimate, not your provider balance: prices and credits depend on your own account.", "Compartido por Deepgram y Speechmatics. Es una estimación, no el saldo de tu proveedor: los precios y los créditos dependen de tu propia cuenta."))
                    .font(.caption).foregroundStyle(.secondary)

                Link(copy("Deepgram pricing", "Precios de Deepgram"), destination: URL(string: "https://deepgram.com/pricing")!)
                Link(copy("Speechmatics pricing", "Precios de Speechmatics"), destination: URL(string: "https://www.speechmatics.com/pricing")!)
                Text(copy("Your keys are stored in the macOS Keychain. Imba-Context includes no keys or credits of its own.", "Tus claves se guardan en el Llavero de macOS. Imba-Context no incluye claves ni créditos propios."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            }

            Section(copy("Summaries", "Resúmenes")) {
                Text(copy("Summaries, decisions and follow-ups are written only when you turn on both AI features and cloud transcript processing under Transcription & AI → AI. Until then no transcript reaches an AI provider.", "Los resúmenes, las decisiones y los seguimientos se escriben solo cuando activas las funciones de IA y el procesamiento de transcripciones en la nube en Transcripción e IA → IA. Hasta entonces ninguna transcripción llega a un proveedor de IA."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .alert(copy("API key setup", "Configuración de la clave API"), isPresented: Binding(get: { keyError != nil }, set: { if !$0 { keyError = nil } })) {
            Button(copy("OK", "OK")) { keyError = nil }
        } message: { Text(keyError ?? "") }
        .onAppear {
            refreshSpeechReadiness()
            Task { @MainActor in
                await refreshCredentialChecks()
                cloudExpanded = elevenLabsKeyStored || deepgramKeyStored || speechmaticsKeyStored
                    || engine == .elevenlabs || engine == .deepgram || engine == .speechmatics
            }
        }
        .onDisappear {
            credentialCheckTask?.cancel()
            credentialCheckTask = nil
            credentialCheckID = nil
            credentialRefreshID = nil
            checkingTarget = nil
            endKeychainWait()
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { refreshSpeechReadiness() } }
        .confirmationDialog(copy("Allow cloud audio processing?", "¿Permitir el procesamiento de audio en la nube?"),
                            isPresented: Binding(get: { cloudConfirmation != nil }, set: { if !$0 { cloudConfirmation = nil } }),
                            titleVisibility: .visible) {
            Button(copy("I understand and allow this processing", "Entiendo y permito este procesamiento")) {
                switch cloudConfirmation {
                case .elevenLabsAudio: grantElevenLabsConsent()
                case .deepgramAudio: grantAudioConsent()
                case .speechmaticsAudio: grantSpeechmaticsConsent()
                case nil: break
                }
                cloudConfirmation = nil
            }
            Button(copy("Cancel", "Cancelar"), role: .cancel) { cloudConfirmation = nil }
        } message: {
            Text(confirmationMessage)
        }
    }

    private var localSpeechSection: some View {
        Section(copy("On-device transcription", "Transcripción en este Mac")) {
            Label(speechAuthorized ? copy("Speech permission granted", "Permiso de voz autorizado") : copy("Speech permission needed", "Falta autorizar el reconocimiento de voz"),
                  systemImage: speechAuthorized ? "checkmark.circle" : "exclamationmark.triangle")
            if !speechAuthorized {
                Button(copy("Enable speech recognition", "Activar reconocimiento de voz")) {
                    Task { @MainActor in
                        _ = await LocalTranscriptionProvider.requestAuthorization()
                        refreshSpeechReadiness()
                    }
                }
                Button(copy("Open speech privacy settings", "Abrir privacidad de reconocimiento de voz")) {
                    SystemSettingsOpener.openSpeechPrivacy()
                }
            }
            LabeledContent(copy("Local language model", "Modelo de idioma local")) {
                Text(speechLocale ?? copy("Not available for \(speechLanguage)", "No disponible para \(speechLanguage)"))
                    .foregroundStyle(.secondary)
            }
            if speechLocale == nil {
                Text(copy("macOS may offer the language in Keyboard → Dictation. Return here after enabling or downloading it and check again.", "macOS puede ofrecer el idioma en Teclado → Dictado. Vuelve después de activarlo o descargarlo y revisa de nuevo."))
                    .font(.caption).foregroundStyle(.secondary)
                Button(copy("Open Keyboard settings", "Abrir ajustes de Teclado")) { SystemSettingsOpener.openKeyboardSettings() }
            }
            Button(copy("Check again", "Revisar de nuevo")) { refreshSpeechReadiness() }
            Text(copy("Audio stays on this Mac, and the transcript does not identify individual speakers.", "El audio permanece en este Mac y la transcripción no identifica hablantes individuales."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func refreshSpeechReadiness() {
        speechAuthorized = SFSpeechRecognizer.authorizationStatus() == .authorized
        speechLocale = LocalTranscriptionProvider.firstAvailableRecognizer(language: speechLanguage)?.1
    }

    private func setupInstructions(provider: String, signup: String, guide: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Link(copy("Sign up / open \(provider) ↗", "Regístrate / abre \(provider) ↗"), destination: URL(string: signup)!)
                    .buttonStyle(.borderedProminent)
                Link(copy("Key creation guide ↗", "Guía para crear claves ↗"), destination: URL(string: guide)!)
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func setupStatus(_ complete: Bool, ready: String, pending: String) -> some View {
        Label(complete ? ready : pending, systemImage: complete ? "checkmark.circle.fill" : "circle")
            .font(.caption).foregroundStyle(complete ? .green : .secondary)
    }

    private func pasteKey(into field: Binding<String>) {
        // Read the clipboard only in direct response to the user's Paste action.
        guard let value = NSPasteboard.general.string(forType: .string),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            keyError = TranscriptionSettingsCopy.clipboardEmpty
            return
        }
        field.wrappedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func saveElevenLabsKey() {
        checkKey(target: .elevenlabs, replacement: elevenLabsKey)
    }

    private func saveDeepgramKey() {
        checkKey(target: .deepgram, replacement: deepgramKey)
    }

    private func saveSpeechmaticsKey() {
        guard let region = speechmaticsRegion else { return }
        checkKey(target: .speechmatics(region), replacement: speechmaticsKey)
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

    /// Asks the Keychain off the main thread. Two refreshes can be in flight
    /// (a region change during a check, say); only the newest one may write to
    /// the view's state, so answers cannot land out of order.
    private func refreshCredentialChecks() async {
        let refreshID = UUID()
        credentialRefreshID = refreshID
        beginKeychainWait()
        let region = speechmaticsRegion
        // Presence first, and shown as soon as it is known: it needs no secret,
        // so it answers immediately, and the rows must not read "no key stored"
        // while a dialog for the verification read is still up.
        // `cached: false`: Settings is where the user looks to see what is
        // actually stored, including a key they removed in Keychain Access.
        let elevenLabsStored = await KeychainStore.existsAsync(
            account: KeychainStore.elevenLabsTranscriptionAccount, cached: false)
        let deepgramStored = await KeychainStore.existsAsync(
            account: KeychainStore.deepgramTranscriptionAccount, cached: false)
        let speechmaticsStored = await KeychainStore.existsAsync(
            account: KeychainStore.speechmaticsTranscriptionAccount, cached: false)
        guard credentialRefreshID == refreshID else { return }
        elevenLabsKeyStored = elevenLabsStored
        deepgramKeyStored = deepgramStored
        speechmaticsKeyStored = speechmaticsStored

        let elevenLabsIsVerified = await CloudCredentialValidation.savedKeyIsVerified(target: .elevenlabs)
        let deepgramIsVerified = await CloudCredentialValidation.savedKeyIsVerified(target: .deepgram)
        var speechmaticsIsVerified = false
        if let region {
            speechmaticsIsVerified = await CloudCredentialValidation.savedKeyIsVerified(target: .speechmatics(region))
        }
        guard credentialRefreshID == refreshID else { return }
        elevenLabsVerified = elevenLabsIsVerified
        deepgramVerified = deepgramIsVerified
        speechmaticsVerified = speechmaticsIsVerified
        endKeychainWait()
    }

    private func removeKey(target: CloudCredentialTarget) async -> Bool {
        beginKeychainWait()
        let removed = await KeychainStore.deleteAsync(account: target.account)
        endKeychainWait()
        guard removed else {
            keyError = TranscriptionSettingsCopy.keychainRemoveFailed(target.name)
            return false
        }
        CloudCredentialValidation.invalidate(target: target)
        return true
    }

    private func checkKey(target: CloudCredentialTarget, replacement: String? = nil) {
        guard checkingTarget == nil else { return }
        checkingTarget = target
        keyError = nil
        let checkID = UUID()
        credentialCheckID = checkID
        credentialCheckTask = Task { @MainActor in
            defer {
                if credentialCheckID == checkID {
                    checkingTarget = nil
                    credentialCheckTask = nil
                    credentialCheckID = nil
                    // A `defer` cannot await; the Keychain re-read runs in its
                    // own main-actor task and guards its own staleness.
                    Task { @MainActor in await refreshCredentialChecks() }
                }
            }
            do {
                try await CloudCredentialValidation.checkAndSave(target: target, replacement: replacement)
                try Task.checkCancellation()
                if replacement != nil {
                    switch target {
                    case .elevenlabs: elevenLabsKey = ""; elevenLabsKeyStored = true
                    case .deepgram: deepgramKey = ""; deepgramKeyStored = true
                    case .speechmatics: speechmaticsKey = ""; speechmaticsKeyStored = true
                    }
                }
            } catch {
                guard !Task.isCancelled, credentialCheckID == checkID else { return }
                keyError = error.localizedDescription
            }
        }
    }

    private func grantElevenLabsConsent() {
        AppPreferences.elevenLabsAudioConsent = .grant(
            processor: "ElevenLabs",
            purpose: "prerecorded meeting transcription and speaker diarization (Scribe v2)")
        elevenLabsAudioEnabled = true
    }

    private func revokeElevenLabsConsent() {
        if var consent = AppPreferences.elevenLabsAudioConsent {
            consent.revoke(); AppPreferences.elevenLabsAudioConsent = consent
        }
        elevenLabsAudioEnabled = false
    }

    private func grantAudioConsent() {
        AppPreferences.cloudAudioConsent = .grant(processor: "Deepgram",
                                                  purpose: "prerecorded meeting transcription and diarization")
        cloudAudioEnabled = true
    }

    private func revokeAudioConsent() {
        if var consent = AppPreferences.cloudAudioConsent { consent.revoke(); AppPreferences.cloudAudioConsent = consent }
        cloudAudioEnabled = false
    }

    private func grantSpeechmaticsConsent() {
        guard let region = speechmaticsRegion, speechmaticsTrainingOff else { return }
        AppPreferences.speechmaticsAudioConsent = .grant(
            processor: region.consentProcessor,
            purpose: "prerecorded meeting transcription and speaker diarization; provider retention up to 7 days")
        speechmaticsAudioEnabled = true
    }

    private func revokeSpeechmaticsConsent() {
        if var consent = AppPreferences.speechmaticsAudioConsent {
            consent.revoke(); AppPreferences.speechmaticsAudioConsent = consent
        }
        speechmaticsAudioEnabled = false
    }

    private var confirmationMessage: String {
        switch cloudConfirmation {
        case .elevenLabsAudio:
            TranscriptionSettingsCopy.elevenLabsAudioConfirmation
        case .deepgramAudio:
            TranscriptionSettingsCopy.deepgramAudioConfirmation
        case .speechmaticsAudio:
            TranscriptionSettingsCopy.speechmaticsAudioConfirmation
        case nil:
            ""
        }
    }
}
