import SwiftUI

@MainActor
struct LinkedGoogleCalendarsView: View {
    let account: AccountConnection
    @State private var busy = false
    @State private var message = ""
    @State private var removing: String?
    #if DEBUG
    @State private var fixtureChooser = false
    #endif
    private var model: AccountAgendaModel { .shared }
    private var local: [ConnectedAccount] {
        AppState.shared.accounts.filter { $0.ownerPartition == model.partition && $0.email != MacCalendarProvider.accountID }
    }
    private var emails: [String] {
        Set(model.cache.linkedCalendarEmails ?? []).union(local.map { $0.email.lowercased() }).sorted()
    }
    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(emails, id: \.self) { email in
                HStack {
                    Text(email).textSelection(.enabled)
                    Spacer()
                    if needsConnection(email) {
                        Button(t("Connect on this Mac", "Conectar en este Mac")) { connect(email) }
                    }
                    Button(t("Disconnect", "Desvincular")) { removing = email }
                        .accessibilityLabel(t("Disconnect " + email, "Desvincular " + email))
                }
            }
            HStack {
                Button(t("Add Google account…", "Añadir cuenta de Google…"), systemImage: "plus") { connect(nil) }
                    .accessibilityIdentifier("accountCalendars.add")
                if busy { ProgressView().controlSize(.small) }
            }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
        }
        .disabled(busy)
        .task(id: account.credentials.token) { await update {} }
        .confirmationDialog(t("Disconnect this Google account from Imba-Context on all your devices?", "¿Desvincular esta cuenta de Google de Imba-Context en todos tus dispositivos?"),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { email in
            Button(t("Disconnect", "Desvincular"), role: .destructive) {
                Task { await update {
                    #if DEBUG
                    if DebugFixtures.isActive {
                        try await fixtureLink(email, adding: false)
                        return
                    }
                    #endif
                    try await GoogleAccountManager.removeAccount(email)
                } }
            }
            Button(t("Cancel", "Cancelar"), role: .cancel) {}
        } message: { Text($0) }
        #if DEBUG
        .sheet(isPresented: $fixtureChooser) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Choose a test Google account").font(.headline)
                ForEach(["alex@example.test", "mara@example.test"], id: \.self) { email in
                    Button(email) { fixtureChooser = false; Task { await update { try await fixtureLink(email, adding: true) } } }
                }
                Button(t("Cancel", "Cancelar")) { fixtureChooser = false }
            }.padding()
        }
        #endif
    }

    private func needsConnection(_ email: String) -> Bool {
        #if DEBUG
        if DebugFixtures.isActive, connectedFixtures.contains(email) { return false }
        #endif
        return local.first(where: { $0.email.caseInsensitiveCompare(email) == .orderedSame })?.needsReauth != false
    }

    private func connect(_ expected: String?) {
        #if DEBUG
        if DebugFixtures.isActive {
            if let expected { Task { await update { try await fixtureLink(expected, adding: true) } } }
            else { fixtureChooser = true }
            return
        }
        #endif
        Task { await update { _ = try await GoogleAccountManager.addAccount(expectedEmail: expected) } }
    }

    #if DEBUG
    private static var fixturesByOwner: [String: Set<String>] = [:]
    private var connectedFixtures: Set<String> { model.partition.flatMap { Self.fixturesByOwner[$0] } ?? [] }
    private func fixtureLink(_ email: String, adding: Bool) async throws {
        guard DebugFixtures.accountFlow, model.permitsAutomaticRefresh, account.origin.host == "127.0.0.1",
              model.account == account, let owner = model.partition,
              ["alex@example.test", "mara@example.test"].contains(email) else { throw AccountAgendaError.session }
        try await model.changeCalendarDirectory(email, adding: adding, account: account)
        if adding { Self.fixturesByOwner[owner, default: []].insert(email) }
        else { Self.fixturesByOwner[owner]?.remove(email) }
    }
    #endif

    private func update(_ operation: () async throws -> Void) async {
        guard model.account == account, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await operation()
            _ = try await model.calendarDirectory(account: account)
            message = ""
        } catch GoogleClientConfig.ConfigError.notImported {
            message = t("Connecting Google Calendar is temporarily unavailable.", "Por el momento no se puede conectar Google Calendar.")
        } catch { if model.account == account { message = error.localizedDescription } }
    }
}
