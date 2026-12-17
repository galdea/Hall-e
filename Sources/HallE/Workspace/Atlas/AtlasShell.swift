import SwiftUI
import AppKit

extension Notification.Name {
    /// Posted each time the Workspace window comes on screen, so the wordmark draws itself again.
    static let atlasWorkspaceDidOpen = Notification.Name("cl.gabriel.hall-e.atlasWorkspaceDidOpen")
}

/// The Workspace window: the map first, the catalogue second, and one project
/// sheet beside either. Meetings, recordings, notes and people open as a page
/// over it and go back to where the person was.
struct AtlasShell<Detail: View, Attention: View, Banners: View>: View {
    let model: WorkspaceViewModel
    @ViewBuilder let detail: () -> Detail
    @ViewBuilder let attention: () -> Attention
    /// Notices that have to stay in view (a meeting starting, invitations): under the bar, above everything else.
    @ViewBuilder let banners: () -> Banners
    @State private var board = AtlasBoard()
    @State private var creating = false
    @State private var showInbox = false
    @State private var showShared = false
    @State private var reviewingAdoptions = false
    @State private var editingPeople = false
    @State private var wordmark = 0
    @State private var returnTo: String?
    @State private var recorder = RecordingService.shared
    @State private var account = AccountAgendaModel.shared
    @State private var sharedLibrary = SharedWithMeLibrary.shared
    @State private var searchFocus = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    private var selectedProjectID: String? {
        if case .project(let id) = model.selection, model.projects.contains(where: { $0.id == id }) { return id }
        return nil
    }
    private var showsDetailPage: Bool { model.selection != nil && selectedProjectID == nil }
    private var hasQuery: Bool { !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private struct RefreshKey: Hashable { var directory, agenda, documents, recordings, actions, accounts: Int }
    private var refreshKey: RefreshKey {
        RefreshKey(directory: model.directoryRevision, agenda: model.appState.agenda.count,
                   documents: model.appState.vaultDocuments.count, recordings: model.recordings.count,
                   actions: model.actionItems.filter { !$0.isCompleted }.count,
                   // Whose addresses are the person's own decides who counts as someone else.
                   accounts: model.appState.accounts.count)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            AtlasHairline()
            banners()
            content
        }
        .background(Atlas.background)
        .font(Atlas.font(13)).foregroundStyle(Atlas.text).tint(Atlas.accent)
        .ignoresSafeArea(.container, edges: .top)
        .task(id: refreshKey) { board.refresh(from: model) }
        .onChange(of: account.directoryRevision) { model.refreshDirectory() }
        .onChange(of: model.selection) { old, new in
            // Remember the project a meeting or note was opened from, to come back to it.
            if case .project(let id) = old, new != nil, selectedProjectID == nil { returnTo = id }
            if case .project = new {
                returnTo = nil
                if hasQuery { model.searchQuery = "" }
            }
            // A meeting picked from a project, the tray or a search may be on another day, or no
            // longer on the agenda: `openMeeting` is what finds it and puts the pane on its day.
            if case .meeting(let key) = new, model.requestedMeeting?.dedupKey != key { model.openMeeting(dedupKey: key) }
        }
        .onChange(of: model.pendingSearchFocus) { _, pending in
            if pending { model.pendingSearchFocus = false; searchFocus += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .atlasWorkspaceDidOpen)) { _ in
            wordmark += 1
            // The window can stay hidden for days: what it shows is worked out again each time it opens.
            board.refresh(from: model)
        }
        .onAppear {
            // Screenshot seam, like HALLE_DEBUG_POPOVER_MODE: opens a given state with fixtures only.
            guard DebugFixtures.isActive else { return }
            let environment = ProcessInfo.processInfo.environment
            if let mode = environment["HALLE_DEBUG_ATLAS_MODE"].flatMap(AtlasBoard.Mode.init(rawValue:)) { board.mode = mode }
            if let map = environment["HALLE_DEBUG_ATLAS_MAP"].flatMap(AtlasBoard.MapKind.init(rawValue:)) { board.mapKind = map }
            if let id = environment["HALLE_DEBUG_ATLAS_SELECT"] { model.selection = .project(id) }
            if environment["HALLE_DEBUG_ATLAS_NEW"] == "1" { creating = true }
        }
        .onChange(of: reviewCount) { _, count in
            if count == 0 { showInbox = false }
        }
        .sheet(isPresented: $reviewingAdoptions) {
            ProjectSyncDetailView(model: account, onRefresh: { model.refreshDirectory() }) {
                reviewingAdoptions = false
            }
            .onChange(of: account.undoableAdoptions.isEmpty) { _, empty in
                if empty { reviewingAdoptions = false }
            }
            .onChange(of: account.partition) { _, _ in reviewingAdoptions = false }
        }
        .sheet(isPresented: $editingPeople) {
            PeopleDirectorySheet(model: model) { editingPeople = false }
        }
        .sheet(isPresented: $creating) {
            ProjectEditorView(project: nil) { model.refreshDirectory(); creating = false }
                .environment(\.locale, AppLanguageStore.shared.locale)
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 12) {
            ImbaWordmarkView(width: 62, trigger: wordmark)
                .frame(height: ImbaWordmarkView.letterHeight(width: 62), alignment: .top)
                .padding(.leading, 78).padding(.trailing, 6)
            AtlasSegmented(options: AtlasBoard.Mode.allCases, selection: Binding(get: { board.mode }, set: { mode in
                withAnimation(reduceMotion ? nil : Atlas.ease(0.4)) { board.mode = mode }
                model.searchQuery = ""
                if showsDetailPage { model.selection = nil }
            })) { $0.title }
            Spacer(minLength: 8)
            AtlasField(prompt: t("Search everything", "Buscar en todo"),
                       text: Binding(get: { model.searchQuery }, set: { model.searchQuery = $0 }), symbol: "magnifyingglass",
                       focusTrigger: searchFocus)
                .frame(width: 190)
            if reviewCount > 0 { inboxButton }
            if showsShared { sharedButton }
            if model.visibility.showsProjectSyncStatus {
                ProjectSyncStatusView(model: AccountAgendaModel.shared) { model.refreshDirectory() }
            }
            recordingControl
            Menu {
                Button(t("Import audio files…", "Importar archivos de audio…")) { AudioImportCenter.shared.chooseFiles() }
                    .disabled(AudioImportCenter.shared.isImporting)
                Button(t("People…", "Personas…")) { editingPeople = true }
                if account.projectSyncActive && !account.projectSyncStatus.needsDecision && !account.undoableAdoptions.isEmpty {
                    Button(t("Undo project adoption…", "Deshacer adopción de proyectos…")) { reviewingAdoptions = true }
                }
                Button(L10n.text("common.settings")) { SettingsWindowController.shared.show() }
            } label: { Image(systemName: "ellipsis.circle").font(.system(size: 14)).foregroundStyle(Atlas.dim).frame(width: 24, height: 24).contentShape(Rectangle()) }
                .atlasMenu()
                .help(t("More", "Más")).accessibilityLabel(t("More", "Más"))
            if model.visibility.showsCalendarSyncHealth(syncing: model.appState.isSyncing,
                                                        failed: model.appState.lastSyncError != nil) {
                SyncHealthButton()
            }
            Button { creating = true } label: { Label(t("New project", "Nuevo proyecto"), systemImage: "plus") }
                .buttonStyle(AtlasButtonStyle(kind: .primary))
        }
        .padding(.trailing, 14)
        .frame(height: 52)
        .background(Atlas.top)
    }

    @ViewBuilder private var recordingControl: some View {
        if recorder.isRecording {
            Button { ScreenRecordingCenter.stopMeetingRecording() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "stop.fill").foregroundStyle(.red)
                    Text(recorder.elapsed.formattedDuration).monospacedDigit()
                }
            }
            .buttonStyle(AtlasButtonStyle())
            .help(t("Stop recording", "Detener grabación"))
            .accessibilityLabel(t("Stop recording", "Detener grabación") + " " + recorder.elapsed.formattedDuration)
        } else {
            Button { WorkspaceNavigation.startRecording() } label: {
                Label(t("Record", "Grabar"), systemImage: "record.circle")
            }
            .buttonStyle(AtlasButtonStyle())
            .help(t("Start recording", "Iniciar grabación"))
        }
    }

    // MARK: What has no project yet

    private var unfiled: [RecordingRow] { model.recordingRows.filter { $0.projectID == nil }.sorted { $0.date > $1.date } }

    private var reviewCount: Int { model.attentionItems.count + unfiled.count }

    private var inboxButton: some View {
        let count = reviewCount
        return Button { showInbox.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "tray")
                if count > 0 { Text("\(count)").monospacedDigit() }
            }
        }
        .buttonStyle(AtlasButtonStyle(kind: .ghost))
        .help(t("To review and recordings without a project", "Por revisar y grabaciones sin proyecto"))
        .accessibilityLabel(t("To review", "Por revisar") + (count > 0 ? ", \(count)" : ""))
        .popover(isPresented: $showInbox, arrowEdge: .bottom) { inbox }
    }

    private var inbox: some View {
        let rows = unfiled
        let locale = AppLanguageStore.shared.locale
        return VStack(alignment: .leading, spacing: 0) {
            attention()
            if !rows.isEmpty {
                Text(t("Recordings without a project", "Grabaciones sin proyecto"))
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            Button { showInbox = false; model.selection = .recording(row.id) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "waveform").foregroundStyle(.secondary).frame(width: 18)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(row.title).fontWeight(.medium).lineLimit(1)
                                        Text(row.date.formatted(.dateTime.day().month(.abbreviated).year().hour().minute().locale(locale)))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 6).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
        .frame(width: 380)
        .onChange(of: model.selection) { _, selection in if selection != nil { showInbox = false } }
    }

    // MARK: Shared with me

    private var showsShared: Bool {
        guard account.sharedProjectsUIEnabled, account.account != nil else { return false }
        if !sharedLibrary.projects.isEmpty { return true }
        switch sharedLibrary.listState {
        case .savedCopy, .failed: return true
        case .idle, .loading, .current: return false
        }
    }

    private var sharedButton: some View {
        Button { showShared.toggle() } label: { Image(systemName: "person.2") }
            .buttonStyle(AtlasButtonStyle(kind: .ghost))
            .help(SharedWithMeCopy.sectionTitle).accessibilityLabel(SharedWithMeCopy.sectionTitle)
            .popover(isPresented: $showShared, arrowEdge: .bottom) {
                List(selection: Binding<WorkspaceSelection?>(get: {
                    if case .sharedProject = model.selection { return model.selection }
                    return nil
                }, set: { selection in
                    if let selection { showShared = false; model.selection = selection }
                })) { SharedWithMeListSection(library: sharedLibrary) }
                    .frame(width: 340, height: 320)
            }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if showsDetailPage {
            detailPage
        } else if hasQuery {
            WorkspaceSearchResultsView(model: model).scrollContentBackground(.hidden)
                .frame(maxWidth: 760).frame(maxWidth: .infinity)
        } else {
            ZStack(alignment: .trailing) {
                switch board.mode {
                case .map: AtlasMapView(board: board, selectedID: selectedProjectID, onSelect: select)
                case .catalog: AtlasCatalogView(board: board, selectedID: selectedProjectID, onSelect: select)
                }
                if let id = selectedProjectID, let project = model.projects.first(where: { $0.id == id }),
                   let stats = board.project(id) {
                    AtlasProjectSheet(project: project, stats: stats, board: board, model: model,
                                      onClose: { select(nil) }, onSelectProject: { select($0) })
                        .transition(.move(edge: .trailing))
                        .zIndex(3)
                }
            }
            .clipped()
        }
    }

    private func select(_ id: String?) {
        withAnimation(reduceMotion ? nil : Atlas.ease(0.6)) { model.selection = id.map(WorkspaceSelection.project) }
    }

    private var detailPage: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    let back = returnTo
                    returnTo = nil
                    model.selection = back.map(WorkspaceSelection.project)
                } label: {
                    Label(returnTo.flatMap { id in model.projects.first { $0.id == id }?.name } ?? board.mode.title,
                          systemImage: "chevron.left")
                }
                .buttonStyle(AtlasButtonStyle(kind: .ghost))
                .keyboardShortcut(.cancelAction)
                Spacer()
            }
            .padding(.horizontal, 10).frame(height: 40)
            AtlasHairline()
            detail().frame(maxWidth: 860).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
