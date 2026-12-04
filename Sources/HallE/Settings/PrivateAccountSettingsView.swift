import SwiftUI

@MainActor
struct PrivateAccountSettingsView: View {
    @State private var model = AccountAgendaModel.shared
    @State private var showMacCalendars = false
    @State private var linking = false
    @State private var deleting: AccountConnection?
    let navigate: (SettingsSection) -> Void

    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        Form {
            if let account = model.account {
                Section(t("Hall-e account", "Cuenta Hall-e")) {
                    LabeledContent(t("Signed in as", "Sesión iniciada como")) { Text(model.ownerLabel).textSelection(.enabled) }
                    if AppPaths.isStaging { LabeledContent(t("Service", "Servicio")) { Text(account.origin.host ?? "") } }
                    if !model.usesStagingMailbox {
                        Button(t("Link a sign-in method", "Vincular otro método de inicio de sesión")) {
                            linking.toggle()
                            model.resetChallenge()
                        }
                        if linking { AccountSignInControls(linking: true) }
                    }
                    Button(t("Sign out", "Cerrar sesión")) { Task { await model.run { try await model.signOut() } } }
                    if linking && !model.message.isEmpty { Text(model.message).font(.callout).textSelection(.enabled) }
                }
                Section(t("Google calendar accounts", "Cuentas de Google Calendar")) {
                    LinkedGoogleCalendarsView(account: account)
                    if AppState.shared.accounts.contains(where: { $0.email != MacCalendarProvider.accountID }) {
                        Button(t("Choose visible calendars", "Elegir calendarios visibles")) { navigate(.calendars) }
                    }
                }
                Section {
                    Button(t("Devices and shared meetings", "Dispositivos y reuniones compartidas")) { navigate(.devices) }
                }
                AccountAgentTokensSection()
                LegacyLibraryAdoptionSection(model: model)
                MacTranscriptArchiveSection(model: model)
                LegacyNotesFolderSection()
                DisclosureGroup(t("Calendars from Apple Calendar", "Calendarios de Calendario de Apple"), isExpanded: $showMacCalendars) {
                    if showMacCalendars { MacCalendarSettingsSection() }
                }
                AccountsSettingsView()
                if model.features.accountDeletion {
                    Section {
                        Button(t("Delete Hall-e account…", "Eliminar cuenta de Hall-e…"), role: .destructive) { deleting = account }
                    }
                }
            } else {
                AccountSignInView()
            }
        }
        .formStyle(.grouped)
        .sheet(item: $deleting) { account in AccountDeletionSheet(account: account, model: model) }
        .onDisappear { if linking { model.resetChallenge() } }
    }
}
