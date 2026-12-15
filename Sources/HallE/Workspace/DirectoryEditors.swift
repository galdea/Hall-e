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
    @State private var people = PeopleStore.shared.people.filter { !$0.isArchived }
    @State private var repos: [SetupRepository] = []
    @State private var selectedRepos: Set<String> = []
    @State private var repoSearch = ""
    @State private var repoError: String?
    @State private var repoLoaded = false
    @State private var repoLoading = false
    @State private var setupAccount = AccountAgendaModel.shared.account
    @State private var setupScope = AccountAgendaModel.shared.partition ?? "local"
    @State private var autoRepositories = false
    @State private var pendingInvite: ProjectCreationInviteDraft?
    @State private var inviteStoreFailed = false
    @State private var confirmDiscardInvite = false

    init(project: Project?, onSave: @escaping () -> Void) {
        self.project = project; self.onSave = onSave
        _name = State(initialValue: project?.name ?? "")
        _aliases = State(initialValue: project?.aliases.map(\.text).joined(separator: "\n") ?? "")
    }
    @State private var team = TeamChoice()
    @State private var manual = ""
    @State private var ready = false
    @FocusState private var naming: Bool
    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }
    private var typed: InviteEmailsInput.Parsed { InviteEmailsInput.parse(manual) }
    private var inviteAddresses: [String] { team.selected.union(typed.valid).sorted() }
    private var links: [GmailProjectPerson] {
        inviteAddresses.map { GmailProjectPerson(email: $0, name: $0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if pendingInvite == nil {
                        heading
                        if project == nil {
                            teamSection
                            DisclosureGroup {
                                VStack(alignment: .leading, spacing: 12) {
                                    keywords
                                    directory
                                    repositories
                                }.padding(.top, 12)
                            } label: {
                                Text(t("Other names, contacts and GitHub", "Otros nombres, contactos y GitHub"))
                                    .foregroundStyle(Grafito.muted)
                            }
                        } else { keywords }
                    }
                    if let pendingInvite, setupSessionIsCurrent {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(PublicUICopy.text("Invitation progress: ", "Progreso de invitaciones: ") + pendingInvite.project.name).font(Grafito.font(16, .medium))
                            ForEach(pendingInvite.recipients) { recipient in
                                Text(recipient.email + " — " + invitationStatus(recipient.delivery)).font(Grafito.font(13))
                            }
                            if !pendingInvite.needsReview.isEmpty {
                                Text(ProjectCreationInviteError.needsReview.localizedDescription).font(Grafito.font(13)).foregroundStyle(Grafito.error)
                            }
                            Button(PublicUICopy.text("Discard invitation draft…", "Descartar borrador de invitaciones…")) {
                                confirmDiscardInvite = true
                            }
                        }
                    }
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
            }
            actions.padding(.horizontal, 24).padding(.vertical, 15)
                .background(Grafito.background)
        }
        .background(LinearGradient(colors: [Grafito.top, Grafito.background],
                                   startPoint: .top, endPoint: .center))
        .grafitoPanel()
        .frame(width: 590, height: project == nil ? 650 : 400)
        .disabled(saving).interactiveDismissDisabled(saving)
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
                pendingInvite = nil; team = .init(); manual = ""; selectedPeople = []
                saveError = ProjectCreationInviteError.accountChanged.localizedDescription
            }
        }
        .onChange(of: autoRepositories) { _, enabled in
            guard setupSessionIsCurrent else { return }
            let preferences = SetupSuggestionPreferences()
            if preferences.repositories(scope: setupScope) != enabled {
                preferences.setRepositories(enabled, scope: setupScope)
            }
            if enabled && !repoLoaded && !repoLoading { lookupRepositories() }
        }
        .task {
            defer { ready = true }
            guard project == nil, setupSessionIsCurrent else { return }
            if setupScope != "local" {
                do { pendingInvite = try ProjectCreationInviteStore().load(scope: setupScope) }
                catch { inviteStoreFailed = true; saveError = error.localizedDescription }
            }
            let preferences = SetupSuggestionPreferences()
            autoRepositories = preferences.repositories(scope: setupScope)
            naming = pendingInvite == nil
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if let logo = Grafito.logo {
                    Image(nsImage: logo).resizable().scaledToFit().frame(width: 70, height: 24).accessibilityLabel("Imba")
                }
                Spacer()
                Text(project == nil ? t("New project", "Nuevo proyecto") : t("Edit project", "Editar proyecto"))
                    .font(Grafito.font(14, .medium)).foregroundStyle(Grafito.muted)
            }
            Text(t("What’s your project called?", "¿Cómo se llama tu proyecto?"))
                .font(Grafito.font(26, .medium))
            TextField(t("For example, Estudio Sur", "Por ejemplo, Estudio Sur"), text: $name)
                .textFieldStyle(.plain).font(Grafito.font(17)).padding(13).focused($naming)
                .background(Grafito.field, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(naming ? Grafito.accent : Color.clear))
                .accessibilityLabel(t("Project name", "Nombre del proyecto"))
        }
    }

    private var suggestedContacts: [String] {
        let matches = ProjectSetupPeople.candidates(people, name: name, aliases: aliases, search: "")
        let linked = people.filter { selectedPeople.contains($0.id) }
        return (matches + linked).flatMap(ProjectCreationInviteDraft.validLocalEmails)
    }

    private var teamSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(canCreateShared ? t("Who would you like to invite?", "¿A quién quieres invitar?")
                                 : t("Who works with you?", "¿Con quién trabajas?"))
                .font(Grafito.font(20, .medium))
            if !canCreateShared {
                Text(t("You can save contacts now and share the project later.",
                       "Puedes guardar contactos y compartir el proyecto más adelante."))
                    .font(Grafito.font(14)).foregroundStyle(Grafito.muted)
            }
            TeamPicker(name: name, aliases: aliases, repositories: repos.map(\.nameWithOwner),
                       saved: suggestedContacts,
                       choice: $team)
            TextField(t("Add an email, e.g. ana@example.com", "Agrega un correo, por ejemplo ana@ejemplo.cl"), text: $manual)
                .textFieldStyle(.plain).padding(10)
                .background(Grafito.field, in: RoundedRectangle(cornerRadius: 14))
                .onChange(of: manual) { _, _ in team.reviewed = true }
            if typed.valid.contains(where: { team.selected.contains($0) }) {
                Text(t("This email is also in the list. Remove it from this field to use the checkbox.",
                       "Ese correo ya está en la lista. Bórralo del campo para usar la casilla.")).foregroundStyle(Grafito.muted)
            }
            if !typed.invalid.isEmpty { Text(t("Check the email address.", "Revisa el correo que escribiste.")).foregroundStyle(Grafito.error) }
        }.padding(16).background(Grafito.card, in: RoundedRectangle(cornerRadius: 28))
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let saveError { Text(saveError).foregroundStyle(Grafito.error).fixedSize(horizontal: false, vertical: true) }
            if pendingInvite == nil && !inviteAddresses.isEmpty {
                if canCreateShared {
                    Text(t("Invitations appear in Imba. Members see only what’s shared from the day they join.",
                           "La invitación llega por Imba. Verán solo lo que se comparta desde que se unan."))
                }
                Text(t("Selected contacts are saved. AI can use them only with your permission.",
                       "Se guardan los contactos elegidos. La IA solo los usa si lo permites."))
                    .foregroundStyle(Grafito.muted)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Button(L10n.text("common.cancel")) { dismiss() }.buttonStyle(.plain)
                Spacer()
                if pendingInvite == nil {
                    Button(project == nil ? t("Save privately", "Guardar en privado") : t("Save", "Guardar")) { save() }
                        .buttonStyle(GrafitoAction(primary: !canCreateShared || inviteAddresses.isEmpty))
                        .disabled(!ready || !setupSessionIsCurrent || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !typed.invalid.isEmpty)
                }
                if project == nil && ready && setupSessionIsCurrent && (pendingInvite != nil || (canCreateShared && !inviteAddresses.isEmpty)) {
                    Button(inviteButtonTitle) {
                        if let pendingInvite { performInvite(pendingInvite, creating: false) }
                        else { proposeInvite() }
                    }.buttonStyle(GrafitoAction())
                        .disabled(!canCreateShared || inviteStoreFailed || !typed.invalid.isEmpty ||
                                  (pendingInvite == nil ? name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : pendingInvite!.retryable.isEmpty))
                }
            }.controlSize(.large).font(Grafito.font(14))
        }.font(Grafito.font(14))
    }

    private var keywords: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t("Other names used in meetings or emails, one per line", "Otros nombres que usan en reuniones o correos, uno por línea"))
            TextEditor(text: $aliases).font(Grafito.font(14)).frame(height: 72).overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
        }
    }
    private var directory: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t("Link saved contacts", "Vincular contactos guardados")).font(Grafito.font(16, .medium))
            Text(t("Linking a contact adds their addresses to the list above. Check who to invite there.",
                   "Al vincular un contacto, sus correos aparecen arriba. Marca ahí a quién invitar.")).font(Grafito.font(14))
            TextField(PublicUICopy.text("Search people", "Buscar personas"), text: $peopleSearch)
            let matches = ProjectSetupPeople.candidates(people, name: name, aliases: aliases, search: peopleSearch)
            if matches.isEmpty {
                Text(peopleSearch.isEmpty
                     ? PublicUICopy.text("No matching people yet. Search to see others.", "Aún no hay coincidencias. Busca para ver otras personas.")
                     : PublicUICopy.text("No people found.", "No se encontraron personas."))
                    .font(Grafito.font(13)).foregroundStyle(Grafito.muted)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(matches, id: \.id) { person in
                            Toggle(isOn: Binding(get: { selectedPeople.contains(person.id) }, set: { selected in
                                if selected { selectedPeople.insert(person.id) } else { selectedPeople.remove(person.id) }
                            })) {
                                VStack(alignment: .leading) {
                                    Text(person.name)
                                    if let email = person.emails.first { Text(email).font(Grafito.font(13)).foregroundStyle(Grafito.muted) }
                                }
                            }
                        }
                    }
                }.frame(maxHeight: 125)
            }
        }
    }

    private var repositories: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Text(PublicUICopy.text("GitHub repositories", "Repositorios de GitHub")).font(Grafito.font(16, .medium))
                Spacer()
                Button(repoLoaded ? PublicUICopy.text("Refresh list", "Actualizar lista")
                                  : PublicUICopy.text("Find repositories…", "Buscar repositorios…")) { lookupRepositories() }
                    .disabled(repoLoading)
            }
            Text(PublicUICopy.text("Uses your GitHub CLI sign-in to list up to 1,000 accessible repositories and their descriptions, default branches and languages. Selected links and details are saved locally and can be sent to AI when external content is allowed. Repository files are not read or shared.",
                                   "Usa la sesión de GitHub CLI para listar hasta 1.000 repositorios accesibles y sus descripciones, ramas principales y lenguajes. Los vínculos y detalles seleccionados se guardan localmente y pueden enviarse a la IA si se permite contenido externo. No se leen ni comparten archivos del repositorio."))
                .font(Grafito.font(13)).foregroundStyle(Grafito.muted)
            Toggle(PublicUICopy.text("Suggest repositories in future projects", "Sugerir repositorios en futuros proyectos"), isOn: $autoRepositories)
                .disabled(setupScope == "local")
            Text(PublicUICopy.text("When enabled, Imba-Context lists repositories when you open a new project; you still choose which links to save.", "Al activarlo, Imba-Context lista repositorios al abrir un proyecto nuevo; tú eliges qué vínculos guardar."))
                .font(Grafito.font(13)).foregroundStyle(Grafito.muted)
            if repoLoading { ProgressView().controlSize(.small) }
            if let repoError { Text(repoError).font(Grafito.font(13)).foregroundStyle(Grafito.error) }
            if repoLoaded && !repos.isEmpty {
                TextField(PublicUICopy.text("Search all listed repositories", "Buscar en todos los repositorios listados"), text: $repoSearch)
                let matches = SetupRepositoryLookup.visible(repos, name: name, aliases: aliases, search: repoSearch)
                if matches.isEmpty {
                    Text(repoSearch.isEmpty
                         ? PublicUICopy.text("No matching repositories. Search to see others.", "Sin coincidencias. Busca para ver otros repositorios.")
                         : PublicUICopy.text("No repositories found.", "No se encontraron repositorios."))
                        .font(Grafito.font(13)).foregroundStyle(Grafito.muted)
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
    }
    private func save() {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let confirmedLinks = links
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
                    try SetupMailStore().add(confirmedLinks, scope: setupScope, projectID: id)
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
                mailPeople: links,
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
