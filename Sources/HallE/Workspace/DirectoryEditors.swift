import SwiftUI
import AppKit

/// Creating a project is a short guided setup — only the name is required —
/// and editing one stays the single small form it was. Both save through the
/// same paths: private save, or create-and-invite with its recoverable draft.
struct ProjectEditorView: View {
    /// The five questions of a new project, in order.
    enum SetupStep: Int, CaseIterable, Identifiable {
        case name, place, people, work, review
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .name: PublicUICopy.text("Name", "Nombre")
            case .place: PublicUICopy.text("Area", "Área")
            case .people: PublicUICopy.text("People", "Personas")
            case .work: PublicUICopy.text("Work", "Trabajo")
            case .review: PublicUICopy.text("Review", "Revisar")
            }
        }
    }
    @State private var step: SetupStep = .name
    @State private var area = ""
    @State private var phrase = ""
    @State private var goal = ""
    @State private var domain = ""
    @State private var logo: NSImage?
    @State private var repositoryLink = ""
    @State private var repositoryLinkError: String?
    @State private var manualRepos: [SetupRepository] = []
    private var isSetup: Bool { project == nil }
    private var chosenRepos: [SetupRepository] {
        let listed = repos.filter { selectedRepos.contains($0.id) }
        return listed + manualRepos.filter { manual in !listed.contains { $0.id == manual.id } }
    }
    /// A company domain as the classifier stores it: `estudiosur.cl`.
    static func cleanDomain(_ value: String) -> String? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        for prefix in ["https://", "http://", "www."] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-.")
        guard text.count >= 4, text.count <= 253, text.contains("."), !text.hasPrefix("."), !text.hasSuffix("."),
              !text.contains(".."), text.unicodeScalars.allSatisfy(allowed.contains), !sharedMailDomains.contains(text) else { return nil }
        return text
    }
    /// Mail providers anyone can have an address at. As a project's domain they would pull
    /// every meeting with a Gmail guest into it, so they are never accepted.
    static let sharedMailDomains: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com", "yahoo.com", "yahoo.es",
        "icloud.com", "me.com", "mac.com", "proton.me", "protonmail.com", "aol.com", "gmx.com", "zoho.com",
    ]
    private var domainIsInvalid: Bool {
        !domain.trimmingCharacters(in: .whitespaces).isEmpty && Self.cleanDomain(domain) == nil
    }
    private func setupAliases(_ keywords: [ProjectAlias]) -> [ProjectAlias] {
        guard isSetup, let clean = Self.cleanDomain(domain),
              !keywords.contains(where: { $0.kind == .domain && $0.text == clean }) else { return keywords }
        return keywords + [ProjectAlias(clean, .domain, .normal)]
    }
    /// What only the map keeps about a project. Local to this Mac.
    private func saveSetupDetails(projectID: String) {
        guard isSetup else { return }
        let store = AtlasStore.shared
        store.setArea(area, for: projectID)
        store.setPhrase(phrase, for: projectID)
        store.setGoal(goal, for: projectID)
        if let logo { try? store.setLogo(logo, for: projectID) }
    }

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
                        if isSetup { setupHeader; setupStep }
                        else { heading; keywords }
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
            if isSetup { AtlasHairline() }
            actions.padding(.horizontal, 24).padding(.vertical, isSetup ? 12 : 15)
                .background(isSetup ? Atlas.top : Grafito.background)
        }
        .background(isSetup ? AnyShapeStyle(Atlas.background)
                            : AnyShapeStyle(LinearGradient(colors: [Grafito.top, Grafito.background], startPoint: .top, endPoint: .center)))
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
            // Nobody is ever pre-selected to be invited: suggestions start unticked.
            team.reviewed = true
            naming = pendingInvite == nil
        }
    }

    // MARK: - Guided setup

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var setupHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                if let logo = Grafito.logo {
                    Image(nsImage: logo).resizable().scaledToFit().frame(width: 58, height: 20).accessibilityLabel("Imba")
                }
                Spacer()
                Text(t("New project · step \(step.rawValue + 1) of \(SetupStep.allCases.count)",
                       "Nuevo proyecto · paso \(step.rawValue + 1) de \(SetupStep.allCases.count)"))
                    .font(Atlas.font(12)).foregroundStyle(Atlas.faint)
            }
            HStack(spacing: 6) {
                ForEach(SetupStep.allCases) { item in
                    Button { if !cleanName.isEmpty || item == .name { step = item } } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(item.rawValue <= step.rawValue ? Atlas.accent : Atlas.lineStrong).frame(height: 3)
                            Text(item.title).font(Atlas.font(11, item == step ? .medium : .regular))
                                .foregroundStyle(item == step ? Atlas.text : Atlas.faint)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(item == step ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder private var setupStep: some View {
        switch step {
        case .name: setupName
        case .place: setupPlace
        case .people: setupPeople
        case .work: setupWork
        case .review: setupReview
        }
    }

    private func question(_ title: String, _ detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(Atlas.font(21, .medium))
            if let detail { Text(detail).font(Atlas.font(13)).foregroundStyle(Atlas.dim).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func labelled<Content: View>(_ label: String, optional: Bool = true, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(label).font(Atlas.font(12.5, .medium))
                if optional { Text(t("optional", "opcional")).font(Atlas.font(11.5)).foregroundStyle(Atlas.faint) }
            }
            content()
        }
    }

    private var setupName: some View {
        VStack(alignment: .leading, spacing: 18) {
            question(t("What’s your project called?", "¿Cómo se llama tu proyecto?"),
                     t("It is the only thing needed. Everything else can wait.", "Es lo único necesario. Todo lo demás puede esperar."))
            TextField(t("For example, Estudio Sur", "Por ejemplo, Estudio Sur"), text: $name)
                .textFieldStyle(.plain).font(Atlas.font(16)).padding(.horizontal, 12).frame(height: 40).focused($naming)
                .background(Atlas.field, in: RoundedRectangle(cornerRadius: Atlas.boxRadius))
                .overlay(RoundedRectangle(cornerRadius: Atlas.boxRadius).stroke(naming ? Atlas.accent : Color.clear))
                .accessibilityLabel(t("Project name", "Nombre del proyecto"))
            labelled(t("Logo", "Logo")) {
                HStack(spacing: 12) {
                    AtlasLogo(name: cleanName.isEmpty ? "?" : cleanName, image: logo, size: 44)
                    Button(logo == nil ? t("Choose an image…", "Elegir imagen…") : t("Change image…", "Cambiar imagen…")) { chooseSetupLogo() }
                        .buttonStyle(AtlasButtonStyle())
                    if logo != nil {
                        Button(t("Remove", "Quitar")) { logo = nil }.buttonStyle(AtlasButtonStyle(kind: .ghost))
                    }
                }
                Text(t("Without a logo, the project shows its initials.", "Sin logo, el proyecto muestra sus iniciales."))
                    .font(Atlas.font(12)).foregroundStyle(Atlas.faint)
            }
            labelled(t("Other names it goes by", "Otros nombres con los que lo llaman")) {
                TextEditor(text: $aliases).font(Atlas.font(13)).scrollContentBackground(.hidden).padding(6).frame(height: 64)
                    .background(Atlas.field, in: RoundedRectangle(cornerRadius: Atlas.controlRadius))
                    .accessibilityLabel(t("Other names", "Otros nombres"))
                Text(t("One per line, as they appear in meetings or emails. For example: ESur, Sur Studio.",
                       "Uno por línea, como aparecen en reuniones o correos. Por ejemplo: ESur, Sur Studio."))
                    .font(Atlas.font(12)).foregroundStyle(Atlas.faint)
            }
        }
    }

    private var setupPlace: some View {
        VStack(alignment: .leading, spacing: 18) {
            question(t("Where does it belong?", "¿Dónde encaja?"),
                     t("Areas group your projects on the map. You decide what they are.",
                       "Las áreas agrupan tus proyectos en el mapa. Tú decides cuáles son."))
            labelled(t("Area", "Área")) {
                let areas = AtlasStore.shared.data.areas
                if !areas.isEmpty {
                    FlowChips(items: areas, selected: area) { area = area == $0 ? "" : $0 }
                }
                AtlasField(prompt: areas.isEmpty ? t("For example, Clients", "Por ejemplo, Clientes")
                                                 : t("Or write a new one", "O escribe una nueva"), text: $area)
            }
            labelled(t("In one sentence, what is it?", "En una frase, ¿qué es?")) {
                AtlasField(prompt: t("For example, booking site for a boutique hotel", "Por ejemplo, sitio de reservas para un hotel boutique"), text: $phrase)
            }
            labelled(t("What is the goal right now?", "¿Cuál es la meta ahora?")) {
                AtlasField(prompt: t("For example, launch the pilot in March", "Por ejemplo, lanzar el piloto en marzo"), text: $goal)
            }
        }
    }

    private var setupPeople: some View {
        VStack(alignment: .leading, spacing: 18) {
            question(t("Who do you work with on it?", "¿Con quién trabajas en esto?"),
                     canCreateShared
                        ? t("Tick only who you want to invite. Nobody is invited unless you confirm it in the last step.",
                            "Marca solo a quien quieras invitar. Nadie recibe una invitación si no lo confirmas en el último paso.")
                        : t("Their meetings will be recognised as part of this project. Nobody is invited.",
                            "Sus reuniones se reconocerán como parte de este proyecto. No se invita a nadie."))
            VStack(alignment: .leading, spacing: 10) {
                TeamPicker(name: name, aliases: aliases, repositories: chosenRepos.map(\.nameWithOwner),
                           saved: suggestedContacts, choice: $team)
                AtlasField(prompt: t("Add an email, e.g. ana@example.com", "Agrega un correo, por ejemplo ana@ejemplo.cl"), text: $manual)
                    .onChange(of: manual) { _, _ in team.reviewed = true }
                if typed.valid.contains(where: { team.selected.contains($0) }) {
                    Text(t("This email is also in the list. Remove it from this field to use the checkbox.",
                           "Ese correo ya está en la lista. Bórralo del campo para usar la casilla.")).font(Atlas.font(12)).foregroundStyle(Atlas.dim)
                }
                if !typed.invalid.isEmpty {
                    Text(t("Check the email address.", "Revisa el correo que escribiste.")).font(Atlas.font(12)).foregroundStyle(Grafito.error)
                }
            }
            labelled(t("Their company’s domain", "Dominio de su empresa")) {
                AtlasField(prompt: t("For example, estudiosur.cl", "Por ejemplo, estudiosur.cl"), text: $domain)
                Text(domainIsInvalid ? t("Write the company’s own domain, like estudiosur.cl. Shared mail services such as gmail.com don’t work here.",
                                         "Escribe el dominio propio de la empresa, como estudiosur.cl. Los correos compartidos como gmail.com no sirven aquí.")
                                     : t("Meetings with people from that domain will count towards this project, and can be assigned to it automatically.",
                                         "Las reuniones con personas de ese dominio contarán para este proyecto y pueden quedar asignadas a él automáticamente."))
                    .fixedSize(horizontal: false, vertical: true)
                    .font(Atlas.font(12)).foregroundStyle(domainIsInvalid ? Grafito.error : Atlas.faint)
            }
            if !people.isEmpty {
                DisclosureGroup {
                    directory.padding(.top, 8)
                } label: { Text(t("Link contacts you already saved", "Vincular contactos que ya guardaste")).font(Atlas.font(12.5)).foregroundStyle(Atlas.dim) }
            }
        }
    }

    private var setupWork: some View {
        VStack(alignment: .leading, spacing: 18) {
            question(t("Where does the work live?", "¿Dónde vive el trabajo?"),
                     t("Paste the project’s GitHub link if it has one. Only the link is saved; no files are read.",
                       "Pega el enlace de GitHub del proyecto si tiene uno. Solo se guarda el enlace; no se leen archivos."))
            labelled("GitHub") {
                HStack(spacing: 6) {
                    AtlasField(prompt: "github.com/usuario/repositorio", text: $repositoryLink) { addRepositoryLink() }
                    Button(t("Add", "Agregar")) { addRepositoryLink() }.buttonStyle(AtlasButtonStyle())
                        .disabled(repositoryLink.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let repositoryLinkError { Text(repositoryLinkError).font(Atlas.font(12)).foregroundStyle(Grafito.error) }
                ForEach(chosenRepos) { repo in
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Atlas.accent)
                        Text(repo.nameWithOwner).font(Atlas.font(13))
                        Spacer()
                        Button { manualRepos.removeAll { $0.id == repo.id }; selectedRepos.remove(repo.id) } label: {
                            Image(systemName: "xmark").font(.system(size: 9))
                        }
                        .buttonStyle(.plain).foregroundStyle(Atlas.faint)
                        .accessibilityLabel(t("Remove this repository", "Quitar este repositorio"))
                    }
                }
            }
            DisclosureGroup {
                repositories.padding(.top, 4)
            } label: { Text(t("Choose from my GitHub account instead", "Elegir desde mi cuenta de GitHub")).font(Atlas.font(12.5)).foregroundStyle(Atlas.dim) }
            Text(t("Folders, notes and conversations (ChatGPT, WhatsApp, Codex) are added afterwards, from the project’s settings.",
                   "Las carpetas, notas y conversaciones (ChatGPT, WhatsApp, Codex) se agregan después, desde los ajustes del proyecto."))
                .font(Atlas.font(12)).foregroundStyle(Atlas.faint).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var setupReview: some View {
        let inviting = canCreateShared ? inviteAddresses : []
        let keywords = aliases.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 16) {
            question(t("Does this look right?", "¿Está todo bien?"),
                     t("Nothing has been created or sent yet.", "Aún no se ha creado ni enviado nada."))
            VStack(alignment: .leading, spacing: 0) {
                reviewRow(t("Project", "Proyecto"), cleanName, step: .name)
                if !keywords.isEmpty { reviewRow(t("Other names", "Otros nombres"), keywords.joined(separator: ", "), step: .name) }
                reviewRow(t("Logo", "Logo"), logo == nil ? t("Initials", "Iniciales") : t("Image chosen", "Imagen elegida"), step: .name)
                reviewRow(t("Area", "Área"), area.trimmingCharacters(in: .whitespaces).isEmpty ? "—" : area, step: .place)
                if !phrase.trimmingCharacters(in: .whitespaces).isEmpty { reviewRow(t("In one sentence", "En una frase"), phrase, step: .place) }
                if !goal.trimmingCharacters(in: .whitespaces).isEmpty { reviewRow(t("Goal", "Meta"), goal, step: .place) }
                if let clean = Self.cleanDomain(domain) { reviewRow(t("Company domain", "Dominio de la empresa"), clean, step: .people) }
                reviewRow("GitHub", chosenRepos.isEmpty ? "—" : chosenRepos.map(\.nameWithOwner).joined(separator: ", "), step: .work)
            }
            .background(Atlas.card, in: RoundedRectangle(cornerRadius: Atlas.boxRadius))
            .overlay(RoundedRectangle(cornerRadius: Atlas.boxRadius).strokeBorder(Atlas.line, lineWidth: 1))
            VStack(alignment: .leading, spacing: 8) {
                AtlasSectionLabel(text: inviting.isEmpty ? t("Invitations", "Invitaciones")
                                                         : t("Will be invited if you choose “Create and invite”", "Se invitará si eliges «Crear e invitar»"))
                if inviting.isEmpty {
                    Text(inviteAddresses.isEmpty
                         ? t("Nobody will be invited. The project stays private to you.", "No se invitará a nadie. El proyecto queda privado para ti.")
                         : t("The contacts are saved, and nobody is invited: sharing is not available for this account yet.",
                             "Los contactos se guardan y no se invita a nadie: compartir aún no está disponible para esta cuenta."))
                        .font(Atlas.font(13)).foregroundStyle(Atlas.dim).fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(inviting, id: \.self) { email in
                        HStack(spacing: 8) {
                            Image(systemName: "envelope").font(.system(size: 11)).foregroundStyle(Atlas.faint)
                            Text(email).font(Atlas.font(13)).textSelection(.enabled)
                        }
                    }
                    Text(t("Access: only what is shared from the day they join. Earlier meetings stay private.",
                           "Acceso: solo lo que se comparta desde el día en que se unan. Las reuniones anteriores siguen privadas."))
                        .font(Atlas.font(12)).foregroundStyle(Atlas.dim).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(t("Area, logo, sentence and goal are kept on this Mac only.", "El área, el logo, la frase y la meta se guardan solo en este Mac."))
                .font(Atlas.font(12)).foregroundStyle(Atlas.faint)
        }
    }

    private func reviewRow(_ label: String, _ value: String, step target: SetupStep) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(label).font(Atlas.font(12)).foregroundStyle(Atlas.faint).frame(width: 130, alignment: .leading)
                Text(value).font(Atlas.font(13)).frame(maxWidth: .infinity, alignment: .leading).lineLimit(3)
                Button(t("Change", "Cambiar")) { step = target }.buttonStyle(.plain).font(Atlas.font(12)).foregroundStyle(Atlas.accentText)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            AtlasHairline()
        }
    }

    private func addRepositoryLink() {
        guard let parsed = AtlasLogic.parseGitHub(repositoryLink) else {
            repositoryLinkError = t("Paste a link like github.com/user/repository.", "Pega un enlace como github.com/usuario/repositorio.")
            return
        }
        let repo = SetupRepository(nameWithOwner: parsed.nameWithOwner, url: parsed.url, isPrivate: false)
        if !chosenRepos.contains(where: { $0.id == repo.id }) { manualRepos.append(repo) }
        repositoryLink = ""; repositoryLinkError = nil
    }

    private func chooseSetupLogo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let image = NSImage(contentsOf: url) else { return }
        logo = image
    }

    private var setupNavigation: some View {
        HStack {
            Button(L10n.text("common.cancel")) { dismiss() }.buttonStyle(AtlasButtonStyle(kind: .ghost))
            Spacer()
            if step != .name {
                Button(t("Back", "Atrás")) { step = SetupStep(rawValue: step.rawValue - 1) ?? .name }.buttonStyle(AtlasButtonStyle())
            }
            if step != .review {
                if step != .work {
                    Button(t("Skip to review", "Ir a revisar")) { step = .review }.buttonStyle(AtlasButtonStyle(kind: .ghost))
                        .disabled(cleanName.isEmpty || !typed.invalid.isEmpty || domainIsInvalid)
                }
                Button(t("Continue", "Continuar")) { step = SetupStep(rawValue: step.rawValue + 1) ?? .review }
                    // On the GitHub step, Return adds the link being typed instead of moving on.
                    .buttonStyle(AtlasButtonStyle(kind: .primary)).keyboardShortcut(step == .work ? nil : KeyboardShortcut.defaultAction)
                    .disabled(cleanName.isEmpty || !typed.invalid.isEmpty || domainIsInvalid)
            }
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
            if pendingInvite == nil && !inviteAddresses.isEmpty && (!isSetup || step == .review) {
                if canCreateShared {
                    Text(t("Invitations appear in Imba. Members see only what’s shared from the day they join.",
                           "La invitación llega por Imba. Verán solo lo que se comparta desde que se unan."))
                }
                Text(t("Selected contacts are saved. AI can use them only with your permission.",
                       "Se guardan los contactos elegidos. La IA solo los usa si lo permites."))
                    .foregroundStyle(Grafito.muted)
            }
            if isSetup && pendingInvite == nil && step != .review { setupNavigation } else {
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Button(L10n.text("common.cancel")) { dismiss() }.buttonStyle(.plain)
                Spacer()
                if isSetup && pendingInvite == nil {
                    Button(t("Back", "Atrás")) { step = .work }.buttonStyle(AtlasButtonStyle())
                }
                if pendingInvite == nil {
                    Button(project == nil ? t("Save privately", "Guardar en privado") : t("Save", "Guardar")) { save() }
                        .buttonStyle(GrafitoAction(primary: !canCreateShared || inviteAddresses.isEmpty))
                        .disabled(!ready || !setupSessionIsCurrent || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !typed.invalid.isEmpty || domainIsInvalid)
                }
                if project == nil && ready && setupSessionIsCurrent && (pendingInvite != nil || (canCreateShared && !inviteAddresses.isEmpty)) {
                    Button(inviteButtonTitle) {
                        if let pendingInvite { performInvite(pendingInvite, creating: false) }
                        else { proposeInvite() }
                    }.buttonStyle(GrafitoAction())
                        .disabled(!canCreateShared || inviteStoreFailed || !typed.invalid.isEmpty || domainIsInvalid ||
                                  (pendingInvite == nil ? name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : pendingInvite!.retryable.isEmpty))
                }
            }.controlSize(.large).font(Grafito.font(14))
            }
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
                try AliasStore.shared.updateThrowing(Project(id: id, name: clean, aliases: setupAliases(preserved), isArchived: project?.isArchived ?? false))
                try await ProjectAssignmentStore.shared.refreshDisplayName(projectID: id, previousName: project?.name)
                if project == nil {
                    guard setupSessionIsCurrent else { throw AccountAgendaError.session }
                    try PeopleStore.shared.linkPeople(selectedPeople, to: id)
                    try SetupMailStore().add(confirmedLinks, scope: setupScope, projectID: id)
                    try SetupRepositoryStore().add(chosenRepos, scope: setupScope, projectID: id)
                    saveSetupDetails(projectID: id)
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
                project: Project(id: id, name: clean, aliases: setupAliases(entries)),
                accountProjectID: UUID().uuidString.lowercased(), peopleIDs: selectedPeople.sorted(),
                mailPeople: links,
                repositories: chosenRepos,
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
                saveSetupDetails(projectID: draft.project.id)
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

/// Wrapping chips for a short list of choices (the person's areas).
private struct FlowChips: View {
    let items: [String]
    let selected: String
    let onTap: (String) -> Void
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(items, id: \.self) { item in
                let active = item.caseInsensitiveCompare(selected.trimmingCharacters(in: .whitespaces)) == .orderedSame
                Button { onTap(item) } label: {
                    Text(item).font(Atlas.font(12.5, active ? .medium : .regular)).lineLimit(1)
                        .foregroundStyle(active ? Atlas.accentText : Atlas.text)
                        .padding(.horizontal, 10).frame(height: 26).frame(maxWidth: .infinity)
                        .background(active ? Atlas.accent.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: Atlas.controlRadius))
                        .overlay(RoundedRectangle(cornerRadius: Atlas.controlRadius).strokeBorder(active ? Atlas.accent : Atlas.lineStrong, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }
}
