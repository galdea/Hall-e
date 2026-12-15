import SwiftUI
import AppKit

@MainActor
struct PrivacySettingsView: View {
    @State private var appState = AppState.shared
    @State private var accountModel = AccountAgendaModel.shared
    @State private var confirmClear = false
    @State private var screenRecordingConsent = ScreenRecordingConsent.isGranted

    private func copy(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        Form {
            Section(copy("Where your data lives", "Dónde están tus datos")) {
                dataRow(copy("My notes", "Mis notas"), MeetingNotesStore().directory.path)
                dataRow(copy("Recordings", "Grabaciones"), AppPaths.recordingsDir.path)
                dataRow(copy("Calendar, projects and briefs", "Calendario, proyectos y resúmenes"),
                        AppPaths.databaseFile.path)
                if DistributionCapabilities.supportsChromeNativeMessaging {
                    dataRow(copy("Browser calls", "Llamadas del navegador"),
                            AppPaths.callMessageQueueDirectory.path)
                }
                // Only listed once it exists: an optional destination, not a requirement.
                if let exported = ObsidianVaultConfig.load()?.rootURL.path {
                    dataRow(copy("Notes also sent to Obsidian", "Notas enviadas también a Obsidian"), exported)
                }
                dataRow(copy("Tokens & API keys", "Tokens y claves de API"),
                        copy("macOS Keychain only", "Solo el llavero de macOS"))
            }

            Section(copy("What leaves this Mac", "Qué sale de este Mac")) {
                Text(copy("Recordings and transcripts stay here until you allow each cloud provider",
                          "Las grabaciones y transcripciones se quedan aquí hasta que autorices cada proveedor en la nube"))
                Text(copy("A paired device receives meeting titles, projects, links and times — never audio",
                          "Un dispositivo vinculado recibe títulos, proyectos, enlaces y horas de reuniones, nunca audio"))
                // The account pane offers to share this calendar and its
                // transcripts across devices; said from the other side, that
                // is data leaving this Mac, so it belongs here too.
                ForEach(SettingsSection.accountDisclosure(hasAccount: accountModel.account != nil), id: \.self) { line in
                    Text(line)
                }
                Text(copy("Deepgram, Speechmatics and AI each ask separately",
                          "Deepgram, Speechmatics y la IA preguntan por separado"))
                Text(copy("Imba-Context reads your Mac calendars. Creating a Google event sends its details and guests to Google with the organizer’s permission.",
                          "Imba-Context lee tus calendarios del Mac. Al crear un evento de Google, envía los detalles y los invitados a Google con el permiso del organizador."))
                if DistributionCapabilities.supportsChromeNativeMessaging {
                    Text(copy("Detected browser calls stay on this Mac and carry no audio",
                              "Las llamadas detectadas en el navegador se quedan en este Mac y no llevan audio"))
                }
                if DistributionCapabilities.supportsCodexHomeImport {
                    // `CodexSessionImporter.load` enumerates every session under
                    // ~/.codex and discards the ones whose `cwd` is outside the
                    // linked folder, so "reads" and "keeps" are not the same set.
                    Text(copy("Imba-Context reads the Codex sessions on this Mac and keeps only the ones from the project folders you link",
                              "Imba-Context lee las sesiones de Codex de este Mac y conserva solo las de las carpetas de proyecto que vinculas"))
                }
                Text(copy("ChatGPT and WhatsApp exports arrive only in files you pick; linking a WhatsApp Web chat in a project is opt-in, reads only the linked visible session, uses scoped searches in mixed DMs, and stores work facts only — never raw chats, attachments, or private logs",
                          "Las exportaciones de ChatGPT y WhatsApp solo llegan en archivos que tú eliges; vincular un chat de WhatsApp Web en un proyecto es opcional, lee solo la sesión visible vinculada, usa búsquedas acotadas en chats directos mixtos y guarda solo hechos de trabajo — nunca chats completos, adjuntos ni registros privados"))
            }

            Section(copy("Data controls", "Controles de datos")) {
                // ADR 0011 D7: the one-time screen-recording confirmation is
                // revocable, and this is where it is taken back. Hidden in the
                // Mac App Store build, where the feature does not exist (D2).
                if DistributionCapabilities.supportsScreenRecording {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(ScreenRecordingConsent.settingsTitle)
                            Spacer()
                            if screenRecordingConsent {
                                Button(ScreenRecordingConsent.settingsAskAgain) {
                                    ScreenRecordingConsent.isGranted = false
                                    screenRecordingConsent = false
                                }
                            }
                        }
                        Text(ScreenRecordingConsent.settingsHelp(granted: screenRecordingConsent))
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button(copy("Show data folder in Finder", "Mostrar la carpeta de datos en Finder")) {
                    NSWorkspace.shared.open(AppPaths.appSupport)
                }
                Button(copy("Reset calendar data", "Restablecer los datos del calendario"), role: .destructive) {
                    confirmClear = true
                }
                .confirmationDialog(copy("Delete the calendar events saved on this Mac? Your accounts and settings are kept, and the next sync brings the events back.",
                                         "¿Eliminar los eventos de calendario guardados en este Mac? Tus cuentas y ajustes se conservan, y la próxima sincronización vuelve a traer los eventos."),
                                    isPresented: $confirmClear, titleVisibility: .visible) {
                    Button(copy("Delete events", "Eliminar eventos"), role: .destructive) { clearCache() }
                }
            }
        }
        .formStyle(.grouped)
        // The confirmation is answered in the popover, mid-meeting; this pane
        // outlives that, so it re-reads rather than trusting its first value.
        .onAppear { screenRecordingConsent = ScreenRecordingConsent.isGranted }
    }

    private func dataRow(_ label: String, _ path: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
            Text(path).font(.caption).foregroundStyle(.secondary).truncationMode(.middle).lineLimit(1)
        }
    }

    private func clearCache() {
        Task {
            try? await AppDatabase.shared.dbQueue.write { db in
                try CalendarEvent.deleteAll(db)
                try UnifiedEvent.deleteAll(db)
                try NotificationRecord.deleteAll(db)
            }
        }
    }
}
