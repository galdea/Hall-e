import Foundation
import Observation

/// View state for the Workspace: which view is up, and the per-project numbers
/// and connections derived from what the app already knows. Reads only.
@MainActor @Observable
final class AtlasBoard {
    enum Mode: String, CaseIterable, Identifiable {
        case map, catalog
        var id: String { rawValue }
        var title: String {
            switch self {
            case .map: PublicUICopy.text("Map", "Mapa")
            case .catalog: PublicUICopy.text("Catalogue", "Catálogo")
            }
        }
    }
    enum MapKind: String, CaseIterable, Identifiable {
        case orbit, areas
        var id: String { rawValue }
        var title: String {
            switch self {
            case .orbit: PublicUICopy.text("You at the centre", "Tú al centro")
            case .areas: PublicUICopy.text("By area", "Por áreas")
            }
        }
    }

    private static let modeKey = "workspace.atlas.mode", mapKey = "workspace.atlas.map"
    var mode: Mode { didSet { UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey) } }
    var mapKind: MapKind { didSet { UserDefaults.standard.set(mapKind.rawValue, forKey: Self.mapKey) } }

    private var stats: [AtlasProject] = []
    private var mentions: [String: Int] = [:]
    private var sharedPeople: [String: Int] = [:]
    private var sharedRepositories: [String: Int] = [:]
    private(set) var repositories: [String: [SetupRepositoryLink]] = [:]
    private(set) var repositoryError: String?
    @ObservationIgnored private var signalTask: Task<Void, Never>?
    @ObservationIgnored let store: AtlasStore

    init(store: AtlasStore? = nil) {
        self.store = store ?? .shared
        // The map is the first thing the Workspace shows; the catalogue is one click away.
        mode = .map
        mapKind = UserDefaults.standard.string(forKey: Self.mapKey).flatMap(MapKind.init(rawValue:)) ?? .orbit
    }

    /// Projects with the area the person gave each one.
    var projects: [AtlasProject] {
        let data = store.data
        return stats.map { var project = $0; project.area = data.projects[$0.id]?.area; return project }
    }

    func project(_ id: String?) -> AtlasProject? { id.flatMap { id in projects.first { $0.id == id } } }

    var edges: [AtlasEdge] {
        AtlasLogic.edges(projectIDs: Set(stats.map(\.id)), mentions: mentions, people: sharedPeople,
                         repositories: sharedRepositories, confirmed: store.data.confirmed, dismissed: store.data.dismissed)
    }

    var scope: String { AccountAgendaModel.shared.partition ?? "local" }

    func refresh(from model: WorkspaceViewModel, now: Date = Date()) {
        let projects = model.projects
        let index = model.projectMeetings
        let ownEmails = Set(model.appState.accounts.map { $0.email.lowercased() })
        var documents: [String: [VaultDocument]] = [:]
        for document in model.appState.vaultDocuments {
            if let project = AliasStore.project(resolving: document.project, in: projects) { documents[project.id, default: []].append(document) }
        }
        var openActions: [String: Int] = [:]
        for action in model.actionItems where !action.isCompleted {
            if let project = AliasStore.project(resolving: action.project, in: projects) { openActions[project.id, default: 0] += 1 }
        }
        var completedRecordings: [String: Int] = [:]
        for recording in model.recordings where recording.transcriptStatus == .completed {
            if let id = index.recordingProjectIDs[recording.id] { completedRecordings[id, default: 0] += 1 }
        }
        var attendees: [String: Set<String>] = [:]
        var next: [AtlasProject] = []
        for project in projects {
            let events = index.events[project.id] ?? []
            let archived = index.archived[project.id] ?? []
            let notes = documents[project.id] ?? []
            var emails = Set<String>()
            for event in events {
                for attendee in event.attendees where !attendee.isSelf {
                    if let email = attendee.email?.lowercased(), !email.isEmpty, !ownEmails.contains(email) { emails.insert(email) }
                }
            }
            attendees[project.id] = emails
            let linked = model.people.filter { $0.projectIds.contains(project.id) }
            let linkedEmails = Set(linked.flatMap { $0.emails.map { $0.lowercased() } })
            let peopleCount = emails.subtracting(linkedEmails).count + linked.count
            let upcoming = events.filter { $0.startTs > now && $0.status != "cancelled" }.map(\.startTs).min()
            let past = events.filter { $0.startTs <= now }.map(\.startTs)
                + archived.map { $0.eventStartAt ?? $0.startedAt } + notes.map(\.modifiedAt)
            let last = past.max()
            let noteTranscripts = notes.filter { ($0.type ?? "").lowercased().contains("transcript") }.count
            next.append(AtlasProject(id: project.id, name: project.name,
                                     meetings: events.count + archived.count,
                                     transcripts: max(noteTranscripts, completedRecordings[project.id] ?? 0),
                                     openActions: openActions[project.id] ?? 0, people: peopleCount,
                                     documents: notes.count, next: upcoming, last: last,
                                     ring: AtlasLogic.ring(next: upcoming, last: last, now: now)))
        }
        stats = next
        reloadRepositories()

        // Suggested connections read every note, so they are worked out off the main thread.
        let references = projects.map { AtlasLogic.Reference(id: $0.id, names: [$0.name]) }
        let notes = documents.flatMap { id, list in list.map { AtlasLogic.Note(projectID: id, text: $0.title + "\n" + $0.body) } }
        let reserved = [L10n.text("app.name"), "Imba Context", "Imba-Context"]
        let people = attendees
        signalTask?.cancel()
        signalTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                (AtlasLogic.mentionCounts(projects: references, notes: notes, reserved: reserved),
                 AtlasLogic.sharedCounts(people))
            }.value
            guard !Task.isCancelled, let self else { return }
            self.mentions = result.0
            self.sharedPeople = result.1
        }
    }

    func reloadRepositories() {
        let scope = scope
        var byProject: [String: [SetupRepositoryLink]] = [:]
        var owners: [String: Set<String>] = [:]
        let store = SetupRepositoryStore()
        for project in stats {
            guard let links = try? store.links(scope: scope, projectID: project.id), !links.isEmpty else { continue }
            byProject[project.id] = links
            owners[project.id] = Set(links.map(\.repository.id))
        }
        repositories = byProject
        sharedRepositories = AtlasLogic.sharedCounts(owners)
    }

    /// Links a repository the person pasted. Nothing is fetched from GitHub.
    func addRepository(_ input: String, to projectID: String) -> Bool {
        guard let parsed = AtlasLogic.parseGitHub(input) else {
            repositoryError = PublicUICopy.text("Paste a link like github.com/user/repository.",
                                                "Pega un enlace como github.com/usuario/repositorio.")
            return false
        }
        do {
            try SetupRepositoryStore().add([SetupRepository(nameWithOwner: parsed.nameWithOwner, url: parsed.url, isPrivate: false)],
                                           scope: scope, projectID: projectID)
            repositoryError = nil
            reloadRepositories()
            return true
        } catch { repositoryError = error.localizedDescription; return false }
    }

    func removeRepository(_ link: SetupRepositoryLink) {
        do {
            try SetupRepositoryStore().remove(scope: link.scope, projectID: link.projectID, repositoryID: link.repository.id)
            repositoryError = nil
            reloadRepositories()
        } catch { repositoryError = error.localizedDescription }
    }

    func clearRepositoryError() { repositoryError = nil }
}
