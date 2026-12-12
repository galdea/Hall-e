import SwiftUI
import AppKit
import AVFoundation
import EventKit
import Speech

/// Two steps only: let Imba-Context hear you, then check this Mac can turn what it
/// hears into words. Calendars, notifications, launch at login and cloud
/// providers are asked for where they are used, or set in Settings.
struct OnboardingView: View {
    @State private var language = AppLanguageStore.shared
    @State private var step = SetupReadiness.restoredStep(AppPreferences.onboardingStep)
    @State private var micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var speechGranted = SFSpeechRecognizer.authorizationStatus() == .authorized
    @State private var meetingLanguage = AppPreferences.transcriptionLanguage
    @State private var engine = AppPreferences.transcriptionEngine
    @State private var localLocale: String?
    @State private var cloud = CloudFallbackPolicy.Availability()
    @State private var deepgramVerified = false
    @State private var speechmaticsVerified = false
    @State private var firstRunSnapshot = FirstRunReadinessSnapshot.evaluate(
        microphoneGranted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
        localNotesWritable: true,
        calendarAuthStatus: EKEventStore.authorizationStatus(for: .event),
        connectedAccountsCount: 0,
        discoveredCLIs: []
    )
    @State private var audioCheck = SetupAudioCheck()
    @State private var requestingPermission = false
    /// One permission/provider snapshot at a time. It asks the Keychain, which
    /// can wait on a macOS dialog, and every activation triggers a refresh.
    @State private var refreshingPermissions = false
    @State private var recorder = RecordingService.shared
    let onClose: (Bool) -> Void

    private func copy(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }
    private var readiness: SetupReadiness {
        .init(microphoneGranted: micGranted, speechGranted: speechGranted,
              localModelAvailable: localLocale != nil, engine: engine, cloud: cloud,
              deepgramVerified: deepgramVerified, speechmaticsVerified: speechmaticsVerified)
    }
    private var stepCount: Int { SetupReadiness.lastStep + 1 }
    private var stepTitles: [String] {
        [copy("Microphone", "Micrófono"), copy("Transcription", "Transcripción")]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 36, height: 36)
                Text("Imba-Context").font(.title3.bold())
                Spacer()
            }.padding(.horizontal, 30).padding(.top, 22)
            HStack(spacing: 8) {
                ForEach(0..<stepCount, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 6) {
                        Capsule().fill(index <= step ? Color.accentColor : Color.secondary.opacity(0.15)).frame(height: 4)
                        Text(stepTitles[index]).font(.caption2).foregroundStyle(index == step ? .primary : .secondary)
                    }
                }
            }.padding(.horizontal, 30).padding(.vertical, 18)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) { stepContent }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 36).padding(.bottom, 24)
            }
            Divider()
            HStack {
                Button(copy("Explore first", "Explorar primero")) { audioCheck.cancel(); onClose(false) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                if step > 0 { Button(copy("Back", "Atrás")) { audioCheck.cancel(); step -= 1 } }
                Button(step == SetupReadiness.lastStep ? copy("Open Imba-Context", "Abrir Imba-Context") : copy("Continue", "Continuar")) {
                    audioCheck.cancel()
                    if step == SetupReadiness.lastStep { onClose(true) } else { step += 1 }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(audioCheck.isRunning || requestingPermission)
            }.padding(22)
        }
        .frame(minWidth: 660, idealWidth: 720, minHeight: 600, idealHeight: 690)
        .environment(\.locale, language.locale)
        .onAppear { Task { @MainActor in await refreshPermissions() } }
        .onChange(of: step) { _, value in
            AppPreferences.onboardingStep = value
            Task { @MainActor in await refreshPermissions() }
        }
        .onChange(of: meetingLanguage) { _, value in
            AppPreferences.transcriptionLanguage = value
            audioCheck.cancel()
            Task { @MainActor in await refreshPermissions() }
        }
        .onChange(of: language.language) { _, _ in Task { @MainActor in await refreshPermissions() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { @MainActor in await refreshPermissions() }
        }
        .onDisappear { audioCheck.cancel() }
    }

    @ViewBuilder private var stepContent: some View {
        switch step {
        case 0:
            header(copy("Let Imba-Context hear you", "Permite que Imba-Context te escuche"), copy("You control when recording starts and stops. Imba-Context shows a red recording indicator while it is listening.", "Tú decides cuándo comienza y termina la grabación. Imba-Context muestra un indicador rojo mientras está escuchando."))
            // The welcome step is gone; the language choice it carried stays
            // here so first run can be read in Spanish on an English Mac.
            Picker(copy("App language", "Idioma de la app"), selection: $language.language) {
                ForEach(AppLanguage.allCases) { Text($0.displayName).tag($0) }
            }.frame(maxWidth: 340)
            statusRow(micGranted, copy("Microphone allowed", "Micrófono autorizado"), copy("Microphone permission needed", "Falta permiso de micrófono"))
            if !micGranted {
                if AVCaptureDevice.authorizationStatus(for: .audio) == .denied || AVCaptureDevice.authorizationStatus(for: .audio) == .restricted {
                    Button(copy("Open microphone settings", "Abrir ajustes del micrófono")) { SystemSettingsOpener.openMicrophonePrivacy() }
                } else {
                    Button(copy("Allow microphone", "Permitir micrófono")) {
                        requestingPermission = true
                        Task { micGranted = await RecordingService.shared.requestMicAccess(); requestingPermission = false }
                    }.buttonStyle(.borderedProminent).disabled(requestingPermission)
                }
            }
            // Recording is the whole app: offer it here rather than making the
            // user finish setup first, and keep onboarding nonblocking when OAuth
            // or Calendar access is not set up yet (`FirstRunReadinessSnapshot`).
            let canRecordDirectly = DebugFixtures.bypassSignIn || AccountAgendaModel.shared.account.map({ !$0.expired }) == true
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    audioCheck.cancel()
                    // The label already says which of the two this is. Starting
                    // a recording now actually starts one, so the signed-out
                    // half must not take that path: it would answer a button
                    // called "Sign in" with "Recording could not start".
                    if canRecordDirectly {
                        WorkspaceNavigation.startRecording()
                    } else {
                        WorkspaceWindowController.shared.show()
                    }
                } label: {
                    Label(canRecordDirectly
                          ? copy("Record now", "Grabar ahora")
                          : copy("Sign in to sync & record", "Inicia sesión para sincronizar y grabar"),
                          systemImage: canRecordDirectly ? "record.circle" : "person.crop.circle")
                }.buttonStyle(.borderedProminent).disabled((canRecordDirectly && !micGranted) || recorder.isRecording)
                Group {
                    if recorder.isRecording {
                        Text(copy("Imba-Context is already recording. Stop it from the menu bar when you’re done.", "Imba-Context ya está grabando. Detenla desde la barra de menús cuando termines."))
                    } else if canRecordDirectly {
                        Text(copy("You can start a recording straight away — setup stays open behind it.", "Puedes empezar a grabar de inmediato: la configuración queda abierta detrás."))
                    }
                }.font(.caption).foregroundStyle(.secondary)
                // Only the failure: being able to write local notes is the
                // default, and a green check for it says nothing.
                if !firstRunSnapshot.requiresOAuthToStartRecording, !firstRunSnapshot.canTakeNotesWithoutAccount {
                    statusRow(false, "",
                              copy("Local notes folder needs write permission", "La carpeta de notas locales necesita permiso de escritura"))
                }
            }
            if #available(macOS 14.2, *), DistributionCapabilities.supportsSystemAudioCapture {
                feature("headphones", copy("Recording a call", "Grabar una llamada"), copy("Mac audio records what plays through your headphones or speakers, including other apps. Your microphone records your voice. To limit what is recorded, select a single app or just the microphone.", "El audio del Mac graba lo que suena por tus audífonos o parlantes, incluidas otras apps. El micrófono graba tu voz. Para limitar la grabación, elige una sola app o solo el micrófono."))
                Text(copy("Tell participants before recording. macOS asks for permission the first time Imba-Context captures Mac audio.", "Avisa a los participantes antes de grabar. macOS pide permiso la primera vez que Imba-Context captura el audio del Mac.")).font(.callout).foregroundStyle(.secondary)
            } else {
                Text(copy("This edition records your microphone. People you hear through headphones may be missing from the recording. Tell participants before recording.", "Esta edición graba tu micrófono. Pueden faltar las voces que oyes por los audífonos. Avisa a los participantes antes de grabar.")).font(.callout).foregroundStyle(.secondary)
            }
        default:
            header(copy("Transcription", "Transcripción"), copy("Cloud transcription can recognize English and Spanish in the same meeting. Apple Speech on this Mac uses one language at a time.", "La transcripción en la nube reconoce inglés y español en una misma reunión. Apple Speech en este Mac usa un idioma a la vez."))
            DisclosureGroup(copy("Advanced: on-device language", "Avanzado: idioma en este dispositivo")) {
                Picker(copy("Apple Speech language", "Idioma de Apple Speech"), selection: $meetingLanguage) {
                    ForEach(TranscriptionLanguagePreference.allCases) { value in
                        Text(value == .auto ? copy("Use my Mac’s language", "Usar el idioma del Mac") : value.displayName).tag(value)
                    }
                }.disabled(audioCheck.isRunning)
            }
            if readiness.usesLocalTranscription {
                statusRow(speechGranted, copy("Speech recognition allowed", "Reconocimiento de voz autorizado"), copy("Allow on-device speech recognition", "Autoriza el reconocimiento de voz local"))
                if !speechGranted {
                    Button(copy("Enable local transcription", "Activar transcripción local")) {
                        if SFSpeechRecognizer.authorizationStatus() == .denied || SFSpeechRecognizer.authorizationStatus() == .restricted {
                            SystemSettingsOpener.openSpeechPrivacy()
                        } else {
                            requestingPermission = true
                            Task { @MainActor in
                                speechGranted = await LocalTranscriptionProvider.requestAuthorization()
                                requestingPermission = false
                                await refreshPermissions()
                            }
                        }
                    }.buttonStyle(.borderedProminent).disabled(requestingPermission)
                }
                if speechGranted {
                    statusRow(localLocale != nil, copy("Language available on this Mac", "Idioma disponible en este Mac"), copy("Language needs attention", "El idioma requiere atención"))
                    if localLocale == nil {
                        Text(copy("Open Keyboard settings, enable Dictation for your meeting language, then return and check again. If your Mac still cannot use it locally, you can connect a cloud provider or keep recording and transcribe later.", "Abre los ajustes de Teclado, activa Dictado para el idioma de tus reuniones y vuelve a revisar. Si tu Mac aún no puede usarlo localmente, conecta un proveedor en la nube o sigue grabando para transcribir después.")).font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button(copy("Open Keyboard settings", "Abrir ajustes de Teclado")) { SystemSettingsOpener.openKeyboardSettings() }
                            Button(copy("Check again", "Volver a revisar")) {
                                Task { @MainActor in await refreshPermissions() }
                            }
                        }
                    }
                }
            } else {
                statusRow(readiness.transcriptionReady, copy("Your existing cloud setup is connected", "Tu configuración de nube está conectada"), copy("Your selected provider needs setup", "Tu proveedor seleccionado necesita configuración"))
            }
            audioTest
            // Settings are behind sign-in, so pointing at them without saying so sends people to a
            // screen they cannot use yet.
            Text(copy("Imba-Context needs your account to sync with your phone. You’ll sign in when Imba-Context opens.",
                      "Imba-Context necesita tu cuenta para sincronizar con el teléfono. Entrarás al abrir Imba-Context."))
                .font(.caption).foregroundStyle(.secondary)
            Button(copy("Manage calendar accounts", "Administrar cuentas de calendario")) {
                SettingsWindowController.shared.show(section: .account)
            }.buttonStyle(.link)
            DisclosureGroup(copy("Optional project connections", "Conexiones opcionales para proyectos")) {
                VStack(alignment: .leading, spacing: 8) {
                    let installed = firstRunSnapshot.discoveredCLIs.filter { ["gh", "claude", "codex", "antigravity"].contains($0) }
                    if installed.isEmpty {
                        Text(copy("No supported clients detected.", "No se detectaron clientes compatibles."))
                    } else {
                        Text(copy("Installed: ", "Instalados: ") + installed.map { id in
                            switch id { case "gh": "GitHub CLI"; case "claude": "Claude Code"; case "antigravity": "Antigravity"; default: "Codex" }
                        }.joined(separator: ", "))
                    }
                    Text(copy("Detection checks installed executables only; it does not verify sign-in or connect an AI client. In a new project you can choose to list GitHub repositories or authorize a connected Google account for Gmail suggestions.",
                              "La detección solo comprueba ejecutables instalados; no verifica sesiones ni conecta clientes de IA. Al crear un proyecto puedes listar repositorios de GitHub o autorizar una cuenta de Google conectada para sugerencias de Gmail."))
                    Text(copy("After signing in, AI setup appears in Account settings when your account service supports it. Setup requires your explicit choice and a client configuration step.",
                              "Después de iniciar sesión, la configuración de IA aparece en los ajustes de Cuenta cuando el servicio de tu cuenta la admite. Requiere tu elección y un paso de configuración en el cliente."))
                    Button(copy("Open account settings", "Abrir ajustes de cuenta")) {
                        SettingsWindowController.shared.show(section: .account)
                    }.buttonStyle(.link)
                    Link(copy("Set up GitHub CLI", "Configurar GitHub CLI"), destination: URL(string: "https://cli.github.com/manual/gh_auth_login")!)
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var audioTest: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(copy("Try it before a meeting", "Pruébalo antes de una reunión")).font(.headline)
            Text(copy("Speak for 8 seconds. The sample stays on this Mac and is deleted after the check.", "Habla durante 8 segundos. La muestra queda en tu Mac y se elimina al terminar la prueba.")).font(.caption).foregroundStyle(.secondary)
            if audioCheck.phase == .recording {
                HStack {
                    Image(systemName: "record.circle.fill").foregroundStyle(.red)
                    Text(copy("Speak now · \(audioCheck.secondsRemaining)s", "Habla ahora · \(audioCheck.secondsRemaining)s"))
                    ProgressView(value: audioCheck.level).frame(maxWidth: 180)
                }.accessibilityLabel(copy("Recording microphone test", "Grabando prueba de micrófono"))
            } else if audioCheck.phase == .transcribing {
                HStack { ProgressView().controlSize(.small); Text(copy("Transcribing on your Mac…", "Transcribiendo en tu Mac…")) }
            } else if audioCheck.phase == .completed {
                statusRow(true, audioCheck.text.isEmpty ? copy("Microphone check passed", "Prueba de micrófono completada") : copy("Recording and local transcription work", "La grabación y transcripción local funcionan"), "")
                if !audioCheck.text.isEmpty { Text(audioCheck.text).font(.callout).textSelection(.enabled) }
            } else if let error = audioCheck.error {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
            if audioCheck.isRunning {
                Button(copy("Cancel check", "Cancelar prueba")) { audioCheck.cancel() }
            } else {
                Button(readiness.usesLocalTranscription && readiness.transcriptionReady ? copy("Test recording & transcription", "Probar grabación y transcripción") : copy("Test microphone", "Probar micrófono")) {
                    audioCheck.start(language: meetingLanguage.sfSpeechCode,
                                     transcribe: readiness.usesLocalTranscription && readiness.transcriptionReady)
                }.disabled(!micGranted || RecordingService.shared.isRecording)
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
    }

    private func header(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 29, weight: .semibold, design: .rounded)).fixedSize(horizontal: false, vertical: true)
            Text(detail).font(.title3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title2).foregroundStyle(Color.accentColor).frame(width: 30).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private func statusRow(_ ready: Bool, _ success: String, _ pending: String) -> some View {
        Label(ready ? success : pending, systemImage: ready ? "checkmark.circle.fill" : "circle.dashed")
            .foregroundStyle(ready ? Color.green : Color.secondary).font(.callout)
    }
    private func refreshPermissions() async {
        // Activation, language changes and the Check again button all ask; one
        // at a time, so they cannot queue behind an unanswered Keychain dialog.
        guard !refreshingPermissions else { return }
        refreshingPermissions = true
        defer { refreshingPermissions = false }
        let snapshot = await SetupReadiness.current(language: meetingLanguage)
        micGranted = snapshot.microphoneGranted
        speechGranted = snapshot.speechGranted
        engine = snapshot.engine
        localLocale = snapshot.speechGranted
            ? LocalTranscriptionProvider.firstAvailableRecognizer(language: meetingLanguage.sfSpeechCode)?.1
            : nil
        cloud = snapshot.cloud
        deepgramVerified = snapshot.deepgramVerified
        speechmaticsVerified = snapshot.speechmaticsVerified
        firstRunSnapshot = await SetupReadiness.currentFirstRunSnapshot(readiness: snapshot)
    }
}
