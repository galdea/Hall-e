import Foundation
import AppKit
import Observation
import GRDB

enum WorkspaceRoute: String, CaseIterable, Identifiable, Hashable {
    case today, inbox, projects, meetings, actions, people, search
    var id: String { rawValue }

    var title: String { L10n.text("workspace.\(rawValue)") }
    var symbol: String {
        switch self {
        case .today: "sun.max"
        case .inbox: "tray"
        case .projects: "folder"
        case .meetings: "calendar.badge.clock"
        case .actions: "checklist"
        case .people: "person.2"
        case .search: "magnifyingglass"
        }
    }
}

enum WorkspaceSelection: Hashable {
    case meeting(String), project(String), recording(UUID), action(String), person(String), document(String)
}

enum AttentionSeverity: Int, Comparable {
    case info, warning, error
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct AttentionItem: Identifiable, Hashable {
    enum Kind: String { case classification, transcription, sync, vault, action }
    let id: String
    let kind: Kind
    let severity: AttentionSeverity
    let title: String
    let detail: String
    let selection: WorkspaceSelection?
}

enum ProjectActivityKind: String {
    case meeting, recording, note, codex, chatGPT, whatsApp, snapshot

    var symbol: String {
        switch self {
        case .meeting: "calendar"
        case .recording: "waveform"
        case .note: "doc.text"
        case .codex: "terminal"
        case .chatGPT: "sparkles"
        case .whatsApp: "message.fill"
        case .snapshot: "wand.and.stars"
        }
    }
}

struct ProjectActivityItem: Identifiable, Hashable {
    var id: String
    var kind: ProjectActivityKind
    var title: String
    var detail: String?
    var date: Date
    var selection: WorkspaceSelection?
}

/// Local workspace projection. Calendar rows and recording manifests stay unchanged.
struct WorkspaceProjectMeetings {
    var events: [String: [UnifiedEvent]] = [:]
    var archived: [String: [RecordingSession]] = [:]
    var recordingProjectNames: [UUID: String] = [:]

    init(agenda: [UnifiedEvent], recordings: [String: RecordingSession],
         decisions: LocalProjectDecisions, projects: [Project]) {
        func resolve(_ event: UnifiedEvent) -> Project? {
            let reference: String?
            switch decisions.decision(for: event) {
            case .assigned(let id): reference = id
            case .none: reference = event.projectId
            }
            return AliasStore.project(resolving: reference, in: projects)
        }

        var liveKeys: Set<String> = []
        var liveProjects: [String: Project] = [:]
        for var event in agenda where liveKeys.insert(event.dedupKey).inserted {
            if let project = resolve(event) {
                liveProjects[event.dedupKey] = project
                event.projectId = project.name
                events[project.id, default: []].append(event)
            }
        }
        for (key, session) in recordings where session.eventDedupKey == key {
            let project: Project?
            if liveKeys.contains(key) {
                project = liveProjects[key]
            } else if let occurrence = decisions.occurrences[key] {
                // A confirmed "no project" also overrides the archived manifest.
                project = AliasStore.project(resolving: occurrence.projectId, in: projects)
            } else if let snapshot = session.eventSnapshot, snapshot.dedupKey == key {
                project = resolve(snapshot)
            } else { project = nil }
            guard let project else { continue }
            recordingProjectNames[session.id] = project.name
            if !liveKeys.contains(key), session.isFinished { archived[project.id, default: []].append(session) }
        }
    }

    func count(for project: Project) -> Int {
        (events[project.id]?.count ?? 0) + (archived[project.id]?.count ?? 0)
    }
}

@MainActor
@Observable
final class WorkspaceViewModel {
    let appState: AppState
    var route: WorkspaceRoute = .today {
        didSet { if route != oldValue { selection = nil } }
    }
    var showAccountAgenda = false
    var focusedAccountMeetingID: String?
    struct EventDay: Identifiable { let id = UUID(); var day: Date }
    var newGoogleEvent: EventDay?
    var agendaDay: Date?
    var selection: WorkspaceSelection?
    var requestedMeeting: UnifiedEvent?

    func openMeeting(dedupKey: String) {
        guard !dedupKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        route = .meetings
        selection = .meeting(dedupKey)
        requestedMeeting = appState.agenda.first { $0.dedupKey == dedupKey }
        if requestedMeeting == nil {
            requestedMeeting = try? AppDatabase.shared.dbQueue.read { db in
                try UnifiedEvent.fetchOne(db, key: dedupKey)
            }
        }
    }

    func openToday(date: Date? = nil) {
        route = .today
        agendaDay = date
        selection = nil
    }

    var searchQuery = "" { didSet { scheduleSearch() } }
    var searchResults: [VaultDocument] = []
    var isSearching = false
    var searchError: String?
    var directoryRevision = 0
    private var searchTask: Task<Void, Never>?
    private var followUpStore = ProjectFollowUpStore()
    private(set) var followUpPersistenceError: String?

    init() {
        self.appState = .shared
        self.followUpPersistenceError = followUpStore.loadError
    }
    init(appState: AppState) {
        self.appState = appState
        self.followUpPersistenceError = followUpStore.loadError
    }

    /// One effective view for project lists, meeting context, attention, and
    /// exports. The Markdown index remains the source; local completion choices
    /// overlay its status without editing or deleting note content.
    var actionItems: [IndexedActionItem] {
        appState.actionItems.map { item in
            var effective = item
            effective.isCompleted = followUpStore.isCompleted(item)
            return effective
        }
    }

    func actionItem(id: String) -> IndexedActionItem? { actionItems.first { $0.id == id } }

    func setFollowUpCompleted(_ completed: Bool, for id: String) throws {
        do {
            try followUpStore.setCompleted(completed, for: id)
            followUpPersistenceError = nil
        } catch {
            followUpPersistenceError = error.localizedDescription
            throw error
        }
    }

    func actions(for project: Project) -> [IndexedActionItem] {
        actionItems.filter { AliasStore.shared.references($0.project, project: project) }
    }

    func actions(for event: UnifiedEvent) -> [IndexedActionItem] {
        let meetingProject = AliasStore.shared.project(resolving: event.projectId)
        return actionItems.filter { action in
            action.eventId == event.dedupKey || (meetingProject.map {
                AliasStore.shared.references(action.project, project: $0)
            } ?? false)
        }
    }

    var projects: [Project] { _ = directoryRevision; return AliasStore.shared.projects.filter { !$0.isArchived }.sorted { $0.name < $1.name } }
    var people: [Person] { _ = directoryRevision; return PeopleStore.shared.people.filter { !$0.isArchived }.sorted { $0.name < $1.name } }
    func refreshDirectory() { AliasStore.shared.reload(); PeopleStore.shared.reload(); directoryRevision += 1 }
    var recordings: [RecordingSession] { Array(appState.recordingsByEvent.values).sorted { $0.startedAt > $1.startedAt } }

    func snapshot(for project: Project) -> ProjectSnapshotRecord? {
        appState.projectSnapshots.first { $0.projectId == project.id }
    }

    func sources(for project: Project) -> [ProjectSourceRecord] {
        appState.projectSources.filter { $0.projectId == project.id }
    }

    func sourceDocuments(for project: Project) -> [ProjectSourceDocument] {
        appState.projectSourceDocuments.filter { $0.projectId == project.id }
    }

    func assistantMessages(for project: Project) -> [ProjectAssistantMessageRecord] {
        appState.projectAssistantMessages.filter { $0.projectId == project.id }
    }

    var projectMeetings: WorkspaceProjectMeetings {
        _ = directoryRevision
        return WorkspaceProjectMeetings(agenda: appState.agenda, recordings: appState.recordingsByEvent,
                                        decisions: appState.projectDecisions, projects: AliasStore.shared.projects)
    }

    func activity(for project: Project, meetings: WorkspaceProjectMeetings? = nil) -> [ProjectActivityItem] {
        let meetings = meetings ?? projectMeetings
        var items = (meetings.events[project.id] ?? []).map {
            ProjectActivityItem(id: "meeting-\($0.dedupKey)", kind: .meeting, title: $0.title,
                                detail: $0.descriptionText, date: $0.startTs,
                                selection: .meeting($0.dedupKey))
        }
        items += (meetings.archived[project.id] ?? []).map {
            ProjectActivityItem(id: "recording-\($0.id)", kind: .recording, title: $0.eventTitle,
                                detail: nil, date: $0.eventStartAt ?? $0.startedAt, selection: .recording($0.id))
        }
        items += appState.vaultDocuments.filter { project.matchesReference($0.project) }.map {
            ProjectActivityItem(id: "note-\($0.path)", kind: .note, title: $0.title,
                                detail: $0.path, date: $0.modifiedAt, selection: .document($0.path))
        }
        items += sourceDocuments(for: project).map {
            let kind: ProjectActivityKind = switch $0.kind {
            case .codex: .codex
            case .chatGPT: .chatGPT
            case .whatsApp: .whatsApp
            case .obsidian: .note
            }
            return ProjectActivityItem(id: "source-\($0.id)", kind: kind, title: $0.title,
                                       detail: $0.author, date: $0.occurredAt ?? $0.importedAt,
                                       selection: nil)
        }
        if let snapshot = snapshot(for: project) {
            items.append(ProjectActivityItem(id: "snapshot-\(snapshot.sourceRevision)", kind: .snapshot,
                                             title: "Project brief refreshed", detail: snapshot.status,
                                             date: snapshot.generatedAt, selection: nil))
        }
        return items.sorted { $0.date > $1.date }
    }

    func projectSuggestion(for event: UnifiedEvent) -> LocalProjectSuggestion? {
        _ = directoryRevision
        guard appState.projectDecisions.needsProject(event) else { return nil }
        return LocalProjectSuggestion.evaluate(event, history: appState.agenda, decisions: appState.projectDecisions,
                                               projects: AliasStore.shared.classificationProjects(), now: Date(),
                                               recordingIndex: appState.recordingIndex.withSnapshot)
    }

    var attentionItems: [AttentionItem] {
        var result = appState.agenda.filter { appState.projectDecisions.needsProject($0) && $0.endTs > Date().addingTimeInterval(-86_400) }.map {
            AttentionItem(id: "classify-\($0.dedupKey)", kind: .classification, severity: .warning,
                          title: $0.title, detail: "Assign this meeting to a project.", selection: .meeting($0.dedupKey))
        }
        result += recordings.filter { $0.transcriptStatus == .failed }.map {
            AttentionItem(id: "transcript-\($0.id)", kind: .transcription, severity: .error,
                          title: $0.eventTitle, detail: "Transcription failed. Audio remains safe on this Mac.", selection: .recording($0.id))
        }
        if let error = appState.lastSyncError {
            result.append(AttentionItem(id: "sync", kind: .sync, severity: .error,
                                        title: "Calendar sync needs attention", detail: error, selection: nil))
        }
        return result.sorted { $0.severity > $1.severity }
    }

    func badge(for route: WorkspaceRoute) -> Int {
        switch route {
        case .inbox: attentionItems.count
        case .actions: 0
        case .meetings: recordings.filter { $0.transcriptStatus == .failed }.count
        default: 0
        }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { searchResults = []; isSearching = false; searchError = nil; return }
        isSearching = true; searchError = nil
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let docs = await VaultIndex.shared.search(query, limit: 50)
            guard !Task.isCancelled else { return }
            self?.searchResults = docs
            self?.isSearching = false
        }
    }
}

/// Shared actions keep the status menu and popover consistent.
@MainActor
enum WorkspaceNavigation {
    static func nextMeeting(in events: [UnifiedEvent], now: Date = Date()) -> UnifiedEvent? {
        events.filter {
            !$0.isAllDay && $0.endTs > now && $0.status != "cancelled" && $0.effectiveResponse != "declined"
        }.sorted { $0.startTs == $1.startTs ? $0.dedupKey < $1.dedupKey : $0.startTs < $1.startTs }.first
    }

    static func startRecording() {
        NewRecordingWindowController.shared.show()
    }
}
