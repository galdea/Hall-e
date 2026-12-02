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
    @FocusState private var searchFocused: Bool

    private var hasSearchQuery: Bool { !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        NavigationSplitView {
            sidebar
        } content: {
            routeContent
                .navigationSplitViewColumnWidth(min: 350, ideal: 420, max: 620)
                .navigationTitle(hasSearchQuery ? PublicUICopy.text("Search", "Buscar") : model.route.title)
        } detail: {
            detailContent
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 1000, minHeight: 600)
        .safeAreaInset(edge: .top, spacing: 0) { RecordingPromptBanner() }
        .modifier(AudioImportSupport())
        .environment(\.locale, language.locale)
        .id(language.language)
        .sheet(isPresented: $model.showAccountAgenda) {
            AccountAgendaView(localEvents: model.appState.agenda, localDecisions: model.appState.projectDecisions,
                              localProjects: AliasStore.shared.projects, localRecordings: model.appState.recordingIndex.finishedWithSnapshot,
                              focusedID: model.focusedAccountMeetingID)
        }
        .onReceive(NotificationCenter.default.publisher(for: .halleOpenToday)) { notification in
            let epoch = notification.userInfo?["agendaDate"] as? Double
            model.openToday(date: epoch.map(Date.init(timeIntervalSince1970:)))
        }
        .onAppear { claimSearchFocus() }
        .onChange(of: model.pendingSearchFocus) { _, pending in if pending { claimSearchFocus() } }
        .toolbar { toolbarItems }
    }

    private func claimSearchFocus() {
        guard model.pendingSearchFocus else { return }
        model.pendingSearchFocus = false
        searchFocused = true
    }

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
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
            searchField
            // Account and cloud surfaces stay out of the way until there is an
            // account to reach: `WorkspaceVisibility` holds the rules.
            if model.visibility.showsAccountCalendar {
                Button { model.focusedAccountMeetingID = nil; model.showAccountAgenda = true } label: {
                    Label(PublicUICopy.text("Account calendar", "Calendario de la cuenta"), systemImage: "calendar.badge.person.crop")
                }
            }
            if model.visibility.showsCalendarSyncHealth { SyncHealthButton() }
            Button { SettingsWindowController.shared.show() } label: { Image(systemName: "gearshape") }
                .help(L10n.text("common.settings"))
        }
    }

    /// One search field over the whole window. The magnifier carries ⌘F, so the
    /// shortcut lives on the control it focuses rather than on a second button.
    private var searchField: some View {
        HStack(spacing: 4) {
            Button { searchFocused = true } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless).keyboardShortcut("f", modifiers: .command)
                .help(PublicUICopy.text("Search transcripts, projects and people (⌘F)",
                                        "Buscar transcripciones, proyectos y personas (⌘F)"))
            TextField(PublicUICopy.text("Search", "Buscar"),
                      text: Binding(get: { model.searchQuery }, set: { model.searchQuery = $0 }))
                .textFieldStyle(.roundedBorder).frame(width: 220).focused($searchFocused)
                .onExitCommand { model.searchQuery = ""; searchFocused = false }
            if hasSearchQuery {
                Button { model.searchQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help(PublicUICopy.text("Clear search", "Borrar búsqueda"))
            }
        }
    }

    private var sidebar: some View {
        List(selection: $model.route) {
            ForEach(WorkspaceRoute.allCases) { routeRow($0) }
        }
        .navigationTitle(L10n.text("app.name"))
        .navigationSplitViewColumnWidth(min: 180, ideal: 205, max: 250)
    }

    private func routeRow(_ route: WorkspaceRoute) -> some View {
        Label {
            HStack {
                Text(route.title)
                Spacer()
                let badge = model.badge(for: route)
                if badge > 0 { Text("\(badge)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
            }
        } icon: { Image(systemName: route.symbol) }
        .tag(route)
        .accessibilityLabel(route.title)
    }

    @ViewBuilder private var routeContent: some View {
        // A query takes over the list column; the three places stay where they
        // are underneath, and clearing the field puts them straight back.
        if hasSearchQuery {
            WorkspaceSearchResultsView(model: model)
        } else {
            switch model.route {
            case .today: TodayWorkspaceView(model: model)
            case .recordings: RecordingsWorkspaceView(model: model)
            case .projects: ProjectsWorkspaceView(model: model)
            }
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
            if model.route == .today && !hasSearchQuery { todayMeetingContext }
            else {
                HalleEmptyState(symbol: hasSearchQuery ? "magnifyingglass" : model.route.symbol,
                                title: hasSearchQuery ? PublicUICopy.text("Search", "Buscar") : model.route.title,
                                detail: detailPrompt)
            }
        }
    }

    private var todayMeetingContext: some View {
        WorkspaceTodayMeetingContext(model: model)
    }

    private var missingSelection: some View {
        HalleEmptyState(symbol: "questionmark.folder",
                        title: PublicUICopy.text("Item unavailable", "Elemento no disponible"),
                        detail: PublicUICopy.text("It may have moved or been removed.",
                                                  "Puede que se haya movido o eliminado."))
    }

    private var detailPrompt: String {
        if hasSearchQuery {
            return PublicUICopy.text("Select a result to open it.", "Selecciona un resultado para abrirlo.")
        }
        switch model.route {
        case .today: return L10n.text("meeting.noSelection.detail")
        case .recordings: return PublicUICopy.text("Select a recording to read its transcript and notes.",
                                                   "Selecciona una grabación para leer su transcripción y notas.")
        case .projects: return PublicUICopy.text("Select a project to see its brief and context.",
                                                 "Selecciona un proyecto para ver su resumen y contexto.")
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

/// Which day the agenda shows. It replaces the old Upcoming / Past segmented
/// control: the same events, reached one day at a time instead of two buckets.
private struct AgendaDayBar: View {
    @Binding var day: Date?
    @State private var clock = SharedClock.shared
    private let calendar = Calendar.current

    var body: some View {
        let shown = day ?? clock.now
        HStack(spacing: 8) {
            Button { step(-1, from: shown) } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.borderless)
                .accessibilityLabel(PublicUICopy.text("Previous day", "Día anterior"))
            Text(title(shown)).font(.headline)
            Button { step(1, from: shown) } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.borderless)
                .accessibilityLabel(PublicUICopy.text("Next day", "Día siguiente"))
            Spacer()
            if day != nil {
                Button(PublicUICopy.text("Today", "Hoy")) { day = nil }.buttonStyle(.link)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .readsSharedClock(clock)
    }

    private func title(_ shown: Date) -> String {
        calendar.isDateInToday(shown)
            ? PublicUICopy.text("Today", "Hoy")
            : shown.formatted(.dateTime.weekday(.wide).day().month(.abbreviated)
                .locale(AppLanguageStore.shared.locale))
    }

    private func step(_ days: Int, from shown: Date) {
        guard let next = calendar.date(byAdding: .day, value: days, to: shown) else { return }
        day = calendar.isDateInToday(next) ? nil : calendar.startOfDay(for: next)
    }
}

/// What used to be the Inbox route: the same items, in the place where the day
/// is already being read.
private struct AttentionSection: View {
    let model: WorkspaceViewModel

    var body: some View {
        let items = model.attentionItems
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Label(PublicUICopy.text("Needs your attention", "Necesita tu atención"),
                          systemImage: "exclamationmark.circle")
                        .font(.subheadline.weight(.semibold))
                    Text("\(items.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                }.padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(items) { item in row(item) }
                    }
                }.frame(maxHeight: items.count > 3 ? 160 : .infinity).fixedSize(horizontal: false, vertical: items.count <= 3)
            }
            Divider()
        }
    }

    private func row(_ item: AttentionItem) -> some View {
        Button { recover(item) } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol(item.kind)).foregroundStyle(tone(item.severity).color).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).fontWeight(.medium).foregroundStyle(.primary)
                    Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(); Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(.plain)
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

struct TodayWorkspaceView: View {
    let model: WorkspaceViewModel
    var body: some View {
        VStack(spacing: 0) {
            FinishSetupRow()
            AttentionSection(model: model)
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
                    Button(PublicUICopy.text("View recordings", "Ver grabaciones")) { model.route = .recordings }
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
                VStack(spacing: 0) {
                    AgendaDayBar(day: Binding(get: { model.agendaDay }, set: { model.agendaDay = $0 }))
                    Divider()
                    AgendaView(events: model.appState.agenda, hasAccounts: !model.appState.accounts.isEmpty,
                               day: model.agendaDay, showsHero: true) {
                        model.selection = .meeting($0.dedupKey)
                    }
                }
            }
        }
    }
}

struct ProjectsWorkspaceView: View {
    let model: WorkspaceViewModel
    @State private var editingProject: Project?
    @State private var creatingProject = false
    var body: some View {
        let meetingIndex = model.projectMeetings
        VStack(spacing: 0) {
            HStack {
                Spacer()
                if model.visibility.showsProjectSyncStatus {
                    ProjectSyncStatusView(model: AccountAgendaModel.shared) { model.refreshDirectory() }
                }
                Button { creatingProject = true } label: {
                    Label(PublicUICopy.text("New project", "Nuevo proyecto"), systemImage: "plus")
                }
            }.padding(12)
            Divider()
            if model.projects.isEmpty {
                HalleEmptyState(symbol: "folder.badge.plus",
                                title: PublicUICopy.text("No projects", "Sin proyectos"),
                                detail: PublicUICopy.text("Create a project to group meetings, transcripts and notes.",
                                                          "Crea un proyecto para agrupar reuniones, transcripciones y notas."))
            }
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
                                Text(PublicUICopy.text("No generated brief yet", "Aún sin resumen generado"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            HStack(spacing: 8) {
                                Label(PublicUICopy.text("Follow-ups", "Seguimientos"), systemImage: "checklist")
                                Label("\(meetingIndex.count(for: project))", systemImage: "calendar")
                                Label("\(model.sources(for: project).count)", systemImage: "externaldrive")
                                if let latest = model.activity(for: project, meetings: meetingIndex).first {
                                    Text("· " + latest.date.formatted(.relative(presentation: .named)
                                        .locale(AppLanguageStore.shared.locale)))
                                }
                            }.font(.caption2).foregroundStyle(.tertiary)
                        }
                    }.padding(.vertical, 4).tag(project.id)
                        .contextMenu {
                            Button(PublicUICopy.text("Edit project…", "Editar proyecto…")) { editingProject = project }
                        }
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

/// The transcript home: every recording and every imported transcript in one
/// list, narrowed by what needs review, by project, by person and by date.
struct RecordingsWorkspaceView: View {
    let model: WorkspaceViewModel
    @State private var filter = RecordingsFilter()
    @State private var editingPeople = false

    private var person: Person? { filter.personID.flatMap { id in model.people.first { $0.id == id } } }

    var body: some View {
        // The date filter is day-grained, so it reads the clock once per
        // render rather than rebuilding every row on every shared-clock tick.
        let rows = RecordingsBrowser.rows(model.recordingRows, matching: filter, person: person, now: Date())
        VStack(spacing: 0) {
            filterBar
            Divider()
            if rows.isEmpty { emptyState } else { list(rows) }
        }
        .sheet(isPresented: $editingPeople) {
            PeopleDirectorySheet(model: model) { editingPeople = false }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Toggle(isOn: $filter.needsReviewOnly) {
                Text(PublicUICopy.text("Needs review", "Por revisar"))
            }.toggleStyle(.button)

            Picker(PublicUICopy.text("Project", "Proyecto"), selection: $filter.projectID) {
                Text(PublicUICopy.text("Any project", "Cualquier proyecto")).tag(String?.none)
                ForEach(model.projects) { Text($0.name).tag(String?.some($0.id)) }
            }.pickerStyle(.menu).labelsHidden().frame(maxWidth: 160)

            Menu {
                Button(PublicUICopy.text("Anyone", "Cualquiera")) { filter.personID = nil }
                ForEach(model.people) { person in
                    Button(person.name) { filter.personID = person.id }
                }
                Divider()
                Button(PublicUICopy.text("Edit people…", "Editar personas…")) { editingPeople = true }
            } label: {
                Label(person?.name ?? PublicUICopy.text("Anyone", "Cualquiera"), systemImage: "person")
            }.frame(maxWidth: 160)

            Picker(PublicUICopy.text("Date", "Fecha"), selection: $filter.period) {
                ForEach(RecordingsFilter.Period.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.menu).labelsHidden().frame(maxWidth: 150)

            Spacer()
            if filter.isActive {
                Button(PublicUICopy.text("Clear", "Limpiar")) { filter = RecordingsFilter() }.buttonStyle(.link)
            }
        }.padding(12)
    }

    private var emptyState: some View {
        HalleEmptyState(symbol: "waveform",
                        title: filter.isActive
                            ? PublicUICopy.text("Nothing matches these filters", "Nada coincide con estos filtros")
                            : PublicUICopy.text("No recordings yet", "Aún no hay grabaciones"),
                        detail: filter.isActive
                            ? PublicUICopy.text("Clear a filter to see more.", "Quita un filtro para ver más.")
                            : PublicUICopy.text("Start a recording, or import audio or a transcript from the toolbar.",
                                                "Inicia una grabación o importa audio o una transcripción desde la barra superior."))
    }

    private func list(_ rows: [RecordingRow]) -> some View {
        List(rows, selection: Binding<UUID?>(get: {
            if case .recording(let id) = model.selection { id } else { nil }
        }, set: { model.selection = $0.map(WorkspaceSelection.recording) })) { row in
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.title)
                    HStack(spacing: 8) {
                        Text(row.date, style: .date)
                        if let name = row.projectName { Label(name, systemImage: "folder") }
                        if let origin = originLabel(row.origin) { Label(origin, systemImage: "square.and.arrow.down") }
                        if row.isTextOnly { Label(PublicUICopy.text("Transcript only", "Solo transcripción"), systemImage: "doc.text") }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                HalleStatusBadge(text: row.status.displayLabel, tone: tone(row.status))
            }.padding(.vertical, 2).tag(row.id)
        }
    }

    private func originLabel(_ origin: RecordingRow.Origin) -> String? {
        switch origin {
        case .recorded: String?.none
        case .importedFile: PublicUICopy.text("Imported", "Importada")
        case .importedFromAccount: PublicUICopy.text("From your account", "De tu cuenta")
        }
    }

    private func tone(_ status: TranscriptStatus) -> HalleStatusTone {
        switch status { case .completed: .success; case .failed: .error; case .inProgress, .pending: .warning }
    }
}

/// People are a filter in Recordings now; keeping and editing them lives
/// behind that filter rather than in a place of its own.
struct PeopleDirectorySheet: View {
    let model: WorkspaceViewModel
    let onClose: () -> Void
    @State private var query = ""
    @State private var editingPerson: Person?
    @State private var creatingPerson = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(PublicUICopy.text("People", "Personas")).font(.headline)
                Spacer()
                Button(PublicUICopy.text("Done", "Listo")) { onClose() }.keyboardShortcut(.defaultAction)
            }.padding(12)
            Divider()
            HStack {
                TextField(PublicUICopy.text("Search people", "Buscar personas"), text: $query)
                    .textFieldStyle(.roundedBorder)
                Button { creatingPerson = true } label: {
                    Label(PublicUICopy.text("New person", "Nueva persona"), systemImage: "plus")
                }
            }.padding(12)
            List(model.people.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.emails.contains(where: { $0.localizedCaseInsensitiveContains(query) }) }) { person in
                Button { editingPerson = person } label: {
                    HStack {
                        Image(systemName: "person.crop.circle").font(.title2).foregroundStyle(.secondary)
                        VStack(alignment: .leading) {
                            Text(person.name)
                            Text(person.emails.first ?? PublicUICopy.text("No email signals", "Sin señales de correo"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .frame(minWidth: 460, minHeight: 420)
        .sheet(isPresented: $creatingPerson) { PersonEditorView(person: nil, projects: model.projects) { model.refreshDirectory(); creatingPerson = false } }
        .sheet(item: $editingPerson) { person in PersonEditorView(person: person, projects: model.projects) { model.refreshDirectory(); editingPerson = nil } }
    }
}

/// Toolbar search results: transcripts first, then projects, people and notes.
struct WorkspaceSearchResultsView: View {
    let model: WorkspaceViewModel

    var body: some View {
        let results = model.groupedSearchResults
        Group {
            if results.isEmpty && !model.isSearching {
                HalleEmptyState(symbol: "doc.text.magnifyingglass",
                                title: PublicUICopy.text("No results", "Sin resultados"),
                                detail: PublicUICopy.text("Try a meeting title, a project, or someone’s name.",
                                                          "Prueba con el título de una reunión, un proyecto o el nombre de alguien."))
            } else {
                List {
                    section(PublicUICopy.text("Transcripts", "Transcripciones"), results.transcripts)
                    section(PublicUICopy.text("Projects", "Proyectos"), results.projects)
                    section(PublicUICopy.text("People", "Personas"), results.people)
                    notesSection(results.notes)
                }
            }
        }
    }

    @ViewBuilder private func section(_ title: String, _ results: [WorkspaceSearchResult]) -> some View {
        if !results.isEmpty {
            Section(title) { ForEach(results) { row($0) } }
        }
    }

    @ViewBuilder private func notesSection(_ results: [WorkspaceSearchResult]) -> some View {
        if !results.isEmpty || model.isSearching {
            Section {
                if model.isSearching && results.isEmpty { ProgressView().controlSize(.small) }
                ForEach(results) { row($0) }
            } header: {
                HStack {
                    Text(PublicUICopy.text("Notes", "Notas"))
                    Spacer()
                    Button { Task { await VaultIndex.shared.reindex() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help(PublicUICopy.text("Rebuild the note index (\(model.appState.vaultDocuments.count) indexed)",
                                                "Reconstruir el índice de notas (\(model.appState.vaultDocuments.count) indexadas)"))
                }
            }
        }
    }

    private func row(_ result: WorkspaceSearchResult) -> some View {
        Button { model.selection = result.selection } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title)
                if let detail = result.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

extension TimeInterval {
    var formattedDuration: String {
        let total = max(0, Int(self)); return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
