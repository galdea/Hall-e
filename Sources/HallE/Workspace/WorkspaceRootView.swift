import SwiftUI
import AppKit
import GRDB

private struct WorkspaceMeetingInspector: View {
    let event: UnifiedEvent
    let model: WorkspaceViewModel
    @State private var account = AccountAgendaModel.shared

    var body: some View {
        VStack(spacing: 0) {
            if let mirror = account.cache.visible.first(where: { $0.matchesGoogleSources(event.sources) }) {
                Button(PublicUICopy.text("Open account meeting and recordings", "Abrir reunión y grabaciones de la cuenta")) {
                    model.accountTask = .meeting(mirror.id)
                }.padding(.vertical, 6)
            }
            MeetingInspectorView(event: event, model: model)
        }
    }
}

struct WorkspaceRootView: View {
    @State var model = WorkspaceViewModel()
    @State private var language = AppLanguageStore.shared

    @ViewBuilder var body: some View {
        AccountEntryView { signedInWorkspace }
    }

    /// The window is the map and the catalogue (`AtlasShell`). Meetings,
    /// recordings, notes and people still open in the panes below, as a page
    /// over it; the old Today and Recordings places are no longer shown.
    private var signedInWorkspace: some View {
        AtlasShell(model: model) { detailContent } attention: { AttentionSection(model: model) } banners: {
            VStack(spacing: 0) {
                FinishSetupRow()
                RecordingPromptBanner()
                AccountTranscriptRemovalNotice(model: .shared)
                PendingInvitationsBanner()
                SharedWithMeRemovedNotices()
            }
        }
        .frame(minWidth: 1000, minHeight: 600)
        .modifier(AudioImportSupport())
        .environment(\.locale, language.locale)
        .id(language.language)
        // A sheet is its own presentation: it does not inherit the locale set
        // on the view that presents it, so each one is given it again.
        .sheet(item: $model.newGoogleEvent) { selected in
            GoogleEventEditor(day: selected.day).environment(\.locale, language.locale)
        }
        .sheet(item: $model.accountTask) { task in
            AccountAgendaView(localEvents: model.appState.agenda, localDecisions: model.appState.projectDecisions,
                              localProjects: AliasStore.shared.projects, localRecordings: model.appState.recordingIndex.finishedWithSnapshot,
                              task: task)
                .environment(\.locale, language.locale)
        }
        .onReceive(NotificationCenter.default.publisher(for: .halleOpenToday)) { notification in
            let epoch = notification.userInfo?["agendaDate"] as? Double
            model.openToday(date: epoch.map(Date.init(timeIntervalSince1970:)))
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
            // The shell only asks for this pane when something is selected.
            EmptyView()
        }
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

/// The people the app recognises in meetings: opened from the "more" menu.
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
            query.isEmpty || $0.name.localizedStandardContains(query)
                || $0.emails.contains { $0.localizedStandardContains(query) }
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
