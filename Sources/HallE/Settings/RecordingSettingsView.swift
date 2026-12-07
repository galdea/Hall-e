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
    @State private var stopAtScheduledEnd = AppPreferences.stopRecordingAtScheduledEnd
    @State private var detectSilence = AppPreferences.silenceDetectionEnabled
    @State private var autoStopSilence = AppPreferences.silenceAutoStopEnabled
    @State private var silenceSeconds = AppPreferences.recordingSilenceSeconds
    @State private var confirmationSeconds = AppPreferences.recordingConfirmationSeconds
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
                Toggle(copy("Automatically record when I join a meeting from Hall-e", "Grabar automáticamente cuando me una a una reunión desde Hall-e"), isOn: $autoRecordCalendar)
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
                Toggle(copy("Stop at the scheduled meeting end, after asking me", "Detener al final programado de la reunión después de preguntarme"), isOn: $stopAtScheduledEnd)
                    .onChange(of: stopAtScheduledEnd) { _, value in
                        AppPreferences.stopRecordingAtScheduledEnd = value
                    }
                Label(copy("A red menu-bar icon shows while recording", "Un ícono rojo en la barra de menús aparece mientras grabas"), systemImage: "record.circle")
                Label(copy("Audio is saved locally, outside your vault", "El audio se guarda en este Mac, fuera de tu almacén"), systemImage: "internaldrive")
                Label(copy("Manual recordings show a consent reminder", "Las grabaciones manuales muestran un recordatorio de consentimiento"), systemImage: "exclamationmark.bubble")
                Label(copy("Completed meetings show playback and transcript controls in the calendar", "Las reuniones terminadas muestran controles de reproducción y transcripción en el calendario"), systemImage: "play.circle")
                Label(copy("When enabled, Hall-e asks at the scheduled end whether to record for five more minutes.", "Si lo activas, Hall-e te pregunta al final programado si quieres grabar cinco minutos más."), systemImage: "calendar.badge.clock")
                Text(copy("Recordings live in \(AppPaths.recordingsDir.path) and are linked to the meeting note via its recording_path.", "Las grabaciones están en \(AppPaths.recordingsDir.path) y se vinculan a la nota de la reunión mediante su recording_path."))
                    .font(.caption).foregroundStyle(.secondary)
                Text(copy("Only Hall-e’s Join button triggers automatic recording. Calendar events without a meeting link, and meetings opened outside Hall-e, are not recorded automatically. Enable this only when recording is permitted and participants are informed.", "Solo el botón Unirse de Hall-e activa la grabación automática. Los eventos del calendario sin enlace de reunión, y las reuniones abiertas fuera de Hall-e, no se graban automáticamente. Actívalo solo cuando grabar esté permitido y los participantes estén informados."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section(copy("Silence and automatic stop", "Silencio y detención automática")) {
                Toggle(copy("Ask to stop when no voice is detected", "Preguntar si detener cuando no se detecta voz"), isOn: $detectSilence)
                    .onChange(of: detectSilence) { _, value in AppPreferences.silenceDetectionEnabled = value }
                Stepper(copy("Ask after \(Int(silenceSeconds)) seconds without voice", "Preguntar tras \(Int(silenceSeconds)) segundos sin voz"), value: $silenceSeconds, in: 5...300, step: 5)
                    .onChange(of: silenceSeconds) { _, value in AppPreferences.recordingSilenceSeconds = value }
                    .disabled(!detectSilence)
                Toggle(copy("Stop automatically if I do not respond", "Detener automáticamente si no respondo"), isOn: $autoStopSilence)
                    .onChange(of: autoStopSilence) { _, value in AppPreferences.silenceAutoStopEnabled = value }
                    .disabled(!detectSilence)
                Stepper(copy("Allow \(Int(confirmationSeconds)) seconds to respond", "Dar \(Int(confirmationSeconds)) segundos para responder"), value: $confirmationSeconds, in: 5...120, step: 5)
                    .onChange(of: confirmationSeconds) { _, value in AppPreferences.recordingConfirmationSeconds = value }
                    .disabled(!detectSilence || !autoStopSilence)
                Text(copy("Speech resuming cancels the countdown. Keep recording dismisses the prompt until speech resumes and another quiet period occurs. Voice detection runs on this Mac. If voice analysis is unavailable, fresh audio levels detect silence; missing audio never counts as silence.", "Si la voz vuelve, la cuenta regresiva se cancela. Seguir grabando descarta el aviso hasta que la voz vuelva y ocurra otro periodo de silencio. La detección de voz se ejecuta en este Mac. Si el análisis de voz no está disponible, los niveles de audio recientes detectan el silencio; la falta de audio nunca cuenta como silencio."))
                    .font(.caption).foregroundStyle(.secondary)
                Button(copy("Reset silence defaults", "Restablecer valores de silencio")) {
                    detectSilence = true; autoStopSilence = true; silenceSeconds = 20; confirmationSeconds = 20
                }
            }

            Section(copy("Library", "Biblioteca")) {
                Label(copy("Audio is automatically removed once your transcript is saved and synced — transcripts and notes are kept permanently",
                           "El audio se elimina automáticamente al guardarse y sincronizarse la transcripción — tus transcripciones y notas se conservan permanentemente"),
                      systemImage: "checkmark.shield")
                Label(copy("Ready-to-open .md transcripts are automatically saved in \(AppPaths.transcriptsDir.path)",
                           "Los archivos .md listos para abrir se guardan automáticamente en \(AppPaths.transcriptsDir.path)"),
                      systemImage: "doc.text")
                Button(copy("Open Transcripts Folder", "Abrir carpeta de transcripciones")) {
                    NSWorkspace.shared.open(AppPaths.transcriptsDir)
                }
                Label(copy("Each recording is filed under its project, e.g. Recordings/Accurate",
                           "Cada grabación se archiva en su proyecto, p. ej. Recordings/Accurate"),
                      systemImage: "folder")
                Label(copy("New recordings are named after their transcript and participants",
                           "Las grabaciones nuevas se nombran según su transcripción y participantes"),
                      systemImage: "text.badge.checkmark")
                HStack {
                    Button(retitling ? copy("Renaming…", "Renombrando…") : copy("Rename existing recordings from their transcripts", "Renombrar las grabaciones existentes según sus transcripciones")) {
                        retitle()
                    }
                    .disabled(retitling)
                    if let retitleResult {
                        Text(retitleResult).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(copy("Recordings made before this feature keep their calendar title. Renaming sends each stored transcript to your configured AI provider, so it only runs when you ask for it.", "Las grabaciones hechas antes de esta función conservan su título del calendario. Renombrar envía cada transcripción guardada a tu proveedor de IA configurado, así que solo se ejecuta cuando tú lo pides."))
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
