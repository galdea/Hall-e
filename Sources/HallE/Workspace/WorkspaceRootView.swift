import SwiftUI
import AppKit
import GRDB

/// Which meeting the Today detail shows follows the clock, so it is its own view
/// and a tick does not re-evaluate the whole split view, sidebar included.
private struct WorkspaceTodayMeetingContext: View {
    let model: WorkspaceViewModel
    @State private var clock = SharedClock.shared

    var body: some View {
        let timeline = TimelineBuilder.build(events: model.appState.agenda,
                                             day: model.agendaDay,
                                             now: clock.now)
        Group {
            if let event = timeline.inProgress.first ?? timeline.next {
                MeetingInspectorView(event: event, model: model)
            } else {
                HalleEmptyState(symbol: "calendar", title: PublicUICopy.text("No current or upcoming meeting", "No hay reuniones en curso ni próximas"),
                                detail: PublicUICopy.text("When a timed meeting is in progress or coming up, its details will appear here.", "Los detalles de una reunión en curso o próxima aparecerán aquí."))
            }
        }
        .readsSharedClock(clock)
    }
}

struct WorkspaceRootView: View {
    @State var model = WorkspaceViewModel()
    @State private var language = AppLanguageStore.shared
    @State private var recorder = RecordingService.shared
    @State private var showSharedMeetings = false

    var body: some View {
        NavigationSplitView {
            sidebar
        } content: {
            routeContent
                .navigationSplitViewColumnWidth(min: 350, ideal: 420, max: 620)
                .navigationTitle(model.route == .meetings ? PublicUICopy.text("Meetings & recordings", "Reuniones y grabaciones") : model.route.title)
        } detail: {
            detailContent
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 1000, minHeight: 600)
        .safeAreaInset(edge: .top, spacing: 0) { RecordingPromptBanner() }
        .modifier(AudioImportSupport())
        .environment(\.locale, language.locale)
        .id(language.language)
        .sheet(isPresented: $showSharedMeetings) {
            SharedMeetingsView().frame(minWidth: 760, minHeight: 640)
        }
        .sheet(isPresented: $model.showAccountAgenda) {
            AccountAgendaView(localEvents: model.appState.agenda, localDecisions: model.appState.projectDecisions,
                              localProjects: AliasStore.shared.projects, localRecordings: model.appState.recordingIndex.finishedWithSnapshot,
                              focusedID: model.focusedAccountMeetingID)
        }
        .onReceive(NotificationCenter.default.publisher(for: .halleOpenToday)) { notification in
            let epoch = notification.userInfo?["agendaDate"] as? Double
            model.openToday(date: epoch.map(Date.init(timeIntervalSince1970:)))
        }
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                if recorder.isRecording {
                    Button { recorder.stop() } label: {
                        Label(recorder.elapsed.formattedDuration, systemImage: "record.circle.fill")
                            .foregroundStyle(.red)
                    }.help(PublicUICopy.text("Stop recording", "Detener grabación"))
                } else {
                    Button { WorkspaceNavigation.startRecording() } label: {
                        Label(PublicUICopy.text("Start recording", "Iniciar grabación"), systemImage: "record.circle")
                    }
                }
                AudioImportImportButton()
                if model.route == .today {
                    Button { model.focusedAccountMeetingID = nil; model.showAccountAgenda = true } label: {
                        Label(PublicUICopy.text("Account calendar", "Calendario de la cuenta"), systemImage: "calendar.badge.person.crop")
                    }
                }
                if !model.appState.accounts.isEmpty { SyncHealthButton() }
                Button { showSharedMeetings = true } label: {
                    Label(PublicUICopy.text("Devices & shared meetings", "Dispositivos y reuniones compartidas"), systemImage: "laptopcomputer.and.iphone")
                }
                .disabled(!DistributionCapabilities.supportsSharedMeetingCoordinator)
                .help(DistributionCapabilities.supportsSharedMeetingCoordinator
                      ? PublicUICopy.text("Pair devices and coordinate shared meetings", "Vincula dispositivos y coordina reuniones compartidas")
                      : DistributionCapabilities.sharedMeetingsUnavailableExplanation)
                Button { model.route = .search } label: { Image(systemName: "magnifyingglass") }
                    .keyboardShortcut("f", modifiers: .command).help(L10n.text("workspace.search"))
                Button { SettingsWindowController.shared.show() } label: { Image(systemName: "gearshape") }
                    .help(L10n.text("common.settings"))
            }
        }
    }

    private var sidebar: some View {
        List(selection: $model.route) {
            Section(L10n.text("sidebar.focus")) {
                routeRow(.today); routeRow(.meetings); routeRow(.inbox)
            }
            Section(L10n.text("sidebar.organize")) {
                routeRow(.projects)
            }
            Section(PublicUICopy.text("Find", "Buscar")) { routeRow(.people); routeRow(.search) }
        }
        .navigationTitle(L10n.text("app.name"))
        .navigationSplitViewColumnWidth(min: 180, ideal: 205, max: 250)
    }

    private func routeRow(_ route: WorkspaceRoute) -> some View {
        Label {
            HStack {
                Text(route == .meetings ? PublicUICopy.text("Meetings & recordings", "Reuniones y grabaciones") : route.title)
                Spacer()
                let badge = model.badge(for: route)
                if badge > 0 { Text("\(badge)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
            }
        } icon: { Image(systemName: route.symbol) }
        .tag(route)
        .accessibilityLabel(route.title)
    }

    @ViewBuilder private var routeContent: some View {
        switch model.route {
        case .today: TodayWorkspaceView(model: model)
        case .inbox: InboxWorkspaceView(model: model)
        case .projects: ProjectsWorkspaceView(model: model)
        case .meetings: MeetingsWorkspaceView(model: model)
        case .people: PeopleWorkspaceView(model: model)
        case .search: SearchWorkspaceView(model: model)
        }
    }

    @ViewBuilder private var detailContent: some View {
        switch model.selection {
        case .meeting(let key):
            if let event = model.appState.agenda.first(where: { $0.dedupKey == key }) ?? model.requestedMeeting.flatMap({ $0.dedupKey == key ? $0 : nil }) {
                MeetingInspectorView(event: event, model: model)
            } else { missingSelection }
        case .project(let id):
            if let project = model.projects.first(where: { $0.id == id }) { ProjectDetailView(project: project, model: model) }
            else { missingSelection }
        case .recording(let id):
            if let recording = model.recordings.first(where: { $0.id == id }) {
                RecordingDetailView(session: recording) { model.selection = nil }
            }
            else { missingSelection }
        case .action(let id):
            if let action = model.actionItem(id: id) { ActionDetailView(action: action) }
            else { missingSelection }
        case .person(let id):
            if let person = model.people.first(where: { $0.id == id }) { PersonDetailView(person: person, projects: model.projects) }
            else { missingSelection }
        case .document(let path):
            if let document = model.appState.vaultDocuments.first(where: { $0.path == path }) ?? model.searchResults.first(where: { $0.path == path }) {
                VaultDocumentDetailView(document: document)
            } else { missingSelection }
        case nil:
            if model.route == .today { todayMeetingContext }
            else {
                HalleEmptyState(symbol: model.route.symbol, title: model.route.title,
                                detail: detailPrompt)
            }
        }
    }

    private var todayMeetingContext: some View {
        WorkspaceTodayMeetingContext(model: model)
    }

    private var missingSelection: some View {
        HalleEmptyState(symbol: "questionmark.folder", title: "Item unavailable",
                        detail: "It may have moved or been removed.")
    }
    private var detailPrompt: String {
        switch model.route {
        case .today, .meetings: L10n.text("meeting.noSelection.detail")
        case .projects: "Select a project to see its brief and ChatGPT context."
        case .people: "Select a person to see their projects and meeting signals."
        case .search: "Select a result to preview its indexed content."
        case .inbox: "Select an item to resolve it."
        }
    }
}

/// A quiet one-line offer, not a banner: it shows only while recording or
/// transcription is still unusable, and never comes back once waved off.
struct FinishSetupRow: View {
    @State private var readyToMeet = true
    @State private var dismissed = AppPreferences.finishSetupDismissed

    var body: some View {
        Group {
            if OnboardingState.showsFinishSetup(readyToMeet: readyToMeet, dismissed: dismissed) {
                HStack(spacing: 10) {
                    Image(systemName: "wrench.and.screwdriver").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(PublicUICopy.text("Recording or transcription isn’t set up yet.",
                                           "Aún falta configurar la grabación o la transcripción."))
                        .font(.callout).foregroundStyle(.secondary)
                    Button(PublicUICopy.text("Finish setup", "Terminar configuración")) {
                        OnboardingWindowController.shared.show()
                    }.buttonStyle(.link)
                    Spacer()
                    Button {
                        dismissed = true
                        AppPreferences.finishSetupDismissed = true
                    } label: {
                        Image(systemName: "xmark")
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel(PublicUICopy.text("Dismiss setup reminder", "Descartar el aviso de configuración"))
                }
                .padding(.horizontal, 24).padding(.top, 16)
            }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        dismissed = AppPreferences.finishSetupDismissed
        // Once waved off the row is gone for good, so stop paying for the
        // permission and provider snapshot on every activation.
        guard !dismissed else { return }
        readyToMeet = SetupReadiness.current().readyToMeet
    }
}

struct TodayWorkspaceView: View {
    let model: WorkspaceViewModel
    var body: some View {
        VStack(spacing: 0) {
            FinishSetupRow()
            todayContent
        }
    }

    @ViewBuilder private var todayContent: some View {
        Group {
            if model.appState.accounts.isEmpty && model.appState.agenda.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    Text(PublicUICopy.text("Ready when you are", "Listo cuando tú quieras")).font(.title2.bold())
                    Text(PublicUICopy.text("Start a recording from the toolbar. Connect a calendar later if you want your agenda and meeting reminders here.", "Inicia una grabación desde la barra superior. Conecta un calendario después si quieres ver tu agenda y recordatorios aquí."))
                        .foregroundStyle(.secondary)
                    Button(PublicUICopy.text("View recordings", "Ver grabaciones")) { model.route = .meetings }
                    if !model.recordings.isEmpty {
                        Text(PublicUICopy.text("Recent recordings", "Grabaciones recientes")).font(.headline)
                        ForEach(Array(model.recordings.prefix(5))) { recording in
                            Button { model.selection = .recording(recording.id) } label: {
                                Label(recording.startedAt.formatted(date: .abbreviated, time: .shortened), systemImage: "waveform")
                            }.buttonStyle(.plain)
                        }
                    }
                    Spacer()
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                AgendaView(events: model.appState.agenda, hasAccounts: !model.appState.accounts.isEmpty,
                           day: model.agendaDay, showsHero: true) {
                    model.selection = .meeting($0.dedupKey)
                }
            }
        }
    }
}

struct InboxWorkspaceView: View {
    let model: WorkspaceViewModel
    var body: some View {
        if model.attentionItems.isEmpty {
            HalleEmptyState(symbol: "checkmark.circle", title: "You’re all caught up",
                            detail: "Meetings, recordings, and notes have no outstanding issues.")
        } else {
            List(model.attentionItems) { item in
                Button { recover(item) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: symbol(item.kind)).foregroundStyle(tone(item.severity).color).frame(width: 20)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).fontWeight(.medium).foregroundStyle(.primary)
                            Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(); Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }.padding(.vertical, 4)
                }.buttonStyle(.plain)
            }
        }
    }
    private func recover(_ item: AttentionItem) {
        if item.kind == .sync { Task { await SyncCoordinator.shared.syncAll() } }
        else if let selection = item.selection { model.selection = selection }
    }
    private func symbol(_ kind: AttentionItem.Kind) -> String {
        switch kind { case .classification: "folder.badge.questionmark"; case .transcription: "waveform.badge.exclamationmark"; case .sync: "arrow.triangle.2.circlepath"; case .vault: "externaldrive.badge.exclamationmark"; case .action: "checklist.unchecked" }
    }
    private func tone(_ severity: AttentionSeverity) -> HalleStatusTone {
        switch severity { case .info: .info; case .warning: .warning; case .error: .error }
    }
}

struct ProjectsWorkspaceView: View {
    let model: WorkspaceViewModel
    @State private var editingProject: Project?
    @State private var creatingProject = false
    var body: some View {
        let meetingIndex = model.projectMeetings
        VStack(spacing: 0) {
            HStack { Text(PublicUICopy.text("Projects bring meetings, source notes, and follow-ups into one place.", "Los proyectos reúnen reuniones, notas de origen y seguimientos.")).font(.caption).foregroundStyle(.secondary); Spacer(); ProjectSyncStatusView(model: AccountAgendaModel.shared) { model.refreshDirectory() }; Button { creatingProject = true } label: { Label(PublicUICopy.text("New Project", "Nuevo proyecto"), systemImage: "plus") } }.padding(12)
            Divider()
            if model.projects.isEmpty { HalleEmptyState(symbol: "folder.badge.plus", title: "No projects", detail: "Create a project to organize meetings and notes.") }
            else {
                List(model.projects, selection: Binding(get: {
                    if case .project(let id) = model.selection { id } else { nil }
                }, set: { model.selection = $0.map(WorkspaceSelection.project) })) { project in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "folder.fill").font(.title3).foregroundStyle(Color.accentColor)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(project.name).fontWeight(.semibold)
                                if let snapshot = model.snapshot(for: project) {
                                    HalleStatusBadge(text: snapshot.health.replacingOccurrences(of: "-", with: " ").capitalized,
                                                     tone: projectHealthTone(snapshot.health))
                                }
                            }
                            if let snapshot = model.snapshot(for: project) {
                                Text(snapshot.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            } else {
                                Text("No generated brief yet").font(.caption).foregroundStyle(.secondary)
                            }
                            HStack(spacing: 8) {
                                Label(PublicUICopy.text("Follow-ups", "Seguimientos"), systemImage: "checklist")
                                Label("\(meetingIndex.count(for: project))", systemImage: "calendar")
                                Label("\(model.sources(for: project).count)", systemImage: "externaldrive")
                                if let latest = model.activity(for: project, meetings: meetingIndex).first {
                                    Text("· active \(latest.date.formatted(.relative(presentation: .named)))")
                                }
                            }.font(.caption2).foregroundStyle(.tertiary)
                        }
                    }.padding(.vertical, 4).tag(project.id)
                        .contextMenu { Button("Edit Project…") { editingProject = project } }
                }
            }
        }
        .sheet(isPresented: $creatingProject) { ProjectEditorView(project: nil) { model.refreshDirectory(); creatingProject = false } }
        .sheet(item: $editingProject) { project in ProjectEditorView(project: project) { model.refreshDirectory(); editingProject = nil } }
        // Account synchronisation writes `aliases.json` on its own; the list reloads when it does.
        .onChange(of: AccountAgendaModel.shared.directoryRevision) { model.refreshDirectory() }
    }

    private func projectHealthTone(_ health: String) -> HalleStatusTone {
        switch health.lowercased() {
        case "on-track", "on track": .success
        case "at-risk", "at risk": .warning
        case "blocked": .error
        default: .neutral
        }
    }
}

struct MeetingsWorkspaceView: View {
    enum Filter: String, CaseIterable { case upcoming = "Upcoming", past = "Past", recordings = "Recordings" }
    let model: WorkspaceViewModel
    @State private var filter: Filter = .recordings
    @State private var query = ""
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $filter) { ForEach(Filter.allCases, id: \.self) { Text($0 == .recordings ? PublicUICopy.text("Recordings", "Grabaciones") : $0 == .upcoming ? PublicUICopy.text("Upcoming", "Próximas") : PublicUICopy.text("Past", "Pasadas")).tag($0) } }.pickerStyle(.segmented)
                TextField(PublicUICopy.text("Filter meetings & recordings", "Filtrar reuniones y grabaciones"), text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
            }.padding(12)
            Divider()
            if filter == .recordings { recordingsList } else { meetingsList }
        }
        .onAppear { revealSelectedMeeting() }
        .onChange(of: model.selection) { _, _ in revealSelectedMeeting() }
    }

    private func revealSelectedMeeting() {
        guard case .meeting(let key) = model.selection,
              let event = model.appState.agenda.first(where: { $0.dedupKey == key })
                ?? model.requestedMeeting.flatMap({ $0.dedupKey == key ? $0 : nil }) else { return }
        filter = event.endTs < Date() ? .past : .upcoming
        query = ""
    }

    private var filteredEvents: [UnifiedEvent] {
        var events = model.appState.agenda
        if let requested = model.requestedMeeting, !events.contains(where: { $0.dedupKey == requested.dedupKey }) {
            events.append(requested)
        }
        return events.filter {
            (filter == .upcoming ? $0.endTs >= Date() : $0.endTs < Date()) &&
            (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || ($0.projectId?.localizedCaseInsensitiveContains(query) ?? false))
        }.sorted { filter == .upcoming ? $0.startTs < $1.startTs : $0.startTs > $1.startTs }
    }
    private var meetingsList: some View {
        List(filteredEvents) { event in EventRowView(event: event) { model.selection = .meeting($0.dedupKey) } }
    }
    private var recordingsList: some View {
        let names = model.projectMeetings.recordingProjectNames
        return List(model.recordings.filter { session in
            query.isEmpty || session.eventTitle.localizedCaseInsensitiveContains(query)
                || names[session.id]?.localizedCaseInsensitiveContains(query) == true
        }) { session in
            Button { model.selection = .recording(session.id) } label: {
                HStack {
                    VStack(alignment: .leading) {
                        Text(session.eventTitle)
                        HStack {
                            Text(session.startedAt, style: .date)
                            if let name = names[session.id] { Label(name, systemImage: "folder") }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(); HalleStatusBadge(text: session.transcriptStatus.rawValue, tone: session.transcriptStatus == .failed ? .error : session.transcriptStatus == .completed ? .success : .warning)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }
}

struct PeopleWorkspaceView: View {
    let model: WorkspaceViewModel
    @State private var query = ""
    @State private var editingPerson: Person?
    @State private var creatingPerson = false
    var body: some View {
        VStack(spacing: 0) {
            HStack { TextField("Search people", text: $query).textFieldStyle(.roundedBorder); Button { creatingPerson = true } label: { Label("New Person", systemImage: "plus") } }.padding(12)
            Divider()
            List(model.people.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.emails.contains(where: { $0.localizedCaseInsensitiveContains(query) }) }) { person in
                Button { model.selection = .person(person.id) } label: {
                    HStack {
                        Image(systemName: "person.crop.circle").font(.title2).foregroundStyle(.secondary)
                        VStack(alignment: .leading) { Text(person.name); Text(person.emails.first ?? "No email signals").font(.caption).foregroundStyle(.secondary) }
                    }
                }.buttonStyle(.plain).contextMenu { Button("Edit Person…") { editingPerson = person } }
            }
        }
        .sheet(isPresented: $creatingPerson) { PersonEditorView(person: nil, projects: model.projects) { model.refreshDirectory(); creatingPerson = false } }
        .sheet(item: $editingPerson) { person in PersonEditorView(person: person, projects: model.projects) { model.refreshDirectory(); editingPerson = nil } }
    }
}

struct SearchWorkspaceView: View {
    let model: WorkspaceViewModel
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search titles and note content", text: Binding(get: { model.searchQuery }, set: { model.searchQuery = $0 }))
                    .textFieldStyle(.plain)
                if model.isSearching { ProgressView().controlSize(.small) }
                Text("\(model.appState.vaultDocuments.count) indexed").font(.caption).foregroundStyle(.secondary)
                Button { Task { await VaultIndex.shared.reindex() } } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("Rebuild vault index")
            }.padding(12)
            Divider()
            if model.searchQuery.isEmpty {
                HalleEmptyState(symbol: "magnifyingglass", title: "Search your vault", detail: "Results are local and limited to indexed Hall-e notes.")
            } else if model.searchResults.isEmpty && !model.isSearching {
                HalleEmptyState(symbol: "doc.text.magnifyingglass", title: "No results", detail: "Try a project, meeting title, or decision keyword.")
            } else {
                List(model.searchResults) { document in
                    Button { model.selection = .document(document.path) } label: {
                        VStack(alignment: .leading, spacing: 3) { Text(document.title); Text(document.path).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }.buttonStyle(.plain)
                }
            }
        }
    }
}

extension TimeInterval {
    var formattedDuration: String {
        let total = max(0, Int(self)); return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
