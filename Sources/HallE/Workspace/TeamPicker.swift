import SwiftUI

struct TeamPicker: View {
    let name: String
    var aliases = ""
    var projectID: String?
    var repositories: [String] = []
    var saved: [String] = []
    var excluded: Set<String> = []
    @Binding var choice: TeamChoice
    @State private var account = AccountAgendaModel.shared.account
    @State private var scope = AccountAgendaModel.shared.partition
    @State private var mail = GmailProjectPeople.Evidence()
    @State private var authorizing = false
    @State private var searching = false
    @State private var error: String?
    @State private var enabled: String?
    @State private var searched = false
    @State private var retry = 0
    @State private var search = ""

    private var accounts: [ConnectedAccount] {
        AppState.shared.accounts.filter { $0.email != MacCalendarProvider.accountID }
    }
    private var current: Bool {
        scope != nil && AccountAgendaModel.shared.partition == scope && AccountAgendaModel.shared.account == account
    }
    private var active: ConnectedAccount? {
        accounts.first { $0.email == enabled && !$0.needsReauth && GoogleOAuthClient.hasGmailReadOnly($0.grantedScopes) }
    }
    private var blocked: Set<String> {
        excluded.union(accounts.map { $0.email.lowercased() })
            .union([account?.credentials.email, AccountAgendaModel.shared.cache.ownerEmail].compactMap { $0?.lowercased() })
    }
    private struct Query: Equatable {
        var name: String
        var aliases: String
        var repositories: [String]
        var email: String?
        var added: Date?
        var retry: Int
    }
    private var query: Query {
        Query(name: name, aliases: aliases, repositories: repositories, email: active?.email, added: active?.addedAt, retry: retry)
    }
    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        let rows = TeamSuggestion.suggestions(name: name, aliases: aliases, projectID: projectID,
                                             agenda: AppState.shared.agenda, mail: mail, saved: saved, excluded: blocked)
        let visibleRows = TeamSuggestion.filter(rows, query: search)
        VStack(alignment: .leading, spacing: 10) {
            if current {
                connections
                if let error { Text(error).foregroundStyle(Grafito.error).font(Grafito.font(14)).fixedSize(horizontal: false, vertical: true) }
            }
            if rows.count > 3 || !search.isEmpty {
                TextField(t("Search suggested contacts", "Buscar contactos sugeridos"), text: $search)
                    .textFieldStyle(.plain).padding(8)
                    .background(Grafito.field, in: RoundedRectangle(cornerRadius: 10))
            }
            TeamChecklist(rows: visibleRows, choice: $choice, empty: !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? t("No matching contacts.", "No hay contactos que coincidan.")
                : name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? t("Enter the project name above to find people in your calendar.", "Escribe el nombre arriba para buscar personas en tu calendario.")
                : searching ? t("Looking for people…", "Buscando personas…")
                : t("No matches yet. You can add an email below.", "Aún no hay coincidencias. Puedes agregar un correo abajo."))
        }
        .onAppear {
            if current, let scope {
                let preferences = SetupSuggestionPreferences()
                enabled = preferences.gmail(scope: scope, existingProject: projectID != nil)
            }
        }
        .onChange(of: rows, initial: true) { _, newRows in choice.update(newRows) }
        .onChange(of: current) { _, valid in
            if !valid { mail = .init(); choice = .init(); enabled = nil; search = "" }
        }
        .task(id: query) { await search(query) }
    }

    @ViewBuilder private var connections: some View {
        HStack(spacing: 8) {
            Image(systemName: "envelope").foregroundStyle(Grafito.muted)
            if authorizing || searching { ProgressView().controlSize(.small) }
            if let active {
                Text(active.email).lineLimit(1).truncationMode(.middle)
                if searched { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel(t("Search complete", "Búsqueda lista")) }
                Spacer()
                if error != nil { Button(t("Retry", "Reintentar")) { retry += 1 } }
                Button(t("Turn off Gmail", "Dejar de usar Gmail")) { remember(nil) }
            } else if accounts.count > 1 {
                Menu(t("Use Gmail", "Usar Gmail")) {
                    ForEach(accounts) { item in Button(item.email) { connect(item) } }
                }.fixedSize()
            } else {
                Button(accounts.isEmpty ? t("Connect Gmail and Calendar", "Conectar Gmail y Calendario")
                       : t("Use Gmail", "Usar Gmail")) { connect(accounts.first) }
                if let first = accounts.first { Text(first.email).foregroundStyle(Grafito.muted).lineLimit(1) }
            }
        }.buttonStyle(.link).disabled(authorizing)
        if active == nil {
            Text(t("Optional. We’ll remember this account across projects. Read-only access searches by subject and checks senders and recipients in up to 25 emails, without reading message bodies.",
                   "Opcional. Recordaremos tu cuenta para otros proyectos. Con permiso de lectura buscamos por asunto y revisamos quién envió y recibió hasta 25 correos, sin leer el contenido."))
                .font(Grafito.font(13)).foregroundStyle(Grafito.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func remember(_ email: String?) {
        guard current, let scope else { return }
        SetupSuggestionPreferences().setGmail(email, scope: scope, includeExisting: true)
        enabled = email
        error = nil
        mail = .init()
    }
    private func connect(_ item: ConnectedAccount?) {
        guard current, !authorizing else { return }
        authorizing = true
        error = nil
        Task { @MainActor in
            defer { authorizing = false }
            do {
                if let item {
                    if item.needsReauth || !GoogleOAuthClient.hasGmailReadOnly(item.grantedScopes) {
                        try await GoogleAccountManager.enableGmailReadOnly(email: item.email)
                    }
                    remember(item.email)
                } else {
                    let email = try await GoogleAccountManager.addAccount(includeGmail: true)
                    remember(email)
                }
            } catch {
                if current { self.error = t("Google could not connect. You can still add people by email. ", "No se pudo conectar Google. Puedes agregar personas por correo. ") + error.localizedDescription }
            }
        }
    }
    private func search(_ request: Query) async {
        mail = .init()
        searched = false
        searching = false
        guard current, let email = request.email, !request.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              GmailProjectPeople.searchQuery(name: request.name, aliases: request.aliases, repositoryNames: request.repositories) != nil else { return }
        error = nil
        searching = true
        defer { if query == request && !Task.isCancelled { searching = false } }
        do {
            try await Task.sleep(for: .milliseconds(550))
            try check(request)
            let token = try await TokenStore.shared.accessToken(for: email)
            let source = GmailProjectPeople(fetch: { urlRequest in
                try await MainActor.run { try check(request) }
                let result = try await URLSession.shared.data(for: urlRequest)
                try await MainActor.run { try check(request) }
                return result
            })
            let result = try await source.evidence(accessToken: token, accountEmail: email, name: request.name,
                                                   aliases: request.aliases, repositoryNames: request.repositories)
            try check(request)
            mail = result
            searched = true
        } catch {
            if current && !Task.isCancelled && query == request {
                self.error = t("Gmail search failed. You can still use your calendar.", "No pudimos buscar en Gmail. Puedes seguir con tu calendario.")
            }
        }
    }
    private func check(_ request: Query) throws {
        try Task.checkCancellation()
        guard current, request == query, let scope, SetupSuggestionPreferences().gmail(scope: scope, existingProject: projectID != nil) == request.email else {
            throw AccountAgendaError.session
        }
    }
}

struct TeamChecklist: View {
    let rows: [TeamSuggestion]
    @Binding var choice: TeamChoice
    let empty: String
    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }
    var body: some View {
        if rows.isEmpty {
            Text(empty).foregroundStyle(Grafito.muted).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(choice.selected.isEmpty ? t("Choose who to include", "Marca a quienes quieras incluir")
                         : t("Uncheck anyone you want to leave out", "Desmarca a quien quieras dejar fuera"))
                        .font(Grafito.font(14, .medium))
                    Spacer()
                    Button(t("Clear selection", "Desmarcar todos")) { choice = TeamChoice(selected: [], reviewed: true) }
                        .buttonStyle(.link).disabled(choice.selected.isEmpty)
                }
                ForEach(rows) { row in
                    Toggle(isOn: Binding(get: { choice.selected.contains(row.email) },
                                         set: { choice.choose(row.email, $0) })) {
                        HStack(spacing: 10) {
                            let initials = row.name.split(separator: " ").prefix(2).compactMap(\.first)
                            Text((initials.isEmpty ? String(row.email.prefix(1)) : String(initials)).uppercased())
                                .font(Grafito.font(13, .medium)).frame(width: 34, height: 34)
                                .foregroundStyle(Grafito.text).background(Grafito.background, in: Circle())
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                if !row.name.isEmpty { Text(verbatim: row.name).font(Grafito.font(15, .medium)) }
                                Text(verbatim: row.email).font(Grafito.font(13)).foregroundStyle(Grafito.muted).textSelection(.disabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 4)
                            Text(reason(row)).font(Grafito.font(13)).foregroundStyle(Grafito.muted)
                                .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                        }.contentShape(Rectangle())
                    }.toggleStyle(.checkbox).tint(Grafito.accent).padding(.horizontal, 12).padding(.vertical, 9)
                        .background(choice.selected.contains(row.email) ? Grafito.field : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 14))
                        .accessibilityLabel(Text(verbatim: [row.name, row.email, reason(row)].filter { !$0.isEmpty }.joined(separator: ", ")))
                }
            }
        }
    }
    private func reason(_ row: TeamSuggestion) -> String {
        var reasons = [String]()
        if row.meetings == 1 { reasons.append(t("1 meeting", "1 reunión")) }
        if row.meetings > 1 { reasons.append(t("\(row.meetings) meetings", "\(row.meetings) reuniones")) }
        if row.mail { reasons.append(row.sender ? t("Sent mail", "Envió correo") : t("Recipient", "Recibió correo")) }
        if row.saved { reasons.append(t("Saved", "Guardado")) }
        return reasons.joined(separator: " · ")
    }
}
