import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The project sheet that slides in beside the map or the table. No technical
/// content: what the project is, what happened, what is pending, where its code
/// and documents live, and what it is connected to. Technical settings are one
/// discreet link away.
struct AtlasProjectSheet: View {
    let project: Project
    let stats: AtlasProject
    let board: AtlasBoard
    let model: WorkspaceViewModel
    let onClose: () -> Void
    let onSelectProject: (String) -> Void
    @State private var repositoryInput = ""
    @State private var addingRepository = false
    @State private var showAllMeetings = false
    @State private var showSettings = false
    @State private var editing = false
    @State private var logoError: String?
    @State private var fetchingLogo = false
    @State private var phrase = ""
    @FocusState private var phraseFocused: Bool

    private var store: AtlasStore { board.store }
    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }
    private var locale: Locale { AppLanguageStore.shared.locale }

    var body: some View {
        VStack(spacing: 0) {
            header
            AtlasHairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    numbers
                    summary
                    meetings
                    pending
                    github
                    documents
                    connections
                    Button { showSettings = true } label: {
                        Label(t("Project settings", "Ajustes del proyecto"), systemImage: "slider.horizontal.3")
                            .font(Atlas.font(12)).foregroundStyle(Atlas.faint)
                    }
                    .buttonStyle(.plain)
                    .help(t("Sources, AI and sharing options", "Fuentes, IA y opciones para compartir"))
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: Atlas.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(Atlas.top)
        .overlay(alignment: .leading) { Rectangle().fill(Atlas.lineStrong).frame(width: 1) }
        .font(Atlas.font(13)).foregroundStyle(Atlas.text).tint(Atlas.accent)
        .onAppear { phrase = store.meta(project.id).phrase ?? "" }
        .onChange(of: project.id) { _, id in
            phrase = store.meta(id).phrase ?? ""
            showAllMeetings = false; addingRepository = false; repositoryInput = ""; logoError = nil
            board.clearRepositoryError()
        }
        .sheet(isPresented: $showSettings) {
            VStack(spacing: 0) {
                HStack {
                    Text(project.name).font(Atlas.font(14, .medium))
                    Spacer()
                    Button(t("Done", "Listo")) { showSettings = false }.keyboardShortcut(.defaultAction)
                }.padding(12)
                Divider()
                ProjectDetailView(project: project, model: model)
            }
            .frame(width: 880, height: 640)
            .environment(\.locale, locale)
        }
        .sheet(isPresented: $editing) {
            ProjectEditorView(project: project) { model.refreshDirectory(); editing = false }
                .environment(\.locale, locale)
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Menu {
                    Button(t("Choose an image…", "Elegir imagen…")) { chooseLogo() }
                    if let link = board.repositories[project.id]?.first {
                        Button(t("Use the GitHub image", "Usar la imagen de GitHub")) { fetchGitHubLogo(link) }
                    }
                    if store.meta(project.id).logo != nil {
                        Divider()
                        Button(t("Remove logo", "Quitar logo"), role: .destructive) { store.removeLogo(for: project.id) }
                    }
                } label: {
                    AtlasLogo(name: project.name, image: store.logo(for: project.id), size: 44)
                        .overlay { if fetchingLogo { ProgressView().controlSize(.small) } }
                }
                .atlasMenu()
                .help(t("Change logo", "Cambiar logo"))
                .accessibilityLabel(t("Change logo", "Cambiar logo"))
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.name).font(Atlas.font(17, .medium)).lineLimit(2)
                    Text(activityLine).font(Atlas.font(12)).foregroundStyle(Atlas.dim).lineLimit(2)
                }
                Spacer(minLength: 0)
                Menu {
                    Button(t("Edit name and other names…", "Editar nombre y otros nombres…")) { editing = true }
                } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .atlasMenu().foregroundStyle(Atlas.faint)
                    .help(t("More", "Más"))
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .medium)).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(Atlas.faint)
                .keyboardShortcut(.cancelAction)
                .help(t("Close", "Cerrar")).accessibilityLabel(t("Close", "Cerrar"))
            }
            if let logoError { Text(logoError).font(Atlas.font(11.5)).foregroundStyle(Grafito.error) }
            HStack(spacing: 8) {
                Text(t("Area", "Área")).font(Atlas.font(12)).foregroundStyle(Atlas.faint)
                Menu {
                    ForEach(store.data.areas, id: \.self) { area in
                        Button(area) { store.setArea(area, for: project.id) }
                    }
                    if !store.data.areas.isEmpty { Divider() }
                    Button(t("No area", "Sin área")) { store.setArea(nil, for: project.id) }
                } label: {
                    HStack(spacing: 4) {
                        Text(stats.area ?? t("No area", "Sin área"))
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    }
                    .font(Atlas.font(12)).foregroundStyle(Atlas.text)
                    .padding(.horizontal, 8).frame(height: 22)
                    .background(Atlas.field, in: RoundedRectangle(cornerRadius: 6))
                }
                .atlasMenu()
                Text(stats.ring.title).font(Atlas.font(11.5)).foregroundStyle(Atlas.accentText)
                    .padding(.horizontal, 8).frame(height: 22)
                    .background(Atlas.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(18)
    }

    private var activityLine: String {
        if let next = stats.next {
            return t("Next meeting ", "Próxima reunión ") + next.formatted(.relative(presentation: .named).locale(locale))
        }
        if let last = stats.last {
            return t("Last activity ", "Última actividad ") + last.formatted(.relative(presentation: .named).locale(locale))
        }
        return t("No activity yet", "Aún sin actividad")
    }

    // MARK: Sections

    private var numbers: some View {
        HStack(spacing: 0) {
            number(stats.meetings, t("Meetings", "Reuniones"))
            number(stats.transcripts, t("Transcripts", "Transcripciones"))
            number(stats.openActions, t("To-dos", "Pendientes"))
            number(stats.people, t("People", "Personas"))
        }
        .padding(.vertical, 10)
        .background(Atlas.card, in: RoundedRectangle(cornerRadius: Atlas.boxRadius))
        .overlay(RoundedRectangle(cornerRadius: Atlas.boxRadius).strokeBorder(Atlas.line, lineWidth: 1))
    }

    private func number(_ value: Int, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text("\(value)").font(Atlas.font(18, .medium)).monospacedDigit()
            Text(label).font(Atlas.font(10.5)).foregroundStyle(Atlas.faint).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            AtlasSectionLabel(text: t("In a few words", "En pocas palabras"))
            TextField(t("Describe this project in one sentence", "Describe este proyecto en una frase"),
                      text: $phrase, axis: .vertical)
                .textFieldStyle(.plain).font(Atlas.font(13)).lineLimit(1...4).focused($phraseFocused)
                .onSubmit { store.setPhrase(phrase, for: project.id) }
                .onChange(of: phraseFocused) { _, focused in if !focused { store.setPhrase(phrase, for: project.id) } }
            if let goal = store.meta(project.id).goal {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(t("Current goal", "Meta actual")).font(Atlas.font(11.5)).foregroundStyle(Atlas.faint)
                    Text(goal).font(Atlas.font(12.5)).foregroundStyle(Atlas.dim)
                }
            }
        }
    }

    private var meetings: some View {
        let items = model.activity(for: project).filter { $0.kind == .meeting || $0.kind == .recording }
        let now = Date()
        let upcoming = items.filter { $0.date > now }.sorted { $0.date < $1.date }
        let past = items.filter { $0.date <= now }
        let ordered = upcoming + past
        let shown = showAllMeetings ? ordered : Array(ordered.prefix(5))
        return section(t("Meetings", "Reuniones"), count: ordered.count) {
            if ordered.isEmpty { empty(t("No meetings in this project yet.", "Aún no hay reuniones en este proyecto.")) }
            ForEach(shown) { item in
                row(symbol: item.kind == .recording ? "waveform" : (item.date > now ? "calendar" : "calendar.badge.checkmark"),
                    title: item.title, detail: item.date.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(locale)),
                    highlighted: item.date > now) {
                    if let selection = item.selection { model.selection = selection }
                }
            }
            if ordered.count > 5 {
                Button(showAllMeetings ? t("Show fewer", "Ver menos") : t("Show all \(ordered.count)", "Ver las \(ordered.count)")) {
                    showAllMeetings.toggle()
                }
                .buttonStyle(.plain).font(Atlas.font(12)).foregroundStyle(Atlas.accentText)
            }
        }
    }

    private var pending: some View {
        let actions = model.actions(for: project).filter { !$0.isCompleted }
        return section(t("To-dos", "Pendientes"), count: actions.count) {
            if actions.isEmpty { empty(t("Nothing pending.", "Nada pendiente.")) }
            ForEach(actions.prefix(5)) { action in
                HStack(alignment: .top, spacing: 8) {
                    Button { try? model.setFollowUpCompleted(true, for: action.id) } label: {
                        Image(systemName: "circle").foregroundStyle(Atlas.faint)
                    }
                    .buttonStyle(.plain)
                    .help(t("Mark as done", "Marcar como hecho")).accessibilityLabel(t("Mark as done", "Marcar como hecho"))
                    Button { model.selection = .action(action.id) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(action.task).font(Atlas.font(12.5)).lineLimit(2).multilineTextAlignment(.leading)
                            if let owner = action.owner, !owner.isEmpty {
                                Text(owner).font(Atlas.font(11)).foregroundStyle(Atlas.faint)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            if actions.count > 5 {
                Text(t("and \(actions.count - 5) more", "y \(actions.count - 5) más")).font(Atlas.font(12)).foregroundStyle(Atlas.faint)
            }
        }
    }

    private var github: some View {
        let links = board.repositories[project.id] ?? []
        return section("GitHub", count: links.count) {
            ForEach(links, id: \.repository.id) { link in
                HStack(spacing: 8) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 10)).foregroundStyle(Atlas.faint).frame(width: 16)
                    Button { if let url = URL(string: link.repository.url) { NSWorkspace.shared.open(url) } } label: {
                        Text(link.repository.nameWithOwner).font(Atlas.font(12.5)).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help(t("Open on GitHub", "Abrir en GitHub"))
                    Button { board.removeRepository(link) } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                        .buttonStyle(.plain).foregroundStyle(Atlas.faint)
                        .help(t("Remove this repository", "Quitar este repositorio"))
                        .accessibilityLabel(t("Remove this repository", "Quitar este repositorio"))
                }
            }
            if addingRepository {
                HStack(spacing: 6) {
                    AtlasField(prompt: "github.com/usuario/repositorio", text: $repositoryInput) { addRepository() }
                    Button(t("Add", "Agregar")) { addRepository() }.buttonStyle(AtlasButtonStyle(kind: .primary))
                        .disabled(repositoryInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let error = board.repositoryError { Text(error).font(Atlas.font(11.5)).foregroundStyle(Grafito.error) }
            } else {
                Button { addingRepository = true } label: {
                    Label(t("Add a repository", "Agregar repositorio"), systemImage: "plus").font(Atlas.font(12))
                }
                .buttonStyle(.plain).foregroundStyle(Atlas.accentText)
            }
        }
    }

    private func addRepository() {
        if board.addRepository(repositoryInput, to: project.id) { repositoryInput = ""; addingRepository = false }
    }

    private var documents: some View {
        let notes = model.activity(for: project).filter { $0.kind == .note }
        let sources = model.sources(for: project)
        return section(t("Documents and folders", "Documentos y carpetas"), count: notes.count + sources.count) {
            if notes.isEmpty && sources.isEmpty { empty(t("No documents yet.", "Aún no hay documentos.")) }
            ForEach(sources) { source in
                row(symbol: "folder", title: source.displayName, detail: nil, highlighted: false, action: nil)
            }
            ForEach(notes.prefix(4)) { note in
                row(symbol: "doc.text", title: note.title,
                    detail: note.date.formatted(.dateTime.day().month(.abbreviated).locale(locale)), highlighted: false) {
                    if let selection = note.selection { model.selection = selection }
                }
            }
            if notes.count > 4 {
                Text(t("and \(notes.count - 4) more", "y \(notes.count - 4) más")).font(Atlas.font(12)).foregroundStyle(Atlas.faint)
            }
        }
    }

    private var connections: some View {
        let edges = board.edges.filter { $0.touches(project.id) }
        let connected = Set(edges.map { $0.other(than: project.id) })
        let others = board.projects.filter { $0.id != project.id && !connected.contains($0.id) }
        return section(t("Connected with", "Conectado con"), count: edges.filter(\.confirmed).count) {
            ForEach(edges.sorted { $0.confirmed && !$1.confirmed }) { edge in
                if let other = board.project(edge.other(than: project.id)) {
                    HStack(spacing: 8) {
                        Button { onSelectProject(other.id) } label: {
                            HStack(spacing: 8) {
                                AtlasLogo(name: other.name, image: store.logo(for: other.id), size: 22, round: true)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(other.name).font(Atlas.font(12.5, .medium)).lineLimit(1)
                                    Text(edge.confirmed ? (edge.reasons.first?.text ?? t("Connected by you", "Conectado por ti"))
                                                        : (edge.reasons.first?.text ?? ""))
                                        .font(Atlas.font(11)).foregroundStyle(Atlas.faint).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if edge.confirmed {
                            Button { store.dismiss(edge.a, edge.b) } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                                .buttonStyle(.plain).foregroundStyle(Atlas.faint)
                                .help(t("Remove connection", "Quitar conexión")).accessibilityLabel(t("Remove connection", "Quitar conexión"))
                        } else {
                            Button(t("Confirm", "Confirmar")) { store.confirm(edge.a, edge.b) }
                                .buttonStyle(.plain).font(Atlas.font(12, .medium)).foregroundStyle(Atlas.accentText)
                            Button { store.dismiss(edge.a, edge.b) } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                                .buttonStyle(.plain).foregroundStyle(Atlas.faint)
                                .help(t("Not related", "No están relacionados")).accessibilityLabel(t("Not related", "No están relacionados"))
                        }
                    }
                    .opacity(edge.confirmed ? 1 : 0.85)
                }
            }
            if edges.isEmpty { empty(t("No connections yet.", "Aún sin conexiones.")) }
            if !others.isEmpty {
                Menu {
                    ForEach(others.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) { other in
                        Button(other.name) { store.confirm(project.id, other.id) }
                    }
                } label: {
                    Label(t("Connect with another project", "Conectar con otro proyecto"), systemImage: "plus").font(Atlas.font(12))
                }
                .atlasMenu().foregroundStyle(Atlas.accentText)
            }
        }
    }

    // MARK: Pieces

    private func section<Content: View>(_ title: String, count: Int, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                AtlasSectionLabel(text: title)
                if count > 0 { Text("\(count)").font(Atlas.font(10.5)).monospacedDigit().foregroundStyle(Atlas.faint) }
            }
            content()
        }
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(Atlas.font(12.5)).foregroundStyle(Atlas.faint)
    }

    private func row(symbol: String, title: String, detail: String?, highlighted: Bool, action: (() -> Void)?) -> some View {
        Button { action?() } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(highlighted ? Atlas.accentText : Atlas.faint).frame(width: 16)
                Text(title).font(Atlas.font(12.5)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                if let detail { Text(detail).font(Atlas.font(11.5)).monospacedDigit().foregroundStyle(Atlas.faint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(action == nil)
    }

    // MARK: Logo

    private func chooseLogo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = t("Choose a logo for this project", "Elige un logo para este proyecto")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let image = NSImage(contentsOf: url) else {
            logoError = t("That file could not be read as an image.", "No se pudo leer ese archivo como imagen."); return
        }
        apply(image)
    }

    private func apply(_ image: NSImage) {
        do { try store.setLogo(image, for: project.id); logoError = nil }
        catch { logoError = t("The logo could not be saved.", "No se pudo guardar el logo.") }
    }

    /// Asked for explicitly from the logo menu: downloads the public avatar of
    /// the repository's owner from GitHub. Nothing about the project is sent.
    private func fetchGitHubLogo(_ link: SetupRepositoryLink) {
        guard let owner = link.repository.nameWithOwner.split(separator: "/").first,
              let url = URL(string: "https://github.com/\(owner).png?size=256") else { return }
        let projectID = project.id
        fetchingLogo = true
        Task {
            defer { fetchingLogo = false }
            do {
                var request = URLRequest(url: url, timeoutInterval: 15)
                request.httpShouldHandleCookies = false
                let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2_000_000,
                      let image = NSImage(data: data) else { throw URLError(.badServerResponse) }
                guard projectID == project.id else { return }
                apply(image)
            } catch {
                logoError = t("GitHub did not return an image.", "GitHub no devolvió una imagen.")
            }
        }
    }
}
