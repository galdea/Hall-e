import SwiftUI

/// The one place Settings talks about the private Hall-e account. Until an
/// account exists there is a single control — connect — and none of the status
/// rows that would otherwise read as blanks. The account's own screen owns the
/// sign-in itself; this never duplicates it.
@MainActor
struct PrivateAccountSettingsView: View {
    @State private var model = AccountAgendaModel.shared

    private func copy(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        Form {
            switch SettingsSection.accountPane(hasAccount: model.account != nil) {
            case .connect:
                Section(copy("Account", "Cuenta")) {
                    // Wording follows the account screen's own, which is where
                    // this button lands and where the sign-in actually happens.
                    Text(copy("Sign in to Hall-e to share your calendar and recordings across devices.",
                              "Inicia sesión en Hall-e para compartir tu calendario y tus grabaciones entre dispositivos."))
                        .font(.callout).foregroundStyle(.secondary)
                    Button(copy("Connect account…", "Conectar cuenta…")) {
                        WorkspaceWindowController.shared.showAccountAgenda()
                    }
                }
            case .details:
                Section(copy("Account", "Cuenta")) {
                    if let account = model.account {
                        LinkedGoogleCalendarsView(account: account)
                        if AppPaths.isStaging {
                            LabeledContent(copy("Service", "Servicio")) { Text(account.origin.host ?? "") }
                        }
                        LabeledContent(copy("Signed in as", "Sesión iniciada como")) {
                            Text(model.ownerLabel).textSelection(.enabled)
                        }
                        if account.expired {
                            Label(copy("Session expired · open the account to sign in again",
                                       "Sesión caducada · abre la cuenta para iniciar sesión otra vez"),
                                  systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                    Button(copy("Open account…", "Abrir cuenta…")) {
                        WorkspaceWindowController.shared.showAccountAgenda()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
