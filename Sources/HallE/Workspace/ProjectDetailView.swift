import SwiftUI
import AppKit

/// A project, in four places. Moved out of `WorkspaceDetailViews.swift` in
/// December 2026 when the eight sections became four tabs; the view keeps its
/// name and initialiser so the workspace detail switch is unchanged.
struct ProjectDetailView: View {
    let project: Project
    let model: WorkspaceViewModel
    @State private var tab: ProjectDetailTab = ProjectDetailTabStore.shared.load()
    @State private var showPreview = false
    @State private var showSharedTeam = false
    @State private var accountModel = AccountAgendaModel.shared

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(project.name).font(.largeTitle.weight(.semibold))
                        if let snapshot = model.snapshot(for: project) {
                            Text(snapshot.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                    if let projectURL = ProjectContextEngineClient.projectFileURL(for: project.name) {
                        Button { NSWorkspace.shared.open(projectURL) } label: {
                            Label(PublicUICopy.text("Project file", "Archivo del proyecto"), systemImage: "doc.richtext")
                        }.buttonStyle(.bordered)
                    } else if let contextURL = ProjectContextEngineClient.contextFileURL(for: project.name) {
                        Button { NSWorkspace.shared.open(contextURL) } label: {
                            Label(PublicUICopy.text("Project file", "Archivo del proyecto"), systemImage: "doc.text")
                        }.buttonStyle(.bordered)
                    }
                    Button { showPreview = true } label: {
                        Label(PublicUICopy.text("Export context", "Exportar contexto"),
                              systemImage: "square.and.arrow.up")
                    }.buttonStyle(.bordered)
                    if accountModel.sharedProjectsUIEnabled {
                        Button { showSharedTeam = true } label: {
                            Label(PublicUICopy.text("Team", "Equipo"), systemImage: "person.2")
                        }.buttonStyle(.bordered)
                    }
                }
                Picker(PublicUICopy.text("Project section", "Sección del proyecto"), selection: $tab) {
                    ForEach(ProjectDetailTab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }.padding(20)
            Divider()
            content
        }
        .onChange(of: tab) { _, value in ProjectDetailTabStore.shared.save(value) }
        .sheet(isPresented: $showPreview) {
            ChatGPTPrivacyPreview(project: project, documents: model.appState.vaultDocuments,
                                  actions: model.actionItems)
        }
        .sheet(isPresented: $showSharedTeam) {
            VStack(spacing: 0) {
                HStack {
                    Text(project.name).font(.headline)
                    Spacer()
                    Button(PublicUICopy.text("Close", "Cerrar")) { showSharedTeam = false }
                }
                .padding()
                Divider()
                ScrollView {
                    SharedProjectTeamPanel(project: project)
                        .padding(20)
                }
            }
            .frame(minWidth: 560, minHeight: 540)
        }
    }

    @ViewBuilder private var content: some View {
        switch tab {
        case .overview: ProjectOverviewDashboard(project: project, model: model)
        case .recordings: ProjectRecordingsView(project: project, model: model)
        case .knowledge: ProjectKnowledgeView(project: project, model: model)
        case .settings: ProjectSettingsView(project: project, model: model)
        }
    }
}

/// Everything recorded or written for this project: scheduled meetings, the
/// recordings kept after they ended, and the notes that cite the project.
struct ProjectRecordingsView: View {
    let project: Project
    let model: WorkspaceViewModel

    private var documents: [VaultDocument] {
        model.appState.vaultDocuments.filter { AliasStore.shared.references($0.project, project: project) }
    }

    var body: some View {
        let index = model.projectMeetings
        let meetings = (index.events[project.id] ?? []).sorted { $0.startTs > $1.startTs }
        let archived = (index.archived[project.id] ?? []).sorted { $0.startedAt > $1.startedAt }
        let notes = documents
        if meetings.isEmpty && archived.isEmpty && notes.isEmpty {
            HalleEmptyState(symbol: "waveform",
                            title: PublicUICopy.text("Nothing recorded yet", "Aún no hay nada grabado"),
                            detail: PublicUICopy.text("Meetings, transcripts and notes for this project appear here.",
                                                      "Aquí aparecerán las reuniones, transcripciones y notas de este proyecto."))
        } else {
            List {
                if !meetings.isEmpty {
                    Section(PublicUICopy.text("Meetings", "Reuniones")) {
                        ForEach(meetings) { event in
                            EventRowView(event: event) { model.selection = .meeting($0.dedupKey) }
                        }
                    }
                }
                if !archived.isEmpty {
                    Section(PublicUICopy.text("Recordings", "Grabaciones")) {
                        ForEach(archived) { session in
                            Button { model.selection = .recording(session.id) } label: {
                                HStack {
                                    Label(session.eventTitle, systemImage: session.isTextOnly ? "text.alignleft" : "waveform")
                                    Spacer()
                                    Text(session.startedAt, style: .date).foregroundStyle(.secondary)
                                }
                            }.buttonStyle(.plain)
                        }
                    }
                }
                if !notes.isEmpty {
                    Section(PublicUICopy.text("Notes", "Notas")) {
                        ForEach(notes) { document in
                            Button { model.selection = .document(document.path) } label: {
                                VStack(alignment: .leading) {
                                    Text(document.title)
                                    Text(document.path).font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }
}

/// How the project is named, matched and — when an account is connected —
/// synchronised. `ProjectSyncStatusView` renders nothing without an account,
/// so this stays a plain naming screen until there is one.
struct ProjectSettingsView: View {
    let project: Project
    let model: WorkspaceViewModel
    @State private var editing = false
    @State private var accountModel = AccountAgendaModel.shared
    @State private var savedRepositories: [SetupRepositoryLink] = []
    @State private var repositoryError: String?
    @State private var repositoryRequests: [String: UUID] = [:]
    @State private var savedMailPeople: [SetupMailLink] = []
    @State private var mailPeopleError: String?
    @State private var loadedLinksScope = ""
    @State private var loadedLinksProject = ""

    private var linksAreCurrent: Bool {
        loadedLinksScope == (accountModel.partition ?? "local") && loadedLinksProject == project.id
    }

    var body: some View {
        Form {
            Section {
                LabeledContent(PublicUICopy.text("Name", "Nombre"), value: project.name)
                Button(PublicUICopy.text("Edit name and keywords…", "Editar nombre y palabras clave…")) { editing = true }
            }
            Section(PublicUICopy.text("Matching rules", "Reglas de coincidencia")) {
                if project.aliases.isEmpty {
                    Text(PublicUICopy.text("No keywords yet. Meetings are assigned by hand.",
                                           "Aún no hay palabras clave. Las reuniones se asignan a mano."))
                        .foregroundStyle(.secondary)
                }
                ForEach(project.aliases, id: \.self) { alias in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(alias.text)
                            Text(ProjectDetailCopy.aliasKind(alias.kind)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        // Normal is what the editor creates; only a keyword that
                        // was weighted differently is worth a pill.
                        if alias.strength != .normal {
                            HalleStatusBadge(text: ProjectDetailCopy.aliasStrength(alias.strength))
                        }
                    }
                }
            }
            if linksAreCurrent && (!savedMailPeople.isEmpty || mailPeopleError != nil) {
                Section(PublicUICopy.text("People selected from Gmail", "Personas seleccionadas de Gmail")) {
                    if let mailPeopleError { Text(mailPeopleError).foregroundStyle(.red) }
                    ForEach(savedMailPeople, id: \.person.id) { link in
                        HStack {
                            Text(link.person.email)
                            Spacer()
                            Button(PublicUICopy.text("Remove email link", "Quitar vínculo de correo")) {
                                removeMailPerson(link)
                            }
                        }
                    }
                    Text(PublicUICopy.text("When external AI content is enabled, project context can include these addresses and addresses from linked directory contacts. Manage project membership in Team.",
                                           "Si permites contenido externo para la IA, el contexto puede incluir estas direcciones y las de contactos vinculados del directorio. Administra los miembros en Equipo."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section(PublicUICopy.text("Saved repository links", "Vínculos a repositorios guardados")) {
                if linksAreCurrent, let repositoryError { Text(repositoryError).foregroundStyle(.red) }
                if linksAreCurrent && savedRepositories.isEmpty && repositoryError == nil {
                    Text(PublicUICopy.text("No repository links saved for this project.", "No hay vínculos a repositorios guardados para este proyecto."))
                        .foregroundStyle(.secondary)
                }
                ForEach(linksAreCurrent ? savedRepositories : [], id: \.repository.id) { link in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            if let url = URL(string: link.repository.url) { Link(link.repository.nameWithOwner, destination: url) }
                            Spacer()
                            Button(PublicUICopy.text("Load GitHub details", "Cargar detalles de GitHub")) { loadRepositoryDetails(link) }
                                .disabled(accountModel.account?.expired != false || repositoryRequests[link.repository.id] != nil)
                            Button(PublicUICopy.text("Remove", "Quitar")) { removeRepository(link) }
                        }
                        if let details = link.metadata {
                            if let description = details.description { Text(description) }
                            if let branch = details.defaultBranch { Text("\(PublicUICopy.text("Default branch", "Rama principal")): \(branch)").font(.caption) }
                            if let language = details.language { Text("\(PublicUICopy.text("Language", "Lenguaje")): \(language)").font(.caption) }
                            Text("GitHub · \(details.fetchedAt.formatted())").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Text(PublicUICopy.text("Load details reads the selected repository's description, default branch and language using GitHub CLI. Saved details can be sent to AI when external content is allowed. No files are read or membership granted. Remove deletes the local link and details.",
                                       "Cargar detalles lee la descripción, rama principal y lenguaje del repositorio seleccionado mediante GitHub CLI. Los detalles guardados pueden enviarse a la IA si se permite contenido externo. No se leen archivos ni se concede membresía. Quitar elimina el vínculo y los detalles locales."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if AccountAgendaModel.shared.projectSyncStatus != .off {
                Section(PublicUICopy.text("Account", "Cuenta")) {
                    ProjectSyncStatusView(model: AccountAgendaModel.shared) { model.refreshDirectory() }
                }
            }
            if accountModel.sharedProjectsUIEnabled {
                Section(PublicUICopy.text("Shared project", "Proyecto compartido")) {
                    SharedProjectTeamPanel(project: project)
                }
            }
        }
        .formStyle(.grouped)
        .task(id: "\(accountModel.partition ?? "local")|\(project.id)") {
            repositoryRequests = [:]
            do {
                savedRepositories = try SetupRepositoryStore().links(scope: accountModel.partition ?? "local", projectID: project.id)
                repositoryError = nil
            } catch {
                savedRepositories = []
                repositoryError = error.localizedDescription
            }
            do {
                savedMailPeople = try SetupMailStore().links(scope: accountModel.partition ?? "local", projectID: project.id)
                mailPeopleError = nil
            } catch {
                savedMailPeople = []
                mailPeopleError = error.localizedDescription
            }
            loadedLinksScope = accountModel.partition ?? "local"
            loadedLinksProject = project.id
        }
        .sheet(isPresented: $editing) {
            ProjectEditorView(project: project) { model.refreshDirectory(); editing = false }
        }
    }

    private func loadRepositoryDetails(_ link: SetupRepositoryLink) {
        guard let account = accountModel.account, !account.expired, let scope = accountModel.partition,
              linksAreCurrent else { return }
        let projectID = project.id, repo = link.repository, request = UUID()
        repositoryRequests[repo.id] = request
        repositoryError = nil
        Task { @MainActor in
            do {
                let metadata = try await Task.detached(priority: .userInitiated) {
                    try SetupRepositoryMetadataLookup().fetch(repo)
                }.value
                guard accountModel.account == account, accountModel.partition == scope,
                      project.id == projectID, repositoryRequests[repo.id] == request else { return }
                try SetupRepositoryStore().setMetadata(metadata, scope: scope, projectID: projectID, repositoryID: repo.id)
                savedRepositories = try SetupRepositoryStore().links(scope: scope, projectID: projectID)
            } catch {
                if accountModel.account == account && accountModel.partition == scope && repositoryRequests[repo.id] == request {
                    repositoryError = error.localizedDescription
                }
            }
            if repositoryRequests[repo.id] == request { repositoryRequests[repo.id] = nil }
        }
    }

    private func removeMailPerson(_ link: SetupMailLink) {
        let scope = accountModel.partition ?? "local"
        guard linksAreCurrent, link.scope == scope, link.projectID == project.id else { return }
        do {
            let store = SetupMailStore()
            try store.remove(link)
            savedMailPeople = try store.links(scope: scope, projectID: project.id)
            mailPeopleError = nil
        } catch { mailPeopleError = error.localizedDescription }
    }

    private func removeRepository(_ link: SetupRepositoryLink) {
        guard linksAreCurrent else { return }
        let scope = accountModel.partition ?? "local"
        repositoryRequests[link.repository.id] = nil
        do {
            try SetupRepositoryStore().remove(scope: scope, projectID: project.id, repositoryID: link.repository.id)
            savedRepositories = try SetupRepositoryStore().links(scope: scope, projectID: project.id)
            repositoryError = nil
        } catch { repositoryError = error.localizedDescription }
    }
}
