import SwiftUI

struct ProjectEditorView: View {
    let project: Project?
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var aliases: String
    @State private var saveError: String?
    @State private var saving = false
    @State private var createdID: String?
    @State private var peopleSearch = ""
    @State private var selectedPeople: Set<String> = []
    @State private var selectedInviteEmails: Set<String> = []
    @State private var people = PeopleStore.shared.people.filter { !$0.isArchived }
    @State private var repos: [SetupRepository] = []
    @State private var selectedRepos: Set<String> = []
    @State private var repoSearch = ""
    @State private var repoError: String?
    @State private var repoLoaded = false
    @State private var repoLoading = false
    @State private var setupAccount = AccountAgendaModel.shared.account
    @State private var appState = AppState.shared
    @State private var gmailAccount = ""
    @State private var mailPeople: [GmailProjectPerson] = []
    @State private var selectedMail: Set<String> = []
    @State private var mailLoading = false
    @State private var mailError: String?
    @State private var mailSearched = false
    @State private var setupScope = AccountAgendaModel.shared.partition ?? "local"
    @State private var autoRepositories = false
    @State private var autoGmail = false
    @State private var pendingInvite: ProjectCreationInviteDraft?
    @State private var inviteStoreFailed = false
    @State private var confirmDiscardInvite = false

    init(project: Project?, onSave: @escaping () -> Void) {
        self.project = project; self.onSave = onSave
        _name = State(initialValue: project?.name ?? "")
        _aliases = State(initialValue: project?.aliases.map(\.text).joined(separator: "\n") ?? "")
    }
    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 14) {
            Text(project == nil ? PublicUICopy.text("New project", "Nuevo proyecto") : PublicUICopy.text("Edit project", "Editar proyecto")).font(.title2.weight(.semibold))
            TextField(PublicUICopy.text("Project name", "Nombre del proyecto"), text: $name)
            Text(PublicUICopy.text("Keywords, one per line", "Palabras clave, una por línea")).font(.headline)
            TextEditor(text: $aliases).font(.body.monospaced()).frame(minHeight: 180).overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
            if project == nil {
                Text(PublicUICopy.text("People already in Imba-Context", "Personas guardadas en Imba-Context")).font(.headline)
                Text(PublicUICopy.text("Select people to associate locally. Addresses can be sent to AI when external content is allowed. They are invited only if you choose Create and invite below.",
                                       "Selecciona personas para asociarlas localmente. Las direcciones pueden enviarse a la IA si se permite contenido externo. Solo se les invita si eliges Crear e invitar abajo."))
                    .font(.caption).foregroundStyle(.secondary)
                TextField(PublicUICopy.text("Search people", "Buscar personas"), text: $peopleSearch)
                let matches = ProjectSetupPeople.candidates(people, name: name, aliases: aliases, search: peopleSearch)
                if matches.isEmpty {
                    Text(peopleSearch.isEmpty
                         ? PublicUICopy.text("No matching people yet. Search to see others.", "Aún no hay coincidencias. Busca para ver otras personas.")
                         : PublicUICopy.text("No people found.", "No se encontraron personas."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(matches, id: \.id) { person in
                                Toggle(isOn: Binding(get: { selectedPeople.contains(person.id) }, set: { selected in
                                    if selected { selectedPeople.insert(person.id) } else { selectedPeople.remove(person.id) }
                                })) {
                                    VStack(alignment: .leading) {
                                        Text(person.name)
                                        if let email = person.emails.first { Text(email).font(.caption).foregroundStyle(.secondary) }
                                    }
                                }
                                if selectedPeople.contains(person.id), canCreateShared,
                                   ProjectCreationInviteDraft.validLocalEmails(person).count > 1 {
                                    ForEach(ProjectCreationInviteDraft.validLocalEmails(person), id: \.self) { email in
                                        Toggle(PublicUICopy.text("Invite ", "Invitar a ") + email,
                                               isOn: Binding(get: { selectedInviteEmails.contains(email.lowercased()) }, set: { selected in
                                            if selected { selectedInviteEmails.insert(email.lowercased()) }
                                            else { selectedInviteEmails.remove(email.lowercased()) }
                                        })).font(.caption).padding(.leading, 20)
                                    }
                                }
                            }
                        }
                    }.frame(maxHeight: 125)
                }
            }
            if project == nil {
                Divider()
                Text(PublicUICopy.text("Find people in Gmail", "Buscar personas en Gmail")).font(.headline)
                Text(PublicUICopy.text("Search subjects for this project and its keywords. Imba-Context requests read-only Gmail access but reads only sender and recipient headers for up to 25 matching messages. Selected addresses are saved locally and can be sent to AI when external content is allowed. Selection alone does not invite anyone; no email is sent.",
                                       "Busca asuntos del proyecto y sus palabras clave. Imba-Context solicita acceso de solo lectura a Gmail, pero lee solo encabezados de remitentes y destinatarios de hasta 25 mensajes coincidentes. Las direcciones seleccionadas se guardan localmente y pueden enviarse a la IA si se permite contenido externo. Seleccionar no invita a nadie; no se envía correo."))
                    .font(.caption).foregroundStyle(.secondary)
                let googleAccounts = appState.accounts.filter { $0.email != MacCalendarProvider.accountID }
                if googleAccounts.isEmpty {
                    Text(PublicUICopy.text("Connect a Google calendar account in Settings first.", "Primero conecta una cuenta de Google Calendar en Ajustes."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker(PublicUICopy.text("Google account", "Cuenta de Google"), selection: $gmailAccount) {
                        Text(PublicUICopy.text("Choose an account", "Elige una cuenta")).tag("")
                        ForEach(googleAccounts) { account in Text(account.email).tag(account.email) }
                    }
                    Button(PublicUICopy.text("Authorize Gmail and search…", "Autorizar Gmail y buscar…")) { searchGmail() }
                        .disabled(gmailAccount.isEmpty || mailLoading || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Toggle(PublicUICopy.text("Suggest from this Gmail account in future projects", "Sugerir desde esta cuenta de Gmail en futuros proyectos"), isOn: $autoGmail)
                        .disabled(gmailAccount.isEmpty || setupScope == "local")
                    Text(PublicUICopy.text("When enabled, Imba-Context searches this account as you enter a new project's name and keywords; you still choose which people to save.", "Al activarlo, Imba-Context busca en esta cuenta mientras escribes el nombre y las palabras clave de un proyecto nuevo; tú eliges qué personas guardar."))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(PublicUICopy.text("Gmail searches use your project keywords and close name variants from the repository list you chose to load. Add other names as keywords.", "La búsqueda en Gmail usa tus palabras clave y variantes cercanas de la lista de repositorios que elegiste cargar. Agrega otros nombres como palabras clave."))
                        .font(.caption).foregroundStyle(.secondary)
                    if mailLoading { ProgressView().controlSize(.small) }
                    if let mailError { Text(mailError).font(.caption).foregroundStyle(.orange) }
                    if mailSearched && mailPeople.isEmpty { Text(PublicUICopy.text("No matching people found.", "No se encontraron personas coincidentes.")).font(.caption) }
                    if !mailPeople.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(mailPeople) { person in
                                    Toggle(person.email, isOn: Binding(get: { selectedMail.contains(person.id) }, set: { selected in
                                        if selected { selectedMail.insert(person.id) } else { selectedMail.remove(person.id) }
                                    }))
                                }
                            }
                        }.frame(maxHeight: 110)
                    }
                }
            }
            if project == nil {
                Divider()
                HStack {
                    Text(PublicUICopy.text("GitHub repositories", "Repositorios de GitHub")).font(.headline)
                    Spacer()
                    Button(repoLoaded ? PublicUICopy.text("Refresh list", "Actualizar lista")
                                      : PublicUICopy.text("Find repositories…", "Buscar repositorios…")) { lookupRepositories() }
                        .disabled(repoLoading)
                }
                Text(PublicUICopy.text("Uses your GitHub CLI sign-in to list up to 1,000 accessible repositories and their descriptions, default branches and languages. Selected links and details are saved locally and can be sent to AI when external content is allowed. Repository files are not read or shared.",
                                       "Usa la sesión de GitHub CLI para listar hasta 1.000 repositorios accesibles y sus descripciones, ramas principales y lenguajes. Los vínculos y detalles seleccionados se guardan localmente y pueden enviarse a la IA si se permite contenido externo. No se leen ni comparten archivos del repositorio."))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(PublicUICopy.text("Suggest repositories in future projects", "Sugerir repositorios en futuros proyectos"), isOn: $autoRepositories)
                    .disabled(setupScope == "local")
                Text(PublicUICopy.text("When enabled, Imba-Context lists repositories when you open a new project; you still choose which links to save.", "Al activarlo, Imba-Context lista repositorios al abrir un proyecto nuevo; tú eliges qué vínculos guardar."))
                    .font(.caption).foregroundStyle(.secondary)
                if repoLoading { ProgressView().controlSize(.small) }
                if let repoError { Text(repoError).font(.caption).foregroundStyle(.orange) }
                if repoLoaded {
                    TextField(PublicUICopy.text("Search all listed repositories", "Buscar en todos los repositorios listados"), text: $repoSearch)
                    let matches = SetupRepositoryLookup.visible(repos, name: name, aliases: aliases, search: repoSearch)
                    if matches.isEmpty {
                        Text(repoSearch.isEmpty
                             ? PublicUICopy.text("No matching repositories. Search to see others.", "Sin coincidencias. Busca para ver otros repositorios.")
                             : PublicUICopy.text("No repositories found.", "No se encontraron repositorios."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(matches) { repo in
                                    Toggle(isOn: Binding(get: { selectedRepos.contains(repo.id) }, set: { selected in
                                        if selected { selectedRepos.insert(repo.id) } else { selectedRepos.remove(repo.id) }
                                    })) { Text(repo.nameWithOwner + (repo.isPrivate ? " · " + PublicUICopy.text("Private", "Privado") : "")) }
                                }
                            }
                        }.frame(maxHeight: 115)
                    }
                }
            }
            if let saveError { Text(saveError).foregroundStyle(.red) }
            if project == nil && pendingInvite == nil && canCreateShared && !inviteAddresses.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(PublicUICopy.text("People to invite", "Personas a invitar")).font(.headline)
                    ForEach(inviteAddresses, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    Text(PublicUICopy.text("Member access starts on the join date; earlier project history is not shared. Invitations appear in their Imba-Context accounts; no email is sent.",
                                           "Acceso de miembro desde la fecha de ingreso; no se comparte el historial anterior. Las invitaciones aparecen en sus cuentas de Imba-Context; no se envía correo."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let pendingInvite, setupSessionIsCurrent {
                VStack(alignment: .leading, spacing: 4) {
                    Text(PublicUICopy.text("Invitation progress: ", "Progreso de invitaciones: ") + pendingInvite.project.name).font(.headline)
                    ForEach(pendingInvite.recipients) { recipient in
                        Text(recipient.email + " — " + invitationStatus(recipient.delivery)).font(.caption)
                    }
                    if !pendingInvite.needsReview.isEmpty {
                        Text(ProjectCreationInviteError.needsReview.localizedDescription).font(.caption).foregroundStyle(.orange)
                    }
                    Button(PublicUICopy.text("Discard invitation draft…", "Descartar borrador de invitaciones…")) {
                        confirmDiscardInvite = true
                    }
                }
            }
            HStack {
                Spacer()
                Button(L10n.text("common.cancel")) { dismiss() }
                Button(project == nil ? PublicUICopy.text("Save privately", "Guardar en privado") : PublicUICopy.text("Save", "Guardar")) { save() }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if project == nil && setupSessionIsCurrent && (canCreateShared || pendingInvite != nil) {
                    Button(inviteButtonTitle) {
                        if let pendingInvite { performInvite(pendingInvite, creating: false) }
                        else { proposeInvite() }
                    }.buttonStyle(.borderedProminent)
                        .disabled(!canCreateShared || inviteStoreFailed ||
                                  (pendingInvite == nil ? inviteAddresses.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : pendingInvite!.retryable.isEmpty))
                }
            }
        }.padding(20)
        }.frame(width: 520, height: project == nil ? 720 : 440).disabled(saving).interactiveDismissDisabled(saving)
        .confirmationDialog(PublicUICopy.text("Discard this invitation draft?", "¿Descartar este borrador de invitaciones?"),
                            isPresented: $confirmDiscardInvite, titleVisibility: .visible) {
            Button(PublicUICopy.text("Discard draft", "Descartar borrador"), role: .destructive) { discardInviteDraft() }
            Button(L10n.text("common.cancel"), role: .cancel) {}
        } message: {
            Text(PublicUICopy.text("Remaining invitations will not be sent. Invitations already created and the project are not removed.",
                                   "No se enviarán las invitaciones pendientes. No se eliminan las invitaciones ya creadas ni el proyecto."))
        }
        .onChange(of: AccountAgendaModel.shared.account) { _, _ in
            if !setupSessionIsCurrent {
                pendingInvite = nil; selectedInviteEmails = []
                mailPeople = []; selectedMail = []
                saveError = ProjectCreationInviteError.accountChanged.localizedDescription
            }
        }
        .onChange(of: gmailAccount) { _, _ in
            mailPeople = []
            selectedMail = []
            mailSearched = false
            mailError = nil
            autoGmail = !gmailAccount.isEmpty && SetupSuggestionPreferences().gmail(scope: setupScope) == gmailAccount
        }
        .onChange(of: appState.accounts) { _, accounts in
            guard project == nil, gmailAccount.isEmpty, setupSessionIsCurrent,
                  let email = SetupSuggestionPreferences().gmail(scope: setupScope),
                  accounts.contains(where: { $0.email == email }) else { return }
            gmailAccount = email
        }
        .onChange(of: autoGmail) { _, enabled in
            guard setupSessionIsCurrent else { return }
            SetupSuggestionPreferences().setGmail(enabled && !gmailAccount.isEmpty ? gmailAccount : nil, scope: setupScope)
        }
        .onChange(of: autoRepositories) { _, enabled in
            guard setupSessionIsCurrent else { return }
            SetupSuggestionPreferences().setRepositories(enabled, scope: setupScope)
            if enabled && !repoLoaded && !repoLoading { lookupRepositories() }
        }
        .task {
            guard project == nil, setupSessionIsCurrent else { return }
            if setupScope != "local" {
                do { pendingInvite = try ProjectCreationInviteStore().load(scope: setupScope) }
                catch { inviteStoreFailed = true; saveError = error.localizedDescription }
            }
            let preferences = SetupSuggestionPreferences()
            autoRepositories = preferences.repositories(scope: setupScope)
            if let email = preferences.gmail(scope: setupScope), appState.accounts.contains(where: { $0.email == email }) {
                gmailAccount = email
                autoGmail = true
            }
        }
        .task(id: "\(gmailAccount)|\(name)|\(aliases)|\(autoGmail)|\(repos.map(\.nameWithOwner).sorted().joined(separator: "|"))") {
            guard project == nil, autoGmail, !gmailAccount.isEmpty, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(500))
            while mailLoading && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled, setupSessionIsCurrent, autoGmail else { return }
            searchGmail(allowAuthorization: false)
        }
    }
    private func save() {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = project?.id ?? createdID ?? stableSlug(clean) + "-" + String(UUID().uuidString.prefix(6)).lowercased()
        createdID = id
        let entries = aliases.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { ProjectAlias($0, .keyword, .normal) }
        saving = true
        saveError = nil
        Task { @MainActor in
            do {
                // Preserve alias kinds/strengths for unchanged editor lines.
                let preserved = entries.flatMap { entry -> [ProjectAlias] in
                    let original = project?.aliases.filter { $0.text == entry.text } ?? []
                    return original.isEmpty ? [entry] : original
                }
                guard setupSessionIsCurrent else { throw AccountAgendaError.session }
                try AliasStore.shared.updateThrowing(Project(id: id, name: clean, aliases: preserved, isArchived: project?.isArchived ?? false))
                try await ProjectAssignmentStore.shared.refreshDisplayName(projectID: id, previousName: project?.name)
                if project == nil {
                    guard setupSessionIsCurrent else { throw AccountAgendaError.session }
                    try PeopleStore.shared.linkPeople(selectedPeople, to: id)
                    try SetupMailStore().add(mailPeople.filter { selectedMail.contains($0.id) }, scope: setupScope, projectID: id)
                    try SetupRepositoryStore().add(repos.filter { selectedRepos.contains($0.id) }, scope: setupScope, projectID: id)
                }
                onSave(); dismiss()
            } catch { saveError = error.localizedDescription }
            saving = false
        }
    }
    private var setupSessionIsCurrent: Bool {
        let model = AccountAgendaModel.shared
        guard model.account == setupAccount else { return false }
        if setupAccount == nil { return setupScope == "local" }
        return model.partition == setupScope && setupScope != "local"
    }

    private var canCreateShared: Bool {
        let model = AccountAgendaModel.shared
        return setupAccount != nil && setupSessionIsCurrent && model.canEdit && model.directory != nil && model.features.sharedProjects &&
            model.features.projectSync && model.features.idempotentInvitations
    }

    private var inviteAddresses: [String] {
        let local = ProjectCreationInviteDraft.selectedLocalEmails(people, selectedPeople: selectedPeople,
                                                                    chosenEmails: selectedInviteEmails)
        let mail = mailPeople.filter { selectedMail.contains($0.id) }.map(\.email)
        return Array(Set((local + mail).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })).sorted()
    }

    private var inviteButtonTitle: String {
        let count = pendingInvite?.retryable.count ?? inviteAddresses.count
        if pendingInvite != nil {
            return PublicUICopy.text("Retry \(count) remaining", "Reintentar \(count) pendientes")
        }
        return count == 1
            ? PublicUICopy.text("Create and invite 1 person", "Crear e invitar a 1 persona")
            : PublicUICopy.text("Create and invite \(count) people", "Crear e invitar a \(count) personas")
    }

    private func invitationStatus(_ state: ProjectCreationInviteDraft.Delivery) -> String {
        switch state {
        case .confirmed: PublicUICopy.text("Invitation created", "Invitación creada")
        case .pending: PublicUICopy.text("Not yet sent", "Aún no enviada")
        case .rejected: PublicUICopy.text("Not accepted; can retry", "No aceptada; se puede reintentar")
        case .sending, .review: PublicUICopy.text("Review in project team", "Revisar en el equipo del proyecto")
        }
    }

    private func proposeInvite() {
        do {
            guard canCreateShared, let account = setupAccount else { throw ProjectCreationInviteError.accountChanged }
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.utf16.count <= 120, clean.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw ProjectCreationInviteError.registryMismatch
            }
            guard let owner = account.credentials.email ?? AccountAgendaModel.shared.cache.ownerEmail, !owner.isEmpty else {
                throw ProjectCreationInviteError.invalidRecipients
            }
            let recipients = try ProjectCreationInviteDraft.addresses(inviteAddresses, owner: owner)
            let id = stableSlug(clean) + "-" + String(UUID().uuidString.prefix(8)).lowercased()
            let entries = aliases.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.map { ProjectAlias($0, .keyword, .normal) }
            let draft = ProjectCreationInviteDraft(
                scope: setupScope, ownerUserID: account.credentials.userId,
                project: Project(id: id, name: clean, aliases: entries),
                accountProjectID: UUID().uuidString.lowercased(), peopleIDs: selectedPeople.sorted(),
                mailPeople: mailPeople.filter { selectedMail.contains($0.id) },
                repositories: repos.filter { selectedRepos.contains($0.id) },
                recipients: recipients.map { .init(email: $0) })
            performInvite(draft, creating: true)
        } catch { saveError = error.localizedDescription }
    }

    private func performInvite(_ draft: ProjectCreationInviteDraft, creating: Bool) {
        guard canCreateShared, let account = setupAccount else { saveError = ProjectCreationInviteError.accountChanged.localizedDescription; return }
        saving = true; saveError = nil
        Task { @MainActor in
            let store = ProjectCreationInviteStore()
            do {
                if creating { try store.create(draft) }
                let result = try await AccountAgendaModel.shared.createAndInvite(draft, account: account, store: store)
                guard setupSessionIsCurrent else { throw ProjectCreationInviteError.accountChanged }
                pendingInvite = result.isComplete ? nil : result
                if result.isComplete { onSave(); dismiss() }
                else { saveError = ProjectCreationInviteError.needsReview.localizedDescription }
            } catch {
                if setupSessionIsCurrent {
                    do { pendingInvite = try store.load(scope: setupScope) }
                    catch { inviteStoreFailed = true }
                    saveError = error.localizedDescription
                }
            }
            saving = false
        }
    }

    private func discardInviteDraft() {
        guard setupSessionIsCurrent, pendingInvite != nil else { return }
        do { try ProjectCreationInviteStore().remove(scope: setupScope); pendingInvite = nil; saveError = nil }
        catch { saveError = error.localizedDescription }
    }
    private func searchGmail(allowAuthorization: Bool = true) {
        let email = gmailAccount
        let projectName = name
        let projectAliases = aliases
        let repositoryNames = repos.map(\.nameWithOwner)
        guard let connected = appState.accounts.first(where: { $0.email == email }) else { return }
        mailLoading = true
        mailError = nil
        mailSearched = false
        Task { @MainActor in
            defer { mailLoading = false }
            do {
                guard setupSessionIsCurrent else { throw AccountAgendaError.session }
                if !GoogleOAuthClient.hasGmailReadOnly(connected.grantedScopes) {
                    guard allowAuthorization else {
                        throw GoogleCreationError.invalid(PublicUICopy.text("Authorize Gmail again to resume suggestions.", "Autoriza Gmail de nuevo para reanudar las sugerencias."))
                    }
                    try await GoogleAccountManager.enableGmailReadOnly(email: email)
                }
                guard setupSessionIsCurrent else { throw AccountAgendaError.session }
                let token = try await TokenStore.shared.accessToken(for: email)
                let search = GmailProjectPeople(fetch: { request in
                    try await MainActor.run {
                        guard setupSessionIsCurrent, gmailAccount == email, name == projectName, aliases == projectAliases,
                              repos.map(\.nameWithOwner) == repositoryNames,
                              AppState.shared.accounts.contains(where: { $0.email == email && $0.addedAt == connected.addedAt }) else {
                            throw AccountAgendaError.session
                        }
                    }
                    let result = try await URLSession.shared.data(for: request)
                    try await MainActor.run {
                        guard setupSessionIsCurrent, gmailAccount == email, name == projectName, aliases == projectAliases,
                              repos.map(\.nameWithOwner) == repositoryNames,
                              AppState.shared.accounts.contains(where: { $0.email == email && $0.addedAt == connected.addedAt }) else {
                            throw AccountAgendaError.session
                        }
                    }
                    return result
                })
                let found = try await search.search(accessToken: token, accountEmail: email, name: projectName, aliases: projectAliases, repositoryNames: repositoryNames)
                guard setupSessionIsCurrent, gmailAccount == email, name == projectName, aliases == projectAliases,
                      repos.map(\.nameWithOwner) == repositoryNames else { return }
                mailPeople = found
                selectedMail.formIntersection(Set(found.map(\.id)))
                mailSearched = true
            } catch { if setupSessionIsCurrent && gmailAccount == email && name == projectName && aliases == projectAliases && repos.map(\.nameWithOwner) == repositoryNames { mailError = error.localizedDescription } }
        }
    }
    private func lookupRepositories() {
        repoLoading = true
        repoError = nil
        Task { @MainActor in
            do {
                let found = try await Task.detached(priority: .userInitiated) { try SetupRepositoryLookup().lookup() }.value
                guard setupSessionIsCurrent else { throw AccountAgendaError.session }
                repos = found.repositories
                selectedRepos.formIntersection(Set(found.repositories.map(\.id)))
                repoLoaded = true
                if found.truncated {
                    repoError = PublicUICopy.text("The list reached its 10-page limit (up to 1,000 repositories); search covers only this list.",
                                                  "La lista alcanzó el límite de 10 páginas (hasta 1.000 repositorios); la búsqueda solo cubre esta lista.")
                } else if found.repositories.isEmpty {
                    repoError = PublicUICopy.text("No repositories returned by GitHub CLI.", "GitHub CLI no devolvió repositorios.")
                }
            } catch { repoError = error.localizedDescription }
            repoLoading = false
        }
    }
    private func stableSlug(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

struct PersonEditorView: View {
    let person: Person?
    let projects: [Project]
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var emails: String
    @State private var phones: String
    @State private var projectIDs: Set<String>
    @State private var notes: String
    init(person: Person?, projects: [Project], onSave: @escaping () -> Void) {
        self.person = person; self.projects = projects; self.onSave = onSave
        _name = State(initialValue: person?.name ?? ""); _emails = State(initialValue: person?.emails.joined(separator: ", ") ?? "")
        _phones = State(initialValue: person?.phones.joined(separator: ", ") ?? ""); _projectIDs = State(initialValue: Set(person?.projectIds ?? [])); _notes = State(initialValue: person?.notes ?? "")
    }
    var body: some View {
        Form {
            Section { TextField(PublicUICopy.text("Name", "Nombre"), text: $name); TextField(PublicUICopy.text("Emails, separated by commas", "Correos, separados por comas"), text: $emails); TextField(PublicUICopy.text("Phones, separated by commas", "Teléfonos, separados por comas"), text: $phones) }
            Section(PublicUICopy.text("Projects", "Proyectos")) { ForEach(projects) { project in Toggle(project.name, isOn: Binding(get: { projectIDs.contains(project.id) }, set: { if $0 { projectIDs.insert(project.id) } else { projectIDs.remove(project.id) } })) } }
            Section(PublicUICopy.text("Notes", "Notas")) { TextEditor(text: $notes).frame(minHeight: 90) }
            HStack { Spacer(); Button(L10n.text("common.cancel")) { dismiss() }; Button(PublicUICopy.text("Save", "Guardar")) { save() }.buttonStyle(.borderedProminent).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
        }.formStyle(.grouped).padding(10).frame(width: 520, height: 500)
    }
    private func save() {
        func split(_ value: String) -> [String] { value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } }
        PeopleStore.shared.update(Person(id: person?.id ?? UUID().uuidString, name: name.trimmingCharacters(in: .whitespacesAndNewlines), emails: split(emails), phones: split(phones), projectIds: Array(projectIDs), notes: notes.isEmpty ? nil : notes, isArchived: person?.isArchived ?? false))
        onSave(); dismiss()
    }
}


/// Only examines the names and addresses already saved in Imba-Context. A match is
/// a suggestion, never permission to invite someone or read their mail.
enum ProjectSetupPeople {
    static func candidates(_ people: [Person], name: String, aliases: String, search: String) -> [Person] {
        let query = normalize(search).trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = tokens(name + "\n" + aliases).filter { $0.count >= 3 }
        return people.filter { person in
            guard !person.isArchived else { return false }
            let content = normalize(([person.name] + person.emails).joined(separator: " "))
            if !query.isEmpty { return content.contains(query) }
            return ProjectSetupMatching.matches(terms, tokens(content))
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func normalize(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
    private static func tokens(_ value: String) -> Set<String> {
        Set(normalize(value).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
    }
}
