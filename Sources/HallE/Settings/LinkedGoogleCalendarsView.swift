import SwiftUI

@MainActor
struct LinkedGoogleCalendarsView: View {
    let account: AccountConnection
    @State private var remote: Set<String> = []
    @State private var busy = false
    @State private var message = ""
    @State private var removing: String?
    private var model: AccountAgendaModel { .shared }
    private var local: Set<String> {
        Set(AppState.shared.accounts.filter { $0.email != MacCalendarProvider.accountID }.map { $0.email.lowercased() })
    }
    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t("Linked Google calendars", "Calendarios de Google vinculados")).font(.headline)
            ForEach(remote.union(local).sorted(), id: \.self) { email in
                HStack {
                    Text(email)
                    if !local.contains(email) {
                        Text(t("Connect on this Mac", "Conectar en este Mac")).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(t("Disconnect", "Desvincular")) { removing = email }
                }
            }
            HStack {
                Button(t("Link a Google calendar account…", "Vincular una cuenta de Google Calendar…")) {
                    Task { await update { _ = try await GoogleAccountManager.addAccount() } }
                }
                if busy { ProgressView().controlSize(.small) }
            }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
        }
        .disabled(busy)
        .task(id: account.credentials.token) { await update { } }
        .confirmationDialog(t("Disconnect this Google account from Hall-e on all your devices?", "¿Desvincular esta cuenta de Google de Hall-e en todos tus dispositivos?"),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { email in
            Button(t("Disconnect", "Desvincular"), role: .destructive) {
                Task { await update { try await GoogleAccountManager.removeAccount(email) } }
            }
            Button(t("Cancel", "Cancelar"), role: .cancel) {}
        }
    }
    private func update(_ operation: () async throws -> Void) async {
        guard model.account == account, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await operation()
            let emails = try await model.calendarDirectory(account: account)
            guard model.account == account else { return }
            remote = emails
            message = ""
        } catch GoogleClientConfig.ConfigError.notImported {
            message = t("Connecting Google Calendar is temporarily unavailable.", "Por el momento no se puede conectar Google Calendar.")
        } catch { if model.account == account { message = error.localizedDescription } }
    }
}
