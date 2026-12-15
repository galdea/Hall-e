import SwiftUI
import AppKit
import GRDB

/// Which meeting the Today detail shows follows the clock, so it is its own view
/// and a tick does not re-evaluate the whole split view, sidebar included.
private struct WorkspaceTodayMeetingContext: View {
    let model: WorkspaceViewModel
    @State private var clock = SharedClock.shared

    var body: some View {
        Group {
            if let event = WorkspaceTodayFocus.meeting(in: model.appState.agenda, day: model.agendaDay,
                                                       now: clock.now) {
                WorkspaceMeetingInspector(event: event, model: model)
            } else {
                HalleEmptyState(symbol: "calendar", title: PublicUICopy.text("No current or upcoming meeting", "No hay reuniones en curso ni próximas"),
                                detail: PublicUICopy.text("When a timed meeting is in progress or coming up, its details will appear here.", "Los detalles de una reunión en curso o próxima aparecerán aquí."))
            }
        }
        .readsSharedClock(clock)
    }
}

/// Which meeting the Today detail offers when none is selected.
@MainActor enum WorkspaceTodayFocus {
    /// Months the Today column already synced, and when.
    static var monthSyncs = RangeSyncThrottle()

    /// Today: the same rule as the popover and the status menu —
    /// `WorkspaceNavigation.nextMeeting`, limited to today — so a declined or
    /// finished meeting is never the one put forward. Another day: the same
    /// rule over that day's meetings, so a declined one is not offered there
    /// either.
    static func meeting(in events: [UnifiedEvent], day: Date?, now: Date,
                        calendar: Calendar = .current) -> UnifiedEvent? {
        let dayStart = calendar.startOfDay(for: day ?? now)
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return nil }
        return WorkspaceNavigation.nextMeeting(
            in: events.filter { TimelineBuilder.covers($0, dayStart: dayStart, dayEnd: dayEnd, calendar: calendar) },
            now: now)
    }
}

private struct WorkspaceMeetingInspector: View {
    let event: UnifiedEvent
    let model: WorkspaceViewModel
    @State private var account = AccountAgendaModel.shared

    var body: some View {
        VStack(spacing: 0) {
            if let mirror = account.cache.visible.first(where: { $0.matchesGoogleSources(event.sources) }) {
                Button(PublicUICopy.text("Open account meeting and recordings", "Abrir reunión y grabaciones de la cuenta")) {
                    model.focusedAccountMeetingID = mirror.id
                    model.showAccountAgenda = true
                }.padding(.vertical, 6)
            }
            MeetingInspectorView(event: event, model: model)
        }
    }
}

struct WorkspaceRootView: View {
    @State var model = WorkspaceViewModel()
    @State private var language = AppLanguageStore.shared
    @State private var recorder = RecordingService.shared
    /// Drives the native toolbar search field. `.searchFocused` would be the
    /// direct way to put the caret in it, but it is macOS 15 and this app ships
    /// to macOS 14, so presentation is what focuses the field here.
    @State private var searchPresented = false

    private var hasSearchQuery: Bool { !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    @State private var hallAccount = AccountAgendaModel.shared

    @ViewBuilder var body: some View {
        AccountEntryView { signedInWorkspace }
    }

    private var signedInWorkspace: some View {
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
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                RecordingPromptBanner()
                AccountTranscriptRemovalNotice(model: .shared)
                PendingInvitationsBanner()
                SharedWithMeRemovedNotices()
            }
        }
        .modifier(AudioImportSupport())
        .environment(\.locale, language.locale)
        .id(language.language)
        // A sheet is its own presentation: it does not inherit the locale set
        // on the view that presents it, so each one is given it again.
        .sheet(item: $model.newGoogleEvent) { selected in
            GoogleEventEditor(day: selected.day).environment(\.locale, language.locale)
        }
        .sheet(isPresented: $model.showAccountAgenda) {
            AccountAgendaView(localEvents: model.appState.agenda, localDecisions: model.appState.projectDecisions,
                              localProjects: AliasStore.shared.projects, localRecordings: model.appState.recordingIndex.finishedWithSnapshot,
                              focusedID: model.focusedAccountMeetingID)
                .environment(\.locale, language.locale)
        }
        .onReceive(NotificationCenter.default.publisher(for: .halleOpenToday)) { notification in
            let epoch = notification.userInfo?["agendaDate"] as? Double
            model.openToday(date: epoch.map(Date.init(timeIntervalSince1970:)))
        }
        .onAppear { claimSearchFocus() }
        .onChange(of: model.pendingSearchFocus) { _, pending in if pending { claimSearchFocus() } }
        .searchable(text: Binding(get: { model.searchQuery }, set: { model.searchQuery = $0 }),
                    isPresented: $searchPresented, placement: .toolbar,
                    prompt: Text(PublicUICopy.text("Search", "Buscar")))
        .toolbar { toolbarItems }
    }

    /// Asks the toolbar search field for the caret: ⌘F from the main menu, or a
    /// Mac restored from the retired Search route. The field has to be in the
    /// hierarchy first — on a fresh window `onAppear` runs before the toolbar
    /// has one — so the request waits a turn of the run loop.
    private func claimSearchFocus() {
        guard model.pendingSearchFocus else { return }
        model.pendingSearchFocus = false
        DispatchQueue.main.async { searchPresented = true }
    }

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            if recorder.isRecording {
                // ADR 0011 D3: finalize a running screen clip before the audio
                // stops, so the pipeline's copy of the session cannot lose it.
                // The elapsed time is its own text; the button says what it does.
                Text(recorder.elapsed.formattedDuration).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(PublicUICopy.text("Recording time", "Tiempo de grabación") + " "
                                        + recorder.elapsed.formattedDuration)
                Button { ScreenRecordingCenter.stopMeetingRecording() } label: {
                    Label(PublicUICopy.text("Stop recording", "Detener grabación"), systemImage: "stop.fill")
                        .foregroundStyle(.red)
                }
                .help(PublicUICopy.text("Stop recording", "Detener grabación"))
                .accessibilityLabel(PublicUICopy.text("Stop recording", "Detener grabación"))
            } else {
                Button { WorkspaceNavigation.startRecording() } label: {
                    Label(PublicUICopy.text("Start recording", "Iniciar grabación"), systemImage: "record.circle")
                }
            }
            AudioImportImportButton()
            // Account and cloud surfaces stay out of the way until there is an
            // account to reach: `WorkspaceVisibility` holds the rules.
            if hallAccount.account != nil || model.visibility.showsAccountCalendar {
                Button { model.focusedAccountMeetingID = nil; model.showAccountAgenda = true } label: {
                    Label(PublicUICopy.text("Account calendar", "Calendario de la cuenta"), systemImage: "calendar.badge.person.crop")
                }
            }
            if model.visibility.showsCalendarSyncHealth { SyncHealthButton() }
            Button { SettingsWindowController.shared.show() } label: {
                Label(L10n.text("common.settings"), systemImage: "gearshape")
            }
            .labelStyle(.iconOnly)
            .help(L10n.text("common.settings"))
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
            if let event = model.todayEvents.first(where: { $0.dedupKey == key }) {
                WorkspaceMeetingInspector(event: event, model: model)
            } else { missingMeeting }
        case .project(let id):
            if let project = model.projects.first(where: { $0.id == id }) { ProjectDetailView(project: project, model: model) }
            else { missingSelection }
        case .sharedProject(let id):
            if AccountAgendaModel.shared.sharedProjectsUIEnabled { SharedWithMeDetailView(projectID: id) }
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
            if let person = model.people.first(where: { $0.id == id }) {
                PersonDetailPane(person: person, model: model)
            }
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

    /// A meeting that is neither on the agenda nor in the database — removed
    /// from the calendar, or dropped by a sync while it was being read.
    private var missingMeeting: some View {
        HalleEmptyState(symbol: "calendar.badge.exclamationmark",
                        title: PublicUICopy.text("Meeting unavailable", "Reunión no disponible"),
                        detail: PublicUICopy.text("This meeting is no longer on your calendar.",
                                                  "Esta reunión ya no está en tu calendario."))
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

/// A person opens read-only — who they are, their projects and their signals —
/// with the editor one explicit step away, so browsing people never means
/// landing in a form.
private struct PersonDetailPane: View {
    let person: Person
    let model: WorkspaceViewModel
    @State private var editing = false

    var body: some View {
        PersonDetailView(person: person, projects: model.projects, onEdit: { editing = true })
            .sheet(isPresented: $editing) {
                PersonEditorView(person: person, projects: model.projects) {
                    model.refreshDirectory(); editing = false
                }
            }
    }
}

/// A quiet one-line offer, not a banner: it shows only while recording or
/// transcription is still unusable, and never comes back once waved off.
struct FinishSetupRow: View {
    @State private var readyToMeet = true
    /// One readiness snapshot at a time: every app activation asks for one, and
    /// they must not queue up behind an unanswered Keychain dialog.
    @State private var checkingReadiness = false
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
        guard !checkingReadiness else { return }
        checkingReadiness = true
        Task { @MainActor in
            defer { checkingReadiness = false }
            readyToMeet = await SetupReadiness.current().readyToMeet
        }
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
        HStack(alignment: .center, spacing: 8) {
            Button { recover(item) } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: symbol(item.kind)).foregroundStyle(tone(item.severity).color).frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).fontWeight(.medium).foregroundStyle(.primary)
                        Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    if item.retrySessionID == nil && !item.isProcessing {
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            if let sessionID = item.retrySessionID {
                Button(PublicUICopy.text("Retry", "Reintentar")) {
                    RecordingCoordinator.requestTranscription(sessionID: sessionID)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if item.isProcessing {
                Text(PublicUICopy.text("Transcribing…", "Transcribiendo…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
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
    @State private var month = Date()
    private var privateMeetings: [AccountMeeting] {
        AccountMeeting.forSchedule(AccountAgendaModel.shared.cache.visible, alongside: model.todayEvents)
    }
    private var monthStart: Date { MonthGridRules.monthStart(month, calendar: .current) }

    var body: some View {
        VStack(spacing: 0) {
            FinishSetupRow()
            AttentionSection(model: model)
            // One navigator: the month on the left, previous / Today / next on
            // the right. The day bar that stood under the grid repeated it one
            // day at a time; the grid is the day picker.
            HStack {
                Text(CalendarFormat.monthTitle(month, locale: AppLanguageStore.shared.locale)).font(.headline)
                Spacer()
                PeriodNavigator(previousLabel: PublicUICopy.text("Previous month", "Mes anterior"),
                                nextLabel: PublicUICopy.text("Next month", "Mes siguiente"),
                                onPrevious: { shiftMonth(-1) },
                                onToday: { model.openDay(nil); month = .now },
                                onNext: { shiftMonth(1) },
                                isOnToday: model.agendaDay == nil
                                    && Calendar.current.isDate(month, equalTo: .now, toGranularity: .month))
            }.padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 6)
            // `openDay`, not `openToday`: picking a day must not close the
            // meeting that is open in the detail column.
            MonthGridView(events: model.todayEvents, anchor: month,
                          selectedDay: Binding(get: { model.agendaDay ?? .now }, set: { model.openDay($0) }),
                          accountMeetings: privateMeetings) { date in
                month = date
            }
            todayContent
        }
        .onAppear { month = model.agendaDay ?? .now }
        .onChange(of: model.agendaDay) { _, day in month = day ?? .now }
        // The month on screen, not just the day picked in it: paging the grid
        // used to show whatever happened to be synced already.
        .task(id: monthStart) {
            // Throttled across appearances: coming back to Today, or paging
            // back to a month just seen, is not a reason to sync it again.
            guard !DebugFixtures.isActive,
                  let interval = Calendar.current.dateInterval(of: .month, for: monthStart),
                  WorkspaceTodayFocus.monthSyncs.shouldSync("\(Int(interval.start.timeIntervalSince1970))",
                                                            now: Date()) else { return }
            await SyncCoordinator.shared.syncRange(interval.start, interval.end)
        }
    }

    /// Paging selects the 1st of the new month, as the popover does: the
    /// selection used to stay behind in a month no longer on screen, with the
    /// list below still showing it.
    private func shiftMonth(_ delta: Int) {
        let calendar = Calendar.current
        guard let shifted = calendar.date(byAdding: .month, value: delta, to: monthStart) else { return }
        month = shifted
        model.openDay(shifted)
    }

    @ViewBuilder private var todayContent: some View {
        // A meeting opened from the database fallback is not on the agenda any
        // more; it still belongs in the list beside its own inspector.
        let events = model.todayEvents
        Group {
            if model.agendaDay == nil && model.appState.accounts.isEmpty && events.isEmpty && privateMeetings.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    Text(PublicUICopy.text("No meetings yet", "Aún no hay reuniones")).font(.title2.bold())
                    Text(PublicUICopy.text("Connect a calendar to see your agenda and meeting reminders here.", "Conecta un calendario para ver tu agenda y tus recordatorios aquí."))
                        .foregroundStyle(.secondary)
                    // The primary action is the one the sentence above asks for.
                    Button(PublicUICopy.text("Connect calendar", "Conectar calendario")) {
                        SettingsWindowController.shared.show(section: .account)
                    }
                    .buttonStyle(.borderedProminent)
                    Button(PublicUICopy.text("View recordings", "Ver grabaciones")) { model.route = .recordings }
                        .buttonStyle(.link)
                    if !model.recordings.isEmpty {
                        Text(PublicUICopy.text("Recent recordings", "Grabaciones recientes")).font(.headline)
                        ForEach(Array(model.recordings.prefix(5))) { recording in
                            Button { model.selection = .recording(recording.id) } label: {
                                Label(CalendarFormat.dateTime(recording.startedAt, locale: AppLanguageStore.shared.locale),
                                      systemImage: "waveform")
                            }.buttonStyle(.plain)
                        }
                    }
                    Spacer()
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let day = model.agendaDay ?? .now
                VStack(spacing: 0) {
                    SelectedDayHeader(day: model.agendaDay) { model.newGoogleEvent = .init(day: $0) }
                    // No card above the list: it repeated, with its own Join
                    // and Record, the meeting the detail column already shows.
                    AgendaView(events: events, hasAccounts: !model.appState.accounts.isEmpty,
                               day: model.agendaDay,
                               accountMeetings: privateMeetings.filter { $0.occurs(on: day, calendar: .current) },
                               shownInDetail: meetingShownInDetail) {
                        model.selection = .meeting($0.dedupKey)
                    }
                }
            }
        }
    }

    /// The meeting the detail column is showing: the one selected, or — with
    /// nothing selected — the default the column picks by the clock
    /// (`WorkspaceTodayMeetingContext`, same rule and same events). Its row is
    /// marked and draws no Join / Record of its own; the inspector beside it
    /// has them, labelled, and Note too.
    private var meetingShownInDetail: (Date) -> String? {
        let selection = model.selection
        let agenda = model.appState.agenda
        let day = model.agendaDay
        let searching = !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return { now in
            switch selection {
            case .meeting(let key): key
            case nil: searching ? nil : WorkspaceTodayFocus.meeting(in: agenda, day: day, now: now)?.dedupKey
            default: nil
            }
        }
    }
}

struct ProjectsWorkspaceView: View {
    let model: WorkspaceViewModel
    @State private var editingProject: Project?
    @State private var creatingProject = false
    @State private var sharedLibrary = SharedWithMeLibrary.shared
    /// Other people's projects appear only behind the shared-projects condition, and only when
    /// there is something to show or to say about them.
    private var showsShared: Bool {
        guard AccountAgendaModel.shared.sharedProjectsUIEnabled, AccountAgendaModel.shared.account != nil else { return false }
        if !sharedLibrary.projects.isEmpty { return true }
        switch sharedLibrary.listState {
        case .savedCopy, .failed: return true
        case .idle, .loading, .current: return false
        }
    }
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
            if model.projects.isEmpty && !showsShared {
                HalleEmptyState(symbol: "folder.badge.plus",
                                title: PublicUICopy.text("No projects", "Sin proyectos"),
                                detail: PublicUICopy.text("Create a project to group meetings, transcripts and notes.",
                                                          "Crea un proyecto para agrupar reuniones, transcripciones y notas."))
            }
            else {
                List(selection: Binding<WorkspaceSelection?>(get: {
                    switch model.selection {
                    case .project, .sharedProject: model.selection
                    default: nil
                    }
                }, set: { model.selection = $0 })) {
                  // The person's own projects. Shared ones are a different type in their own
                  // section below and never enter `model.projects`.
                  ForEach(model.projects) { project in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(project.name).fontWeight(.semibold)
                                if let snapshot = model.snapshot(for: project),
                                   ProjectDetailCopy.needsAttention(snapshot.health) {
                                    HalleStatusBadge(text: ProjectDetailCopy.health(snapshot.health),
                                                     tone: projectHealthTone(snapshot.health))
                                }
                            }
                            if let snapshot = model.snapshot(for: project) {
                                Text(snapshot.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            } else {
                                Text(PublicUICopy.text("No brief yet", "Aún sin resumen"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            HStack(spacing: 8) {
                                Label("\(meetingIndex.count(for: project))", systemImage: "calendar")
                                Label("\(model.sources(for: project).count)", systemImage: "externaldrive")
                                if let latest = model.activity(for: project, meetings: meetingIndex).first {
                                    Text("· " + latest.date.formatted(.relative(presentation: .named)
                                        .locale(AppLanguageStore.shared.locale)))
                                }
                            }.font(.caption2).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 4).tag(WorkspaceSelection.project(project.id))
                        .contextMenu {
                            Button(PublicUICopy.text("Edit project…", "Editar proyecto…")) { editingProject = project }
                        }
                  }
                  if showsShared { SharedWithMeListSection(library: sharedLibrary) }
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
    @State private var transcriptAccount: AccountConnection?
    private let accountAgenda = AccountAgendaModel.shared

    private var person: Person? { filter.personID.flatMap { id in model.people.first { $0.id == id } } }

    var body: some View {
        // The date filter is day-grained, so it reads the clock once per
        // render rather than rebuilding every row on every shared-clock tick.
        let rows = RecordingsBrowser.rows(model.recordingRows, matching: filter, person: person, now: Date())
        VStack(spacing: 0) {
            if let account = accountAgenda.account, !account.expired {
                Button {
                    transcriptAccount = account
                } label: {
                    HStack {
                        Label(PublicUICopy.text("Account transcripts", "Transcripciones de mi cuenta"), systemImage: "icloud")
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(12).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("openAccountTranscripts")
                Divider()
            }
            filterBar
            Divider()
            if rows.isEmpty { emptyState } else { list(rows) }
        }
        .sheet(isPresented: $editingPeople) {
            PeopleDirectorySheet(model: model) { editingPeople = false }
        }
        .sheet(item: $transcriptAccount) { expected in
            AccountTranscriptsView(model: accountAgenda, expected: expected)
        }
        .onChange(of: accountAgenda.account) { _, current in
            if current != transcriptAccount { transcriptAccount = nil }
        }
    }

    /// Four filters, a 350pt list column and two languages: spelling each one
    /// out truncated them to "Needs rev…", "Any proj…", "Anyo…" at the column's
    /// minimum. Every control now carries an icon and a short label — the
    /// chosen value once there is one — and the bar wraps onto a second row
    /// rather than squeezing four controls into one, while the full wording
    /// stays in the menu, the tooltip and the accessibility label.
    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            // Measured at its ideal width: nothing here may shrink, or this
            // candidate would always "fit" and nothing would ever wrap.
            HStack(spacing: 8) {
                reviewToggle
                projectMenu(flexible: false)
                personMenu(flexible: false)
                dateMenu
                Spacer(minLength: 0)
                clearButton
            }
            // The last candidate is used whether or not it fits, so this one
            // has to survive a column narrower than it wants. The two controls
            // carrying a name may give ground; the fixed words — Review, the
            // date and Clear — hold theirs, so a long name is the only thing
            // that can ever be cut, and Clear stays reachable.
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    reviewToggle
                    projectMenu(flexible: true)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    personMenu(flexible: true)
                    dateMenu
                    Spacer(minLength: 0)
                    clearButton
                }
            }
        }.padding(12)
    }

    /// The project this filter resolves to. A project that has been deleted
    /// since it was chosen resolves to nothing, and the control says so.
    private var projectName: String? {
        filter.projectID.flatMap { id in model.projects.first { $0.id == id }?.name }
    }

    /// One line, cut at the end rather than wrapped: a filter bar two lines
    /// tall per control would be its own kind of mess.
    private func chip(_ label: RecordingsFilterLabel, symbol: String) -> some View {
        Label(label.short, systemImage: symbol)
            .fontWeight(label.isSet ? .semibold : .regular)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    /// A control whose wording is ours rather than the user's keeps its full
    /// width and takes the room first, so a long name never pushes a fixed
    /// word — or Clear — out of the bar.
    private var reviewToggle: some View {
        let label = RecordingsFilterCopy.needsReview(filter.needsReviewOnly)
        return Toggle(isOn: $filter.needsReviewOnly) {
            Label(label.short, systemImage: "exclamationmark.circle").lineLimit(1)
        }
        .toggleStyle(.button)
        .fixedSize()
        .layoutPriority(1)
        .help(label.full)
        .accessibilityLabel(label.full)
    }

    /// `flexible` lets the control give width back when the row is narrower
    /// than the four filters want — only in the wrapped fallback, where
    /// something has to give, and only on the name this control carries.
    private func projectMenu(flexible: Bool) -> some View {
        let label = RecordingsFilterCopy.project(named: projectName)
        return Menu {
            Picker(PublicUICopy.text("Project", "Proyecto"), selection: $filter.projectID) {
                Text(RecordingsFilterCopy.anyProject).tag(String?.none)
                ForEach(model.projects) { Text($0.name).tag(String?.some($0.id)) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            chip(label, symbol: "folder")
        }
        .fixedSize(horizontal: !flexible, vertical: true)
        .help(label.full)
        .accessibilityLabel(PublicUICopy.text("Filter by project", "Filtrar por proyecto"))
        .accessibilityValue(label.full)
    }

    private func personMenu(flexible: Bool) -> some View {
        let label = RecordingsFilterCopy.person(named: person?.name)
        return Menu {
            Picker(PublicUICopy.text("Person", "Persona"), selection: $filter.personID) {
                Text(RecordingsFilterCopy.anyone).tag(String?.none)
                ForEach(model.people) { Text($0.name).tag(String?.some($0.id)) }
            }.pickerStyle(.inline).labelsHidden()
            Divider()
            Button(PublicUICopy.text("Edit people…", "Editar personas…")) { editingPeople = true }
        } label: {
            chip(label, symbol: "person")
        }
        .fixedSize(horizontal: !flexible, vertical: true)
        .help(label.full)
        .accessibilityLabel(PublicUICopy.text("Filter by person", "Filtrar por persona"))
        .accessibilityValue(label.full)
    }

    private var dateMenu: some View {
        let label = RecordingsFilterCopy.period(filter.period)
        return Menu {
            Picker(PublicUICopy.text("Date", "Fecha"), selection: $filter.period) {
                ForEach(RecordingsFilter.Period.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            chip(label, symbol: "calendar")
        }
        .fixedSize()
        .layoutPriority(1)
        .help(label.full)
        .accessibilityLabel(PublicUICopy.text("Filter by date", "Filtrar por fecha"))
        .accessibilityValue(label.full)
    }

    /// Kept in the layout while no filter is set, so turning one on never
    /// reflows the bar — it only makes this button visible.
    private var clearButton: some View {
        Button(PublicUICopy.text("Clear", "Limpiar")) { filter = RecordingsFilter() }
            .buttonStyle(.link)
            .fixedSize()
            .layoutPriority(1)
            .disabled(!filter.isActive)
            .opacity(filter.isActive ? 1 : 0)
            .accessibilityHidden(!filter.isActive)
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
                        if row.wasAudioPruned {
                            Label(PublicUICopy.text("Transcript kept", "Transcripción guardada"), systemImage: "doc.text")
                        } else if row.isTextOnly {
                            Label(PublicUICopy.text("Transcript only", "Solo transcripción"), systemImage: "doc.text")
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                // "Ready" on every finished recording says nothing; the three
                // other states are the ones worth a pill.
                if row.status != .completed {
                    HalleStatusBadge(text: row.status.displayLabel, tone: tone(row.status))
                }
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
            // Opening a person reads them; editing is the second, explicit
            // action, so the directory can be browsed without a form opening.
            List(filteredPeople) { person in
                HStack {
                    Button { openDetail(for: person) } label: {
                        HStack {
                            Image(systemName: "person.crop.circle").font(.title2).foregroundStyle(.secondary)
                            VStack(alignment: .leading) {
                                Text(person.name)
                                Text(person.emails.first ?? PublicUICopy.text("No email", "Sin correo"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .help(PublicUICopy.text("Open this person", "Abrir esta persona"))
                        .accessibilityHint(PublicUICopy.text("Shows their projects and contact details",
                                                             "Muestra sus proyectos y datos de contacto"))
                    Button(PublicUICopy.text("Edit…", "Editar…")) { editingPerson = person }
                        .buttonStyle(.link)
                        .accessibilityLabel(PublicUICopy.text("Edit \(person.name)", "Editar a \(person.name)"))
                }.contextMenu {
                    Button(PublicUICopy.text("Edit person…", "Editar persona…")) { editingPerson = person }
                }
            }
        }
        .frame(minWidth: 460, minHeight: 420)
        .sheet(isPresented: $creatingPerson) { PersonEditorView(person: nil, projects: model.projects) { model.refreshDirectory(); creatingPerson = false } }
        .sheet(item: $editingPerson) { person in PersonEditorView(person: person, projects: model.projects) { model.refreshDirectory(); editingPerson = nil } }
    }

    private var filteredPeople: [Person] {
        model.people.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
                || $0.emails.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    /// The read-only card lives in the window's detail column, so the sheet
    /// steps out of the way rather than covering what it just opened.
    private func openDetail(for person: Person) {
        model.selection = .person(person.id)
        onClose()
    }
}

/// Toolbar search results: transcripts and calendar meetings first, then
/// projects, people and notes. The note index is reachable from the footer
/// whatever the results are, because an empty index is exactly when the
/// results are empty and the rebuild is needed.
struct WorkspaceSearchResultsView: View {
    let model: WorkspaceViewModel
    @State private var rebuilding = false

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
                    section(PublicUICopy.text("Meetings", "Reuniones"), results.meetings)
                    section(PublicUICopy.text("Projects", "Proyectos"), results.projects)
                    section(PublicUICopy.text("People", "Personas"), results.people)
                    section(PublicUICopy.text("Notes", "Notas"), results.notes)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { indexFooter }
    }

    /// Always on screen while a search is open: the way to read every note
    /// again when the answer looks out of date.
    private var indexFooter: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if model.isSearching || rebuilding { ProgressView().controlSize(.small) }
                Spacer()
                Button(PublicUICopy.text("Search all notes again", "Volver a buscar en todas las notas")) { rebuildIndex() }
                    .buttonStyle(.link).disabled(rebuilding)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func rebuildIndex() {
        rebuilding = true
        Task { @MainActor in
            await VaultIndex.shared.reindex()
            rebuilding = false
            // The index changed under the query, so ask it again rather than
            // leaving yesterday's answer on screen.
            model.refreshSearch()
        }
    }

    @ViewBuilder private func section(_ title: String, _ results: [WorkspaceSearchResult]) -> some View {
        if !results.isEmpty {
            Section(title) { ForEach(results) { row($0) } }
        }
    }

    private func row(_ result: WorkspaceSearchResult) -> some View {
        Button { openResult(result) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title)
                HStack(spacing: 6) {
                    if let date = result.date {
                        Text(date.formatted(.dateTime.day().month(.abbreviated).year().hour().minute()
                            .locale(AppLanguageStore.shared.locale)))
                    }
                    if let detail = result.detail { Text(detail).lineLimit(1) }
                }.font(.caption).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    /// A meeting opens where its day lives, which is more than a selection:
    /// `openMeeting` puts Today on that day and finds an event the agenda has
    /// since dropped. Everything else is a plain selection.
    private func openResult(_ result: WorkspaceSearchResult) {
        if case .meeting(let key) = result.selection { model.openMeeting(dedupKey: key) }
        else { model.selection = result.selection }
    }
}

extension TimeInterval {
    var formattedDuration: String {
        let total = max(0, Int(self)); return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
