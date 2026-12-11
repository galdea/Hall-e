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

    var body: some View {
        if let project = library.project(id: projectID) {
            VStack(alignment: .leading, spacing: 0) {
                header(project)
                Divider()
                content(project)
            }
            .task(id: projectID) { await library.open(projectID) }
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
                Button { Task { await library.open(projectID) } } label: {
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
            documents(bundle, notice: nil)
        case .savedCopy(let bundle, let problem):
            documents(bundle, notice: SharedWithMeCopy.savedCopyNotice(problem, savedAt: bundle.fetchedAt))
        }
    }

    @ViewBuilder
    private func documents(_ bundle: SharedWithMeBundle, notice: String?) -> some View {
        let available = bundle.documents
        VStack(alignment: .leading, spacing: 0) {
            if let notice {
                HStack(alignment: .firstTextBaseline) {
                    Label {
                        Text(verbatim: notice).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "wifi.slash")
                    }
                    Spacer()
                    Button(PublicUICopy.text("Try again", "Reintentar")) { Task { await library.open(projectID) } }
                }
                .font(.callout)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial)
            }
            if available.isEmpty {
                HalleEmptyState(symbol: "doc.text",
                                title: PublicUICopy.text("Nothing to read yet", "Aún no hay nada que leer"),
                                detail: SharedWithMeCopy.guestNoDocuments)
            } else {
                let shown = available.contains(document) ? document : available[0]
                Picker("", selection: Binding(get: { shown }, set: { document = $0 })) {
                    ForEach(available) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .padding(.horizontal, 20).padding(.vertical, 12)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(SharedMarkdownLines.parse(bundle.text(shown) ?? "")) { line in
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
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 20)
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
