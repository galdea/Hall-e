import SwiftUI
import AppKit
import GRDB
import UniformTypeIdentifiers

/// The Overview tab: what the project is doing now (brief, next meeting,
/// blockers, next steps, suggested agenda), what is owed (follow-ups from
/// project notes) and the evidence behind both (activity).
struct ProjectOverviewDashboard: View {
    let project: Project
    let model: WorkspaceViewModel
    @State private var refreshing = false
    @State private var errorMessage: String?
    @State private var showingAllActivity = false

    private var snapshot: ProjectSnapshotRecord? { model.snapshot(for: project) }
    private var openActions: [IndexedActionItem] {
        model.actions(for: project).filter { !$0.isCompleted }
    }
    private var notes: [VaultDocument] { model.appState.vaultDocuments.filter { $0.project == project.name } }

    var body: some View {
        let meetingIndex = model.projectMeetings
        let nextMeeting = (meetingIndex.events[project.id] ?? []).filter { $0.endTs >= Date() }.min { $0.startTs < $1.startTs }
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 8) {
                    MetricPill(value: "\(meetingIndex.count(for: project))",
                               label: PublicUICopy.text("meetings", "reuniones"))
                    MetricPill(value: "\(openActions.count)",
                               label: PublicUICopy.text("open follow-ups", "seguimientos abiertos"))
                    MetricPill(value: "\(notes.count)", label: PublicUICopy.text("notes", "notas"))
                    MetricPill(value: "\(model.sources(for: project).count)",
                               label: PublicUICopy.text("sources", "fuentes"))
                    Spacer()
                    Button { refresh() } label: {
                        if refreshing { ProgressView().controlSize(.small) }
                        else { Label(PublicUICopy.text("Refresh brief", "Actualizar resumen"), systemImage: "arrow.clockwise") }
                    }.disabled(refreshing)
                }

                if let snapshot {
                    HalleCard {
                        VStack(alignment: .leading, spacing: 9) {
                            HStack {
                                HalleStatusBadge(text: ProjectDetailCopy.health(snapshot.health),
                                                 tone: healthTone(snapshot.health))
                                Text(snapshot.status).font(.headline)
                                Spacer()
                                Text(snapshot.generatedAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(snapshot.summary).textSelection(.enabled)
                            if let confidence = snapshot.confidence {
                                Text(PublicUICopy.text("Assistant confidence: ", "Confianza del asistente: ")
                                     + confidence.formatted(.percent.precision(.fractionLength(0))))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else {
                    HalleCard {
                        HStack {
                            Image(systemName: "wand.and.stars").font(.title2).foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading) {
                                Text(PublicUICopy.text("No project brief yet", "Aún no hay resumen del proyecto")).font(.headline)
                                Text(PublicUICopy.text("Refresh to build a cited status from linked project data.",
                                                       "Actualiza para generar un estado con citas a partir de los datos del proyecto."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }

                HStack(alignment: .top, spacing: 16) {
                    dashboardSection(PublicUICopy.text("Next meeting", "Próxima reunión"), symbol: "calendar.badge.clock") {
                        if let nextMeeting {
                            Button { model.selection = .meeting(nextMeeting.dedupKey) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(nextMeeting.title).fontWeight(.medium)
                                    Text(nextMeeting.startTs.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.plain)
                        } else {
                            Text(PublicUICopy.text("No upcoming meeting", "Sin reuniones próximas")).foregroundStyle(.secondary)
                        }
                    }
                    dashboardSection(PublicUICopy.text("Blockers and risks", "Bloqueos y riesgos"), symbol: "exclamationmark.triangle") {
                        snapshotList((snapshot?.blockers ?? []) + (snapshot?.risks ?? []),
                                     empty: PublicUICopy.text("None identified", "Ninguno identificado"))
                    }
                }
                HStack(alignment: .top, spacing: 16) {
                    dashboardSection(PublicUICopy.text("Next steps", "Próximos pasos"), symbol: "arrow.forward.circle") {
                        snapshotList(snapshot?.nextSteps ?? [],
                                     empty: PublicUICopy.text("No generated next steps", "Sin próximos pasos generados"))
                    }
                    dashboardSection(PublicUICopy.text("Suggested agenda", "Agenda sugerida"), symbol: "list.bullet.clipboard") {
                        snapshotList(snapshot?.agenda ?? [],
                                     empty: PublicUICopy.text("No generated agenda", "Sin agenda generada"))
                    }
                }

                followUps

                dashboardSection(PublicUICopy.text("Activity", "Actividad"), symbol: "clock.arrow.circlepath") {
                    let activity = model.activity(for: project, meetings: meetingIndex)
                    if activity.isEmpty {
                        Text(PublicUICopy.text("No indexed activity", "Sin actividad indexada")).foregroundStyle(.secondary)
                    }
                    ForEach(showingAllActivity ? activity : Array(activity.prefix(8))) { item in
                        ProjectActivityRow(item: item) { if let selection = item.selection { model.selection = selection } }
                    }
                    if activity.count > 8 {
                        Button(showingAllActivity
                               ? PublicUICopy.text("Show less", "Ver menos")
                               : PublicUICopy.text("Show all \(activity.count)", "Ver los \(activity.count)")) {
                            showingAllActivity.toggle()
                        }.buttonStyle(.link)
                    }
                }
            }.padding(20)
        }
    }

    /// Commitments the Markdown index found in this project's notes. They used
    /// to be a tab of their own; the brief above is incomplete without them.
    @ViewBuilder private var followUps: some View {
        let actions = model.actions(for: project)
        let open = actions.filter { !$0.isCompleted }
        let completed = actions.filter(\.isCompleted)
        dashboardSection(PublicUICopy.text("Follow-ups", "Seguimientos"), symbol: "checklist") {
            if let error = model.followUpPersistenceError {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(PublicUICopy.text("Follow-up status needs attention",
                                               "El estado de los seguimientos requiere atención"))
                            .font(.callout.weight(.semibold))
                        Text(error).font(.caption)
                        Text(PublicUICopy.text("The saved file was left untouched. Review it before trying again.",
                                               "El archivo guardado no se modificó. Revísalo antes de volver a intentarlo."))
                            .font(.caption2)
                    }
                } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(.orange)
            }
            if actions.isEmpty {
                Text(PublicUICopy.text("Follow-ups appear here when a project note contains a Hall-e action block.",
                                       "Los seguimientos aparecerán aquí cuando una nota del proyecto incluya acciones de Hall-e."))
                    .foregroundStyle(.secondary)
            }
            ForEach(open) { followUpRow($0) }
            if !completed.isEmpty {
                Text(PublicUICopy.text("Completed", "Completados")).font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary).padding(.top, 4)
                ForEach(completed) { followUpRow($0) }
            }
        }
    }

    private func followUpRow(_ item: IndexedActionItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button { setCompleted(!item.isCompleted, for: item.id) } label: {
                Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(item.isCompleted ? Color.green : Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(PublicUICopy.text(item.isCompleted ? "Reopen follow-up" : "Complete follow-up",
                                                  item.isCompleted ? "Reabrir seguimiento" : "Completar seguimiento"))
            VStack(alignment: .leading, spacing: 5) {
                Button { model.selection = .action(item.id) } label: {
                    Text(item.task).strikethrough(item.isCompleted).foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain)
                HStack(spacing: 8) {
                    if let owner = item.owner { Label(owner, systemImage: "person") }
                    if let due = item.dueDate { Label(due, systemImage: "calendar") }
                    Button { model.selection = .document(item.notePath) } label: {
                        Label(PublicUICopy.text("Source note", "Nota de origen"), systemImage: "doc.text")
                    }.buttonStyle(.link)
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }.padding(.vertical, 3)
    }

    private func setCompleted(_ value: Bool, for id: String) {
        do { try model.setFollowUpCompleted(value, for: id) }
        catch { /* The model exposes the persistence error in this view. */ }
    }

    private func dashboardSection<Content: View>(_ title: String, symbol: String,
                                                  @ViewBuilder content: () -> Content) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) { content() }
                .frame(maxWidth: .infinity, alignment: .leading).padding(4)
        } label: { Label(title, systemImage: symbol) }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func snapshotList(_ values: [String], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if values.isEmpty { Text(empty).foregroundStyle(.secondary) }
            ForEach(values, id: \.self) { Label($0, systemImage: "circle.fill").font(.callout) }
        }
    }

    private func healthTone(_ health: String) -> HalleStatusTone {
        switch health.lowercased() {
        case "on-track", "on track": .success
        case "at-risk", "at risk": .warning
        case "blocked": .error
        default: .neutral
        }
    }

    private func refresh() {
        refreshing = true; errorMessage = nil
        Task {
            do { _ = try await ProjectIntelligenceService.shared.refresh(project: project, force: true) }
            catch { errorMessage = error.localizedDescription }
            refreshing = false
        }
    }
}

/// The Knowledge tab: what Hall-e has been given about this project, and the
/// assistant that answers from it. The assistant only exists when AI is on, so
/// without it this is simply the list of sources.
struct ProjectKnowledgeView: View {
    let project: Project
    let model: WorkspaceViewModel
    @State private var showingSources = false

    private var assistantAvailable: Bool { LLMProviderConfig.load().useAI }

    var body: some View {
        if assistantAvailable {
            VStack(spacing: 0) {
                DisclosureGroup(isExpanded: $showingSources) {
                    ProjectSourcesView(project: project, model: model).frame(height: 240)
                } label: {
                    Text(PublicUICopy.text("Sources · \(model.sources(for: project).count)",
                                           "Fuentes · \(model.sources(for: project).count)"))
                        .font(.callout)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                Divider()
                ProjectAssistantView(project: project, model: model)
            }
        } else {
            ProjectSourcesView(project: project, model: model)
        }
    }
}

struct ProjectAssistantView: View {
    let project: Project
    let model: WorkspaceViewModel
    @State private var question = ""
    @State private var sending = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if model.assistantMessages(for: project).isEmpty {
                            HalleEmptyState(symbol: "bubble.left.and.text.bubble.right",
                                            title: PublicUICopy.text("Ask about \(project.name)",
                                                                     "Pregunta sobre \(project.name)"),
                                            detail: PublicUICopy.text("Hall-e answers from cited meetings, notes, Codex sessions, and imported conversations.",
                                                                      "Hall-e responde citando reuniones, notas, sesiones de Codex y conversaciones importadas."))
                        }
                        ForEach(model.assistantMessages(for: project)) { message in
                            AssistantMessageBubble(message: message).id(message.id)
                        }
                    }.padding(20)
                }
                .onChange(of: model.assistantMessages(for: project).count) { _, _ in
                    if let last = model.assistantMessages(for: project).last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    quickQuestion(PublicUICopy.text("What should I do next?", "¿Qué debería hacer ahora?"))
                    quickQuestion(PublicUICopy.text("Build my next project agenda", "Arma la agenda de la próxima reunión"))
                    quickQuestion(PublicUICopy.text("What is at risk?", "¿Qué está en riesgo?"))
                }
                HStack {
                    TextField(PublicUICopy.text("Ask the project assistant", "Pregunta al asistente del proyecto"),
                              text: $question, axis: .vertical)
                        .textFieldStyle(.roundedBorder).lineLimit(1...4)
                        .onSubmit { send() }
                    Button { send() } label: {
                        if sending { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    }
                    .buttonStyle(.borderless)
                    .disabled(sending || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel(PublicUICopy.text("Send question", "Enviar pregunta"))
                }
                if let errorMessage { Text(errorMessage).font(.caption).foregroundStyle(.orange) }
                if !LLMProviderConfig.load().allowsSensitiveTranscriptContent {
                    Label(PublicUICopy.text("Imported conversations and raw transcripts stay out of cloud prompts until enabled in AI settings.",
                                            "Las conversaciones importadas y las transcripciones sin editar no se envían a la nube hasta que lo habilites en los ajustes de IA."),
                          systemImage: "lock.fill").font(.caption2).foregroundStyle(.secondary)
                }
            }.padding(12)
        }
    }

    private func quickQuestion(_ value: String) -> some View {
        Button(value) { question = value }.buttonStyle(.bordered).controlSize(.small)
    }

    private func send() {
        let value = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        question = ""; sending = true; errorMessage = nil
        Task {
            do { _ = try await ProjectIntelligenceService.shared.answer(value, project: project) }
            catch { errorMessage = error.localizedDescription }
            sending = false
        }
    }
}

struct AssistantMessageBubble: View {
    let message: ProjectAssistantMessageRecord
    var body: some View {
        VStack(alignment: message.role == "user" ? .trailing : .leading, spacing: 5) {
            Text(message.role == "user" ? PublicUICopy.text("You", "Tú") : "Hall-e")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(message.body).textSelection(.enabled).padding(10)
                .background(message.role == "user" ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 10))
            if !message.citations.isEmpty {
                Text(message.citations.map { "[\($0.id)] \($0.sourceLabel) — \($0.title)" }.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }.frame(maxWidth: .infinity, alignment: message.role == "user" ? .trailing : .leading)
    }
}

struct ProjectActivityRow: View {
    let item: ProjectActivityItem
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: item.kind.symbol).foregroundStyle(Color.accentColor).frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).foregroundStyle(.primary)
                    if let detail = item.detail, !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer()
                Text(item.date, style: .relative).font(.caption2).foregroundStyle(.tertiary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(item.selection == nil)
    }
}

struct ProjectSourcesView: View {
    let project: Project
    let model: WorkspaceViewModel
    @State private var errorMessage: String?
    @State private var chatGPTPreview: ChatGPTImportPreview?
    @State private var discoveredTools = LocalCLIDiscovery().discover()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(PublicUICopy.text("Every source stays with this project.",
                                       "Cada fuente queda solo en este proyecto."))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button(PublicUICopy.text("Link local Git folder (read-only)…", "Vincular carpeta Git local (solo lectura)…"),
                           action: chooseLocalGitFolder)
                    if DistributionCapabilities.supportsCodexHomeImport {
                        Button(PublicUICopy.text("Link Codex project folder…", "Vincular carpeta de proyecto de Codex…"),
                               action: chooseCodexFolder)
                    }
                    Button(PublicUICopy.text("Import ChatGPT export…", "Importar exportación de ChatGPT…"),
                           action: chooseChatGPTExport)
                    Button(PublicUICopy.text("Import WhatsApp group export…", "Importar exportación de grupo de WhatsApp…"),
                           action: chooseWhatsAppExport)
                } label: { Label(PublicUICopy.text("Add source", "Añadir fuente"), systemImage: "plus") }
            }.padding(12)
            let availableCLIs = discoveredTools.filter { $0.state == .detected }.map(\.displayName)
            if !availableCLIs.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                    Text(PublicUICopy.text("Detected local tools (no auth files read): \(availableCLIs.joined(separator: ", "))",
                                           "Herramientas locales detectadas (sin leer credenciales): \(availableCLIs.joined(separator: ", "))"))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
            if !DistributionCapabilities.supportsCodexHomeImport {
                Text(PublicUICopy.text("Codex session import is unavailable in the Mac App Store edition because it would read ~/.codex outside a user-selected folder. Import ChatGPT JSON or WhatsApp exports instead.",
                                       "La importación de sesiones de Codex no está disponible en la edición de la Mac App Store porque leería ~/.codex fuera de una carpeta elegida por ti. Importa JSON de ChatGPT o exportaciones de WhatsApp."))
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.bottom, 8)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal, 12).padding(.bottom, 8)
            }
            Divider()
            if model.sources(for: project).isEmpty {
                HalleEmptyState(symbol: "externaldrive.badge.plus",
                                title: PublicUICopy.text("No linked sources", "Sin fuentes vinculadas"),
                                detail: PublicUICopy.text("Link a Codex folder or import ChatGPT and WhatsApp exports.",
                                                          "Vincula una carpeta de Codex o importa exportaciones de ChatGPT y WhatsApp."))
            } else {
                List(model.sources(for: project)) { source in sourceRow(source) }
            }
        }
        .sheet(item: $chatGPTPreview) { preview in
            ChatGPTImportSelectionView(project: project, preview: preview) {
                chatGPTPreview = nil
            }
        }
    }

    private func sourceRow(_ source: ProjectSourceRecord) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: source.kind.symbol).font(.title3).foregroundStyle(Color.accentColor).frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                Text(source.displayName).fontWeight(.medium)
                if let location = source.location { Text(location).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                HStack {
                    if let date = source.lastImportedAt {
                        Text(PublicUICopy.text("Updated ", "Actualizada ") + date.formatted(.relative(presentation: .named)))
                    } else { Text(PublicUICopy.text("Not imported", "Sin importar")) }
                    if let error = source.lastError { Text("· \(error)").foregroundStyle(.orange) }
                }.font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(PublicUICopy.text("AI", "IA"), isOn: Binding(get: { source.includeInAI }, set: { update(source, includeInAI: $0) }))
                .toggleStyle(.switch).controlSize(.small)
                .help(PublicUICopy.text("Include this source in project assistant context",
                                        "Incluir esta fuente en el contexto del asistente del proyecto"))
            if source.kind == .chatGPT {
                Button(action: chooseChatGPTExport) { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help(PublicUICopy.text("Select conversations from a new export",
                                            "Elegir conversaciones de una nueva exportación"))
            } else {
                Button { refresh(source) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help(PublicUICopy.text("Refresh source", "Actualizar fuente"))
            }
            Button(role: .destructive) { remove(source) } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help(PublicUICopy.text("Remove source and imported documents",
                                        "Eliminar la fuente y los documentos importados"))
        }.padding(.vertical, 4)
    }

    private func chooseLocalGitFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = PublicUICopy.text("Link Git Folder", "Vincular carpeta Git")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                _ = try await ProjectSourceImportCoordinator.shared.linkLocalGitFolder(
                    projectId: project.id,
                    projectName: project.name,
                    folder: url
                )
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func chooseCodexFolder() {
        guard DistributionCapabilities.supportsCodexHomeImport else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = PublicUICopy.text("Link Project Folder", "Vincular carpeta")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { do { _ = try await ProjectSourceImportCoordinator.shared.linkCodex(projectId: project.id, projectName: project.name, folder: url) }
               catch { errorMessage = error.localizedDescription } }
    }
    private func chooseChatGPTExport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DistributionCapabilities.supportsExternalArchiveProcess
            ? [.json, .zip, .plainText] : [.json, .plainText]
        panel.allowsMultipleSelection = false
        panel.prompt = PublicUICopy.text("Preview Export", "Ver exportación")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let documents = try await Task.detached { try ChatGPTExportImporter().load(from: url) }.value
                chatGPTPreview = ChatGPTImportPreview(file: url, documents: documents)
            } catch { errorMessage = error.localizedDescription }
        }
    }
    private func chooseWhatsAppExport() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.plainText]
        panel.allowsMultipleSelection = false
        panel.prompt = PublicUICopy.text("Import Chat", "Importar chat")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { do { _ = try await ProjectSourceImportCoordinator.shared.importFile(projectId: project.id, kind: .whatsApp, file: url) }
               catch { errorMessage = error.localizedDescription } }
    }
    private func update(_ source: ProjectSourceRecord, includeInAI: Bool) {
        var updated = source; updated.includeInAI = includeInAI
        let value = updated
        Task {
            try? await AppDatabase.shared.dbQueue.write { db in try value.save(db) }
            await ProjectIntelligenceService.shared.scheduleRefresh(projectId: project.id)
        }
    }
    private func refresh(_ source: ProjectSourceRecord) {
        Task { do { try await ProjectSourceImportCoordinator.shared.refresh(source) }
               catch { errorMessage = error.localizedDescription } }
    }
    private func remove(_ source: ProjectSourceRecord) {
        Task { do { try await ProjectSourceImportCoordinator.shared.remove(source) }
               catch { errorMessage = error.localizedDescription } }
    }
}

struct ChatGPTImportPreview: Identifiable {
    let id = UUID()
    let file: URL
    let documents: [NormalizedProjectDocument]
}

struct ChatGPTImportSelectionView: View {
    let project: Project
    let preview: ChatGPTImportPreview
    let onFinish: () -> Void
    @State private var selected: Set<String>
    @State private var importing = false
    @State private var errorMessage: String?

    init(project: Project, preview: ChatGPTImportPreview, onFinish: @escaping () -> Void) {
        self.project = project; self.preview = preview; self.onFinish = onFinish
        _selected = State(initialValue: Set(preview.documents.map(\.externalId)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading) {
                    Text(PublicUICopy.text("Import ChatGPT conversations", "Importar conversaciones de ChatGPT"))
                        .font(.title2.weight(.semibold))
                    Text(PublicUICopy.text("Choose what becomes context for \(project.name).",
                                           "Elige qué será contexto de \(project.name).")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(PublicUICopy.text("Select none", "Ninguna")) { selected.removeAll() }
                Button(PublicUICopy.text("Select all", "Todas")) { selected = Set(preview.documents.map(\.externalId)) }
            }
            List(preview.documents, id: \.externalId) { document in
                Toggle(isOn: Binding(get: { selected.contains(document.externalId) }, set: {
                    if $0 { selected.insert(document.externalId) } else { selected.remove(document.externalId) }
                })) {
                    VStack(alignment: .leading) {
                        Text(document.title)
                        if let date = document.occurredAt { Text(date, style: .date).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            if let errorMessage { Text(errorMessage).font(.caption).foregroundStyle(.orange) }
            HStack {
                Label(PublicUICopy.text("Only selected conversation text is copied into Hall-e.",
                                        "Solo se copia en Hall-e el texto de las conversaciones seleccionadas."),
                      systemImage: "lock.fill")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(PublicUICopy.text("Cancel", "Cancelar"), action: onFinish)
                Button {
                    importing = true
                    Task {
                        do {
                            let documents = preview.documents.filter { selected.contains($0.externalId) }
                            _ = try await ProjectSourceImportCoordinator.shared.importFile(
                                projectId: project.id, kind: .chatGPT, file: preview.file,
                                selectedDocuments: documents)
                            onFinish()
                        } catch { errorMessage = error.localizedDescription; importing = false }
                    }
                } label: {
                    if importing { ProgressView().controlSize(.small) }
                    else { Text(PublicUICopy.text("Import \(selected.count)", "Importar \(selected.count)")) }
                }.buttonStyle(.borderedProminent).disabled(importing || selected.isEmpty)
            }
        }.padding(20).frame(width: 720, height: 560)
    }
}
