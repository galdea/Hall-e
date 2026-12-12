import SwiftUI

@MainActor
struct PrivateAccountSettingsView: View {
    @State private var model = AccountAgendaModel.shared
    @State private var appState = AppState.shared
    @State private var showMacCalendars = false
    @State private var linking = false
    @State private var deleting: AccountConnection?
    let navigate: (SettingsSection) -> Void

    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        Form {
            if let account = model.account {
                Section(t("Imba Context account", "Cuenta Imba Context")) {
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
                if appState.googleClientConfigured || DebugFixtures.isActive {
                    Section(t("Google calendar accounts", "Cuentas de Google Calendar")) {
                        LinkedGoogleCalendarsView(account: account)
                        if AppState.shared.accounts.contains(where: { $0.ownerPartition == model.partition && $0.email != MacCalendarProvider.accountID }) {
                            Button(t("Choose visible calendars", "Elegir calendarios visibles")) { navigate(.calendars) }
                        }
                    }
                } else {
                    MacCalendarSettingsSection(onboardingAccount: account)
                }
                Section {
                    Button(t("Devices and shared meetings", "Dispositivos y reuniones compartidas")) { navigate(.devices) }
                }
                Section(t("Shared projects (Beta)", "Proyectos compartidos (Beta)")) {
                    Toggle(
                        t("Preview shared projects (Beta)", "Previsualizar proyectos compartidos (Beta)"),
                        isOn: $model.localSharedProjectsPreview
                    )
                    Text(
                        model.features.sharedProjects
                            ? t("Shared projects are enabled by your Imba Context service.",
                                "Los proyectos compartidos están habilitados en tu servicio de Imba Context.")
                            : t("Enables the shared-projects UI locally on this Mac while the service flag is off.",
                                "Activa la interfaz de proyectos compartidos solo localmente mientras el flag del servidor está apagado.")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                AccountAgentTokensSection()
                LegacyLibraryAdoptionSection(model: model)
                MacTranscriptArchiveSection(model: model)
                LegacyNotesFolderSection()
                if appState.googleClientConfigured || DebugFixtures.isActive {
                    DisclosureGroup(t("Calendars from Apple Calendar", "Calendarios de Calendario de Apple"), isExpanded: $showMacCalendars) {
                        if showMacCalendars { MacCalendarSettingsSection(onboardingAccount: account) }
                    }
                }
                AccountsSettingsView()
                if model.features.accountDeletion {
                    Section {
                        Button(t("Delete Imba Context account…", "Eliminar cuenta de Imba Context…"), role: .destructive) { deleting = account }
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
