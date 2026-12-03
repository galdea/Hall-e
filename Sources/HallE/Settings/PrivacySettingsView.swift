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
                dataRow(copy("Calendar cache, projects & briefs", "Caché de calendario, proyectos y resúmenes"),
                        AppPaths.databaseFile.path)
                if DistributionCapabilities.supportsChromeNativeMessaging {
                    dataRow(copy("Browser call signals", "Señales de llamadas del navegador"),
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
                Label(copy("Recordings and transcripts stay here until you grant each cloud consent",
                           "Las grabaciones y transcripciones se quedan aquí hasta que des cada permiso de nube"),
                      systemImage: "lock.fill")
                Label(copy("A paired device receives meeting titles, projects, links and times — never audio",
                           "Un dispositivo vinculado recibe títulos, proyectos, enlaces y horas de reuniones, nunca audio"),
                      systemImage: "iphone")
                // The account pane offers to share this calendar and its
                // transcripts across devices; said from the other side, that
                // is data leaving this Mac, so it belongs here too.
                let connected = accountModel.account != nil
                ForEach(SettingsSection.accountDisclosure(hasAccount: connected), id: \.self) { line in
                    Label(line, systemImage: connected ? "icloud" : "icloud.slash")
                }
                Label(copy("Deepgram, Speechmatics and AI each ask separately",
                           "Deepgram, Speechmatics y la IA preguntan por separado"), systemImage: "checkmark.shield")
                Label(copy("Hall-e reads your Mac calendars. Creating a Google event sends its details and guests to Google with the organizer’s permission.",
                           "Hall-e lee tus calendarios del Mac. Al crear un evento de Google, envía los detalles y los invitados a Google con el permiso del organizador."),
                      systemImage: "calendar")
                if DistributionCapabilities.supportsChromeNativeMessaging {
                    Label(copy("Browser call signals stay here and carry no audio",
                               "Las señales de llamadas se quedan aquí y no llevan audio"),
                          systemImage: "network.badge.shield.half.filled")
                }
                if DistributionCapabilities.supportsCodexHomeImport {
                    Label(copy("Codex indexing reads only linked project folders",
                               "La indexación de Codex solo lee las carpetas de proyecto vinculadas"),
                          systemImage: "terminal")
                }
                Label(copy("ChatGPT and WhatsApp data arrives only in files you pick",
                           "Los datos de ChatGPT y WhatsApp solo llegan en archivos que tú eliges"),
                      systemImage: "square.and.arrow.down")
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
                Button(copy("Clear calendar cache", "Borrar la caché del calendario"), role: .destructive) {
                    confirmClear = true
                }
                .confirmationDialog(copy("Clear cached events? Accounts and settings are kept; the next sync refetches them.",
                                         "¿Borrar los eventos en caché? Las cuentas y los ajustes se conservan; la próxima sincronización los vuelve a traer."),
                                    isPresented: $confirmClear, titleVisibility: .visible) {
                    Button(copy("Clear cache", "Borrar caché"), role: .destructive) { clearCache() }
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
