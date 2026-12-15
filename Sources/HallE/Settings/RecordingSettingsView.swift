import SwiftUI
import AVFoundation
import Speech

/// Copy this pane builds in code rather than writing into the view body: the
/// permission status column and the rename result. Kept at file scope so a
/// test can read it without a window.
enum RecordingSettingsCopy {
    static func permissionStatus(granted: Bool) -> String {
        granted ? PublicUICopy.text("Granted", "Concedido")
                : PublicUICopy.text("Not granted", "No concedido")
    }

    static func renameResult(count: Int) -> String {
        count == 0 ? PublicUICopy.text("Nothing to rename", "Nada que renombrar")
                   : PublicUICopy.text("Renamed \(count)", "Se renombraron \(count)")
    }
}

struct RecordingSettingsView: View {
    @State private var micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var speechStatus = SFSpeechRecognizer.authorizationStatus()
    @State private var autoRecordCalendar = AppPreferences.autoRecordCalendarMeetings
    @State private var includeMacAudio = AppPreferences.includeMacAudioOnCalendarAutoRecord
    @State private var detectSilence = AppPreferences.silenceDetectionEnabled
    @State private var silenceSeconds = AppPreferences.recordingSilenceSeconds
    @State private var retitling = false
    @State private var retitleResult: String?

    private func copy(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        Form {
            Section(copy("Permissions", "Permisos")) {
                permissionRow(copy("Microphone", "Micrófono"), ok: micStatus == .authorized,
                              detail: statusText(micStatus.rawValue == AVAuthorizationStatus.authorized.rawValue))
                Button(copy("Request microphone access", "Solicitar acceso al micrófono")) {
                    Task { _ = await RecordingService.shared.requestMicAccess()
                        micStatus = AVCaptureDevice.authorizationStatus(for: .audio) }
                }
                .disabled(micStatus == .authorized)
            }

            Section(copy("How recording works", "Cómo funciona la grabación")) {
                Toggle(copy("Automatically record when I join a meeting from Imba Context", "Grabar automáticamente cuando me una a una reunión desde Imba Context"), isOn: $autoRecordCalendar)
                    .onChange(of: autoRecordCalendar) { _, value in
                        AppPreferences.autoRecordCalendarMeetings = value
                    }
                if #available(macOS 14.2, *), DistributionCapabilities.supportsSystemAudioCapture, autoRecordCalendar {
                    Toggle(isOn: $includeMacAudio) {
                        Text(copy("Include all Mac audio when I join", "Incluir todo el audio del Mac al unirme"))
                        Text(copy("Records everything playing through headphones or speakers, including other apps, along with your microphone.",
                                  "Graba tu micrófono y todo lo que escuches por audífonos o parlantes, incluidas otras apps."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .onChange(of: includeMacAudio) { _, value in
                        AppPreferences.includeMacAudioOnCalendarAutoRecord = value
                    }
                }
                // docs/invariants/RECORDING_CONTINUITY.md: the silence reminder
                // below is the only automatic stop, and its delay is configurable.
                Text(copy("Recordings never stop at the scheduled calendar end or when a call tab closes. They only stop automatically when the silence reminder below asks “Are you still in the meeting?” and gets no answer within 20 seconds.",
                          "La grabación nunca se detiene por el horario del calendario ni al cerrar la pestaña de la llamada. Solo se detiene automáticamente cuando el aviso de silencio de abajo pregunta «¿Sigues en reunión?» y no respondes en 20 segundos."))
                    .font(.caption).foregroundStyle(.secondary)
                Text(copy("Recordings are saved in \(AppPaths.recordingsDir.path).", "Las grabaciones se guardan en \(AppPaths.recordingsDir.path)."))
                    .font(.caption).foregroundStyle(.secondary)
                Text(copy("Only Imba Context’s Join button triggers automatic recording. Calendar events without a meeting link, and meetings opened outside Imba Context, are not recorded automatically. Enable this only when recording is permitted and participants are informed.", "Solo el botón Unirse de Imba Context activa la grabación automática. Los eventos del calendario sin enlace de reunión, y las reuniones abiertas fuera de Imba Context, no se graban automáticamente. Actívalo solo cuando grabar esté permitido y los participantes estén informados."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section(copy("Silence reminder", "Aviso de silencio")) {
                Toggle(copy("Ask to stop when no voice is detected", "Preguntar si detener cuando no se detecta voz"), isOn: $detectSilence)
                    .onChange(of: detectSilence) { _, value in AppPreferences.silenceDetectionEnabled = value }
                Stepper(copy("Ask after \(Int(silenceSeconds)) seconds without voice", "Preguntar tras \(Int(silenceSeconds)) segundos sin voz"), value: $silenceSeconds, in: 5...300, step: 5)
                    .onChange(of: silenceSeconds) { _, value in AppPreferences.recordingSilenceSeconds = value }
                    .disabled(!detectSilence)
                Text(copy("After \(Int(silenceSeconds)) seconds without voice, Imba Context asks “Are you still in the meeting?” and stops automatically if there is no response within 20 seconds. Voice detection runs on this Mac.",
                          "Tras \(Int(silenceSeconds)) segundos sin voz, Imba Context pregunta «¿Sigues en reunión?» y detiene la grabación automáticamente si no respondes en 20 segundos. La detección de voz se ejecuta en este Mac."))
                    .font(.caption).foregroundStyle(.secondary)
                Button(copy("Reset silence defaults", "Restablecer valores de silencio")) {
                    detectSilence = true; silenceSeconds = 20
                }
            }

            Section(copy("Library", "Biblioteca")) {
                Text(copy("Audio is deleted once its transcript is saved and synced. Transcripts and notes are kept.",
                          "El audio se elimina cuando su transcripción se guarda y sincroniza. Las transcripciones y las notas se conservan."))
                    .font(.caption).foregroundStyle(.secondary)
                Button(copy("Open Transcripts Folder", "Abrir carpeta de transcripciones")) {
                    NSWorkspace.shared.open(AppPaths.transcriptsDir)
                }
                HStack {
                    Button(retitling ? copy("Renaming…", "Renombrando…") : copy("Rename existing recordings from their transcripts", "Renombrar las grabaciones existentes según sus transcripciones")) {
                        retitle()
                    }
                    .disabled(retitling)
                    if let retitleResult {
                        Text(retitleResult).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(copy("Renaming sends each transcript to your AI provider.", "Renombrar envía cada transcripción a tu proveedor de IA."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            // Call detection has its own pane next door; this says only what
            // recording captures, and never repeats that pane's controls.
            Section(PublicUICopy.text("What gets captured", "Qué se graba")) {
                if DistributionCapabilities.isMacAppStore {
                    Text(PublicUICopy.text("Microphone only in this edition. App audio and call detection are not available.",
                                           "Solo micrófono en esta edición. El audio de apps y la detección de llamadas no están disponibles."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(PublicUICopy.text("On macOS 14.2 or later, choose Mac audio and microphone to record both sides of a call, even with headphones. You can also select one app or just your microphone.",
                                           "En macOS 14.2 o posterior, elige audio del Mac y micrófono para grabar ambos lados de una llamada, incluso con audífonos. También puedes elegir una app o solo tu micrófono."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func retitle() {
        retitling = true
        retitleResult = nil
        Task { @MainActor in
            let count = await RecordingLibrary.retitleTranscribedRecordings()
            retitling = false
            retitleResult = RecordingSettingsCopy.renameResult(count: count)
        }
    }

    private func permissionRow(_ name: String, ok: Bool, detail: String) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange)
            Text(name)
            Spacer()
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
    private func statusText(_ ok: Bool) -> String { RecordingSettingsCopy.permissionStatus(granted: ok) }
}
