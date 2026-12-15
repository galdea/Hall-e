import SwiftUI

// How "shared with me" projects appear: a section in the existing project list and a read-only
// pane in the existing detail column. Every string that came from the service is shown verbatim.

/// The rows under "Compartidos conmigo" in the project list.
struct SharedWithMeListSection: View {
    let library: SharedWithMeLibrary

    var body: some View {
        Section {
            switch library.listState {
            case .savedCopy(let problem):
                notice(SharedWithMeCopy.savedCopyNotice(problem, savedAt: library.listedAt), retry: true)
            case .failed(let problem):
                notice(problem.message, retry: problem != .featureOff)
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(SharedWithMeCopy.loading).font(.caption).foregroundStyle(.secondary)
                }
            case .idle, .current:
                EmptyView()
            }
            ForEach(library.projects) { project in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(verbatim: project.displayName).fontWeight(.semibold)
                        if project.isWaitingForApproval {
                            HalleStatusBadge(text: SharedWithMeCopy.waitingBadge, tone: .warning)
                        }
                    }
                    Label {
                        Text(verbatim: project.sharedByLine)
                    } icon: {
                        Image(systemName: "person.2")
                    }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .padding(.vertical, 4)
                .tag(WorkspaceSelection.sharedProject(project.id))
            }
        } header: {
            Text(SharedWithMeCopy.sectionTitle)
        }
    }

    private func notice(_ text: String, retry: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .font(.caption).foregroundStyle(.secondary)
            if retry {
                Button(PublicUICopy.text("Try again", "Reintentar")) { Task { await library.refresh(force: true) } }
                    .buttonStyle(.link).font(.caption)
            }
        }
        .selectionDisabled()
    }
}

/// One shared project, read-only: who shares it, the person's role, and the documents the service
/// hands a member. There is nothing to edit, delete, sync or export here.
struct SharedWithMeDetailView: View {
    let projectID: String
    @State private var library = SharedWithMeLibrary.shared
    @State private var document: SharedWithMeBundle.Document = .context
    @State private var showsTeam = false
    @State private var showsMeetings = false
    @State private var meetingID: String?

    var body: some View {
        if let project = library.project(id: projectID) {
            VStack(alignment: .leading, spacing: 0) {
                header(project)
                Divider()
                content(project)
            }
            .sheet(isPresented: $showsTeam, onDismiss: { Task { await library.refresh(force: true) } }) {
                let remote = Project(id: project.projectId, name: project.displayName, aliases: [])
                VStack(alignment: .trailing) {
                    Button(PublicUICopy.text("Done", "Listo")) { showsTeam = false }
                    TabView {
                        ScrollView { SharedProjectTeamPanel(project: remote, remoteProjectID: project.projectId).padding() }
                            .tabItem { Text(PublicUICopy.text("Team", "Equipo")) }
                        ScrollView { SharedProjectEpistemicContextSection(project: remote, remoteProjectID: project.projectId).padding() }
                            .tabItem { Text(PublicUICopy.text("Context", "Contexto")) }
                    }
                }.padding().frame(minWidth: 560, minHeight: 480)
            }
            .task(id: projectID) {
                showsTeam = false; showsMeetings = false; meetingID = nil
                await library.open(projectID)
                await library.openMeetings(projectID)
            }
        } else {
            HalleEmptyState(symbol: "person.2.slash",
                            title: PublicUICopy.text("Project unavailable", "Proyecto no disponible"),
                            detail: SharedWithMeCopy.noLongerHere)
        }
    }

    private func header(_ project: SharedWithMeProject) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: project.displayName).font(.title2.weight(.semibold))
                Spacer()
                if !project.isWaitingForApproval {
                    Button(PublicUICopy.text("Team", "Equipo")) { showsTeam = true }
                }
                Button {
                    Task {
                        await library.open(projectID)
                        await library.openMeetings(projectID)
                        if let meetingID { await library.readMeeting(projectID, meetingId: meetingID) }
                    }
                } label: {
                    Label(PublicUICopy.text("Refresh", "Actualizar"), systemImage: "arrow.clockwise")
                }
            }
            HStack(spacing: 6) {
                HalleStatusBadge(text: project.sharedByLine, tone: .info)
                HalleStatusBadge(text: project.roleLabel, tone: .neutral)
                HalleStatusBadge(text: SharedWithMeCopy.readOnly, tone: .neutral)
            }
            Text(SharedWithMeCopy.neverAudio).font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
    }

    @ViewBuilder
    private func content(_ project: SharedWithMeProject) -> some View {
        switch library.content[projectID] {
        case nil, .loading:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(SharedWithMeCopy.loading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .waitingForApproval:
            HalleEmptyState(symbol: "clock.badge.checkmark", title: SharedWithMeCopy.waitingBadge,
                            detail: SharedWithMeCopy.waitingDetail)
        case .failed(let problem):
            VStack(spacing: 12) {
                HalleEmptyState(symbol: "exclamationmark.triangle",
                                title: PublicUICopy.text("Could not open the project", "No se pudo abrir el proyecto"),
                                detail: problem.message)
                Button(PublicUICopy.text("Try again", "Reintentar")) { Task { await library.open(projectID) } }
                    .padding(.bottom, 24)
            }
        case .loaded(let bundle):
            documents(bundle, notice: nil, project: project)
        case .savedCopy(let bundle, let problem):
            documents(bundle, notice: SharedWithMeCopy.savedCopyNotice(problem, savedAt: bundle.fetchedAt), project: project)
        }
    }

    private func lines(_ lines: [SharedMarkdownLines.Line]) -> some View {
        ForEach(lines) { line in
            switch line.kind {
            case .blank:
                Spacer().frame(height: 6)
            case .heading(let level):
                Text(verbatim: line.text)
                    .font(level <= 1 ? .title3.weight(.semibold) : .headline)
                    .padding(.top, 6)
            case .text:
                Text(verbatim: line.text)
            }
        }
    }

    private func banner(_ text: String, symbol: String = "wifi.slash", retry: @escaping () async -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Label {
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: symbol)
            }
            Spacer()
            Button(PublicUICopy.text("Try again", "Reintentar")) { Task { await retry() } }
        }
        .font(.callout)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    /// The meetings the owner shared: a list of titles and dates, or one of them being read.
    @ViewBuilder
    private var meetingsPane: some View {
        if let meetingID {
            meetingReader(meetingID)
        } else {
            switch library.meetings[projectID] {
            case nil, .loading:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(SharedWithMeCopy.loading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let problem):
                VStack(spacing: 12) {
                    HalleEmptyState(symbol: "exclamationmark.triangle",
                                    title: PublicUICopy.text("Could not load the meetings", "No se pudieron cargar las reuniones"),
                                    detail: problem.message)
                    Button(PublicUICopy.text("Try again", "Reintentar")) { Task { await library.openMeetings(projectID) } }
                        .padding(.bottom, 24)
                }
            case .loaded(let list):
                meetingList(list, notice: nil)
            case .savedCopy(let list, let problem):
                meetingList(list, notice: SharedWithMeCopy.savedCopyNotice(problem, savedAt: nil))
            }
        }
    }

    @ViewBuilder
    private func meetingList(_ list: [SharedWithMeMeeting], notice: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let notice { banner(notice) { await library.openMeetings(projectID) } }
            if list.isEmpty {
                HalleEmptyState(symbol: "text.bubble",
                                title: PublicUICopy.text("No shared meetings", "No hay reuniones compartidas"),
                                detail: SharedWithMeCopy.noMeetings)
            } else {
                List(list) { meeting in
                    Button {
                        meetingID = meeting.meetingId
                        Task { await library.readMeeting(projectID, meetingId: meeting.meetingId) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: meeting.displayTitle).fontWeight(.medium)
                                if let date = meeting.date {
                                    Text(date.formatted(.dateTime.weekday(.abbreviated).day().month().year().hour().minute()
                                        .locale(AppLanguageStore.shared.locale)))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if meeting.hasSummary {
                                HalleStatusBadge(text: SharedWithMeCopy.summaryHeading, tone: .neutral)
                            }
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.inset)
            }
        }
    }

    @ViewBuilder
    private func meetingReader(_ meetingID: String) -> some View {
        let listed = library.meetings[projectID]?.list.first { $0.meetingId == meetingID }
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Button { self.meetingID = nil } label: {
                    Label(SharedWithMeCopy.backToMeetings, systemImage: "chevron.left")
                }
                if let listed { Text(verbatim: listed.displayTitle).font(.headline).lineLimit(1) }
                Spacer()
            }
            .padding(.horizontal, 20).padding(.bottom, 10)
            switch library.meetingTexts[SharedWithMeLibrary.textKey(projectID, meetingID)] {
            case nil, .loading:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(SharedWithMeCopy.loading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .gone:
                HalleEmptyState(symbol: "eye.slash",
                                title: PublicUICopy.text("No longer shared", "Ya no está compartida"),
                                detail: SharedWithMeCopy.meetingGone)
            case .failed(let problem):
                VStack(spacing: 12) {
                    HalleEmptyState(symbol: "exclamationmark.triangle",
                                    title: PublicUICopy.text("Could not open the meeting", "No se pudo abrir la reunión"),
                                    detail: problem.message)
                    Button(PublicUICopy.text("Try again", "Reintentar")) {
                        Task { await library.readMeeting(projectID, meetingId: meetingID) }
                    }
                    .padding(.bottom, 24)
                }
            case .loaded(let text):
                meetingText(text, notice: nil, meetingID: meetingID)
            case .savedCopy(let text, let problem):
                meetingText(text, notice: SharedWithMeCopy.savedCopyNotice(problem, savedAt: nil), meetingID: meetingID)
            }
        }
    }

    @ViewBuilder
    private func meetingText(_ text: SharedWithMeMeetingText, notice: String?, meetingID: String) -> some View {
        if let notice { banner(notice) { await library.readMeeting(projectID, meetingId: meetingID) } }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                Text(SharedWithMeCopy.meetingsReadOnly).font(.caption).foregroundStyle(.secondary)
                if let summary = text.summary {
                    Text(SharedWithMeCopy.summaryHeading).font(.title3.weight(.semibold)).padding(.top, 8)
                    lines(SharedMarkdownLines.parse(summary))
                }
                Text(SharedWithMeCopy.transcriptHeading).font(.title3.weight(.semibold)).padding(.top, 12)
                lines(SharedMarkdownLines.plain(text.transcriptText))
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.bottom, 20)
        }
    }

    /// The documents the service hands a member and, for anyone but a guest, the shared meetings.
    @ViewBuilder
    private func documents(_ bundle: SharedWithMeBundle, notice: String?, project: SharedWithMeProject) -> some View {
        let available = bundle.documents
        let offersMeetings = project.role != "guest"
        let onMeetings = offersMeetings && (showsMeetings || available.isEmpty)
        let shown = available.contains(document) ? document : available.first
        VStack(alignment: .leading, spacing: 0) {
            if let notice { banner(notice) { await library.open(projectID) } }
            if available.isEmpty && !offersMeetings {
                HalleEmptyState(symbol: "doc.text",
                                title: PublicUICopy.text("Nothing to read yet", "Aún no hay nada que leer"),
                                detail: SharedWithMeCopy.guestNoDocuments)
            } else {
                Picker("", selection: Binding<String>(
                    get: { onMeetings ? "meetings" : (shown?.rawValue ?? "meetings") },
                    set: { value in
                        if let picked = SharedWithMeBundle.Document(rawValue: value) { document = picked; showsMeetings = false }
                        else { showsMeetings = true }
                    }
                )) {
                    ForEach(available) { Text($0.title).tag($0.rawValue) }
                    if offersMeetings { Text(SharedWithMeCopy.meetingsTab).tag("meetings") }
                }
                .pickerStyle(.segmented).labelsHidden()
                .padding(.horizontal, 20).padding(.vertical, 12)
                if onMeetings {
                    meetingsPane
                } else if let shown {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            lines(SharedMarkdownLines.parse(bundle.text(shown) ?? ""))
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.bottom, 20)
                    }
                }
            }
        }
    }
}

/// Notices for shared projects the person lost access to, shown above the workspace.
struct SharedWithMeRemovedNotices: View {
    @State private var library = SharedWithMeLibrary.shared

    var body: some View {
        ForEach(library.removed) { project in
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "person.2.slash").foregroundStyle(.orange)
                Text(verbatim: SharedWithMeCopy.accessRemoved(project))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(PublicUICopy.text("Close", "Cerrar")) { library.dismissRemoved(project) }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial)
        }
    }
}

extension SharedWithMeLibrary {
    /// After "Unirme": read the list again and put the project in front of the person.
    func showAfterJoining(ownerUserId: String, projectId: String) async {
        await refresh(force: true)
        let id = SharedWithMeProject.id(ownerUserId: ownerUserId, projectId: projectId)
        // When the list could not confirm it yet, the project list itself is shown, with its state.
        WorkspaceWindowController.shared.showSharedProject(id: project(id: id) != nil ? id : nil)
    }
}
