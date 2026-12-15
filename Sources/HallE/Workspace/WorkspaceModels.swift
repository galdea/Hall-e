import Foundation
import AppKit
import Observation
import GRDB

/// The window has three places. The six sidebar routes that came before
/// (today, inbox, projects, meetings, people, search) still decode — see
/// `restoration(forStoredValue:)` — so a Mac that stored one of them lands
/// somewhere sensible instead of being reset.
enum WorkspaceRoute: String, CaseIterable, Identifiable, Hashable {
    case today, recordings, projects
    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: PublicUICopy.text("Today", "Hoy")
        case .recordings: PublicUICopy.text("Recordings", "Grabaciones")
        case .projects: PublicUICopy.text("Projects", "Proyectos")
        }
    }

    var symbol: String {
        switch self {
        case .today: "sun.max"
        case .recordings: "waveform"
        case .projects: "folder"
        }
    }

    /// Where an older stored sidebar route lands now, and whether the toolbar
    /// search field should open focused because that route *was* search.
    static func restoration(forStoredValue raw: String?) -> WorkspaceRestoration {
        switch raw {
        case "recordings", "meetings", "people": WorkspaceRestoration(place: .recordings)
        case "projects": WorkspaceRestoration(place: .projects)
        // Search has no place of its own any more: it is a toolbar field over
        // every place, so restore the home place and put the caret in it.
        case "search": WorkspaceRestoration(place: .today, focusesSearch: true)
        // "today", "inbox" (now the attention section inside Today), nil and
        // anything unrecognised.
        default: WorkspaceRestoration(place: .today)
        }
    }
}

struct WorkspaceRestoration: Equatable {
    var place: WorkspaceRoute
    var focusesSearch: Bool = false
}

/// Remembers the place the window was left in. Kept here rather than in
/// `AppPreferences` so tests can hand it a scratch `UserDefaults`.
struct WorkspacePlaceStore {
    static let key = "workspacePlace"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func restore() -> WorkspaceRestoration {
        WorkspaceRoute.restoration(forStoredValue: defaults.string(forKey: Self.key))
    }

    func save(_ place: WorkspaceRoute) { defaults.set(place.rawValue, forKey: Self.key) }
}

/// Account and cloud surfaces stay out of sight until an account exists, and
/// come back the moment one does. Plain booleans in, plain booleans out, so
/// the rules can be read and tested without a window.
struct WorkspaceVisibility: Equatable {
    /// A Imba-Context account (the cloud agenda / project registry), not a calendar.
    var hasCloudAccount = false
    /// A connected calendar (Google, Microsoft): local sync, not the cloud.
    var hasCalendarAccount = false

    var showsAccountCalendar: Bool { hasCloudAccount }
    var showsProjectSyncStatus: Bool { hasCloudAccount }
    var showsCalendarSyncHealth: Bool { hasCalendarAccount }
}

/// One row of the Recordings list: a recording or an imported transcript,
/// flattened to the few facts the list and its filters need. A value type, so
/// filtering is testable without a database, a vault or a window.
struct RecordingRow: Identifiable, Hashable {
    enum Origin: Hashable { case recorded, importedFile, importedFromAccount }

    let id: UUID
    let title: String
    let date: Date
    let projectID: String?
    let projectName: String?
    let status: TranscriptStatus
    /// Lowercased names and e-mail addresses of whoever was in the meeting.
    let people: [String]
    let origin: Origin
    var isTextOnly = false
    var wasAudioPruned = false
    /// Nobody has said which project this belongs to *and* nobody has decided
    /// it belongs to none — deciding "no project" settles it for good.
    var needsProject = false

    /// What the "Needs review" filter shows: anything not yet settled — it did
    /// not finish, or the project question is still open. Transcribing and
    /// pending rows belong here, because the list is where they are watched.
    var needsReview: Bool { status != .completed || needsProject }

    /// What the sidebar badge counts: only what the user can actually do
    /// something about — a transcript that failed, or an open project
    /// question. Pending and transcribing resolve on their own, so counting
    /// them would ask for attention nothing can be given.
    var needsAction: Bool { status == .failed || needsProject }
}

struct RecordingsFilter: Equatable {
    enum Period: String, CaseIterable, Identifiable {
        case anyTime, week, month, year
        var id: String { rawValue }
        var days: Int? {
            switch self { case .anyTime: nil; case .week: 7; case .month: 30; case .year: 365 }
        }
        var title: String {
            switch self {
            case .anyTime: PublicUICopy.text("Any date", "Cualquier fecha")
            case .week: PublicUICopy.text("Last 7 days", "Últimos 7 días")
            case .month: PublicUICopy.text("Last 30 days", "Últimos 30 días")
            case .year: PublicUICopy.text("Last year", "Último año")
            }
        }

        /// What the closed control says. The menu row keeps `title`; the bar
        /// has four filters to fit in a 350pt column in two languages, so the
        /// control itself drops the words the funnel icon already implies.
        var shortTitle: String {
            switch self {
            case .anyTime: PublicUICopy.text("Date", "Fecha")
            case .week: PublicUICopy.text("7 days", "7 días")
            case .month: PublicUICopy.text("30 days", "30 días")
            case .year: PublicUICopy.text("1 year", "1 año")
            }
        }
    }

    var needsReviewOnly = false
    var projectID: String?
    var personID: String?
    var period: Period = .anyTime

    var isActive: Bool { needsReviewOnly || projectID != nil || personID != nil || period != .anyTime }
}

/// What one control in the Recordings filter bar writes on itself. The bar
/// used to spell every filter out and truncated to "Needs rev…", "Any proj…",
/// "Anyo…" at the column's 350pt minimum, so an idle control now shows a short
/// noun beside its icon and the sentence it replaced stays in the menu, in the
/// tooltip and in the accessibility label.
struct RecordingsFilterLabel: Equatable {
    /// Drawn on the control, beside the icon.
    var short: String
    /// Read by VoiceOver and shown on hover: never shortened.
    var full: String
    /// Whether this filter is narrowing the list, which the bar draws.
    var isSet: Bool
}

/// The filter bar's copy, kept out of the view so both languages can be read
/// off a test rather than off a screenshot.
enum RecordingsFilterCopy {
    /// Longest a chosen project or person may be before the control starts
    /// stealing room from the other three filters. Chosen so a name still
    /// reads, and shortening happens here rather than as a truncating frame,
    /// so the result is the same in a test and on screen.
    static let nameLimit = 18

    static var anyProject: String { PublicUICopy.text("Any project", "Cualquier proyecto") }
    static var anyone: String { PublicUICopy.text("Anyone", "Cualquiera") }
    static var needsReviewTitle: String { PublicUICopy.text("Needs review", "Por revisar") }

    /// A name no longer than `nameLimit`, with an ellipsis standing in for what
    /// was dropped. Whitespace at the cut is trimmed so the ellipsis sits on a
    /// word rather than floating after a space.
    static func shortened(_ name: String, limit: Int = nameLimit) -> String {
        guard name.count > limit else { return name }
        let kept = String(name.prefix(limit - 1)).trimmingCharacters(in: .whitespaces)
        return kept + "…"
    }

    /// `name` is the project this filter resolves to, or nil for "any" — which
    /// includes a stored project that no longer exists, so a deleted project
    /// reads as no filter at all rather than as a filter nothing matches.
    static func project(named name: String?) -> RecordingsFilterLabel {
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            return RecordingsFilterLabel(short: PublicUICopy.text("Project", "Proyecto"),
                                         full: anyProject, isSet: false)
        }
        return RecordingsFilterLabel(short: shortened(name),
                                     full: PublicUICopy.text("Project: \(name)", "Proyecto: \(name)"),
                                     isSet: true)
    }

    /// Same rule as `project(named:)`: an unresolvable person reads as "anyone".
    static func person(named name: String?) -> RecordingsFilterLabel {
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            return RecordingsFilterLabel(short: PublicUICopy.text("Person", "Persona"),
                                         full: anyone, isSet: false)
        }
        return RecordingsFilterLabel(short: shortened(name),
                                     full: PublicUICopy.text("Person: \(name)", "Persona: \(name)"),
                                     isSet: true)
    }

    static func period(_ period: RecordingsFilter.Period) -> RecordingsFilterLabel {
        RecordingsFilterLabel(short: period.shortTitle, full: period.title, isSet: period != .anyTime)
    }

    static func needsReview(_ isOn: Bool) -> RecordingsFilterLabel {
        RecordingsFilterLabel(short: PublicUICopy.text("Review", "Revisar"),
                              full: needsReviewTitle, isSet: isOn)
    }

    /// Every control in the bar, left to right, for a filter and the names it
    /// resolved to. The bar draws these; a test reads them.
    static func all(for filter: RecordingsFilter, projectName: String?,
                    personName: String?) -> [RecordingsFilterLabel] {
        [needsReview(filter.needsReviewOnly), project(named: projectName),
         person(named: personName), period(filter.period)]
    }
}

enum RecordingsBrowser {
    static func matches(_ row: RecordingRow, person: Person) -> Bool {
        let identities = Set(row.people)
        if identities.contains(person.name.lowercased()) { return true }
        return person.emails.contains { identities.contains($0.lowercased()) }
    }

    static func within(_ period: RecordingsFilter.Period, _ date: Date, now: Date) -> Bool {
        guard let days = period.days else { return true }
        return date >= now.addingTimeInterval(-Double(days) * 86_400)
    }

    static func matches(_ row: RecordingRow, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if row.title.localizedCaseInsensitiveContains(trimmed) { return true }
        if row.projectName?.localizedCaseInsensitiveContains(trimmed) == true { return true }
        return row.people.contains { $0.localizedCaseInsensitiveContains(trimmed) }
    }

    /// Newest first, which is how a transcript list is read.
    static func rows(_ rows: [RecordingRow], matching filter: RecordingsFilter,
                     person: Person? = nil, query: String = "", now: Date = Date()) -> [RecordingRow] {
        rows.filter { row in
            if filter.needsReviewOnly && !row.needsReview { return false }
            if let projectID = filter.projectID, row.projectID != projectID { return false }
            if let person, !matches(row, person: person) { return false }
            if !within(filter.period, row.date, now: now) { return false }
            return matches(row, query: query)
        }.sorted { $0.date > $1.date }
    }
}

/// Search is one toolbar field over the whole window, so its results arrive
/// grouped by what they are rather than by where they were found.
struct WorkspaceSearchResult: Identifiable, Hashable {
    let id: String
    let title: String
    var detail: String?
    /// When the result happens on a day — a calendar meeting — the view shows
    /// it, because recurring meetings share a title. Formatting stays in the
    /// view so the language and locale are the app's, not the model's.
    var date: Date?
    let selection: WorkspaceSelection
}

struct WorkspaceSearchResults: Equatable {
    var transcripts: [WorkspaceSearchResult] = []
    /// Calendar meetings, recorded or not: the only way to reach a meeting
    /// that has not happened yet now that the Meetings place is gone.
    var meetings: [WorkspaceSearchResult] = []
    var projects: [WorkspaceSearchResult] = []
    var people: [WorkspaceSearchResult] = []
    var notes: [WorkspaceSearchResult] = []

    var total: Int {
        transcripts.count + meetings.count + projects.count + people.count + notes.count
    }
    var isEmpty: Bool { total == 0 }
}

enum WorkspaceSearch {
    /// `limit` caps the short groups. Notes keep the vault search's own fifty,
    /// which is what the retired Search place showed, and meetings keep fifty
    /// too: a weekly title would otherwise fill ten rows with this month and
    /// hide the meeting next quarter that the search was for.
    static func group(query: String, recordings: [RecordingRow], projects: [Project],
                      people: [Person], notes: [VaultDocument], meetings: [UnifiedEvent] = [],
                      projectReference: (UnifiedEvent) -> String? = { $0.projectId },
                      limit: Int = 10, notesLimit: Int = 50, meetingsLimit: Int = 50,
                      now: Date = Date()) -> WorkspaceSearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return WorkspaceSearchResults() }
        var results = WorkspaceSearchResults()
        results.transcripts = recordings.filter { RecordingsBrowser.matches($0, query: trimmed) }
            .sorted { $0.date > $1.date }.prefix(limit).map {
                WorkspaceSearchResult(id: "recording-\($0.id)", title: $0.title,
                                      detail: $0.projectName, selection: .recording($0.id))
            }
        // An agenda event has no transcript, so nothing else in the window can
        // find it: title or project, nearest to now first, one row per meeting.
        var seenMeetings: Set<String> = []
        // Cancelled events are not meetings any more (the Today list drops
        // them too), and the project is the one the person chose, not the
        // calendar's first guess.
        results.meetings = meetings.filter { event in
            event.status != "cancelled"
                && (event.title.localizedCaseInsensitiveContains(trimmed)
                    || projectReference(event)?.localizedCaseInsensitiveContains(trimmed) == true)
        }.filter { seenMeetings.insert($0.dedupKey).inserted }
            .sorted { abs($0.startTs.timeIntervalSince(now)) < abs($1.startTs.timeIntervalSince(now)) }
            .prefix(meetingsLimit).map { event in
                // The stored reference can be a slug; the row shows the name.
                let reference = projectReference(event)
                let project = AliasStore.project(resolving: reference, in: projects)
                return WorkspaceSearchResult(id: "meeting-\(event.dedupKey)", title: event.title,
                                             detail: project?.name ?? reference,
                                             date: event.startTs,
                                             selection: .meeting(event.dedupKey))
            }
        results.projects = projects.filter { project in
            project.name.localizedCaseInsensitiveContains(trimmed)
                || project.aliases.contains { $0.text.localizedCaseInsensitiveContains(trimmed) }
        }.prefix(limit).map {
            WorkspaceSearchResult(id: "project-\($0.id)", title: $0.name, selection: .project($0.id))
        }
        results.people = people.filter { person in
            person.name.localizedCaseInsensitiveContains(trimmed)
                || person.emails.contains { $0.localizedCaseInsensitiveContains(trimmed) }
        }.prefix(limit).map {
            WorkspaceSearchResult(id: "person-\($0.id)", title: $0.name,
                                  detail: $0.emails.first, selection: .person($0.id))
        }
        results.notes = notes.prefix(notesLimit).map {
            WorkspaceSearchResult(id: "note-\($0.path)", title: $0.title,
                                  detail: $0.path, selection: .document($0.path))
        }
        return results
    }
}

extension TranscriptStatus {
    /// The raw values are storage, not copy: a list says "Ready", not "completed".
    var displayLabel: String {
        switch self {
        case .completed: PublicUICopy.text("Ready", "Lista")
        case .failed: PublicUICopy.text("Failed", "Falló")
        case .inProgress: PublicUICopy.text("Transcribing", "Transcribiendo")
        case .pending: PublicUICopy.text("Pending", "En espera")
        }
    }
}

enum WorkspaceSelection: Hashable {
    case meeting(String), project(String), recording(UUID), action(String), person(String), document(String)
    /// Someone else's project the person belongs to (`SharedWithMeProject.id`). Never one of the
    /// person's own projects, which are `.project`.
    case sharedProject(String)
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
    var retrySessionID: UUID? = nil
    var isProcessing: Bool = false
}

enum ProjectActivityKind: String {
    case meeting, recording, note, codex, chatGPT, whatsApp, localGit, snapshot

    var symbol: String {
        switch self {
        case .meeting: "calendar"
        case .recording: "waveform"
        case .note: "doc.text"
        case .codex: "terminal"
        case .chatGPT: "sparkles"
        case .whatsApp: "message.fill"
        case .localGit: "arrow.triangle.branch"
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
    /// The same resolution as `recordingProjectNames`, keyed for the project
    /// filter in Recordings, which has to compare identity and not a label.
    var recordingProjectIDs: [UUID: String] = [:]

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
            recordingProjectIDs[session.id] = project.id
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
    private let placeStore: WorkspacePlaceStore
    var route: WorkspaceRoute {
        // A query covers the list column, so going to a place has to put the
        // place back rather than leave the results sitting on top of it.
        didSet { if route != oldValue { selection = nil; searchQuery = ""; placeStore.save(route) } }
    }
    /// Set when something asks for the caret in the toolbar search field: the
    /// shortcut, or restoring a Mac last left on the retired Search route.
    var pendingSearchFocus = false
    var showAccountAgenda = false
    var focusedAccountMeetingID: String?
    struct EventDay: Identifiable { let id = UUID(); var day: Date }
    var newGoogleEvent: EventDay?
    var agendaDay: Date?
    var selection: WorkspaceSelection?
    var requestedMeeting: UnifiedEvent?

    func focusSearch() { pendingSearchFocus = true }

    /// A meeting opens where its day lives — Today, on that day — so the list
    /// beside the inspector shows the meeting rather than an unrelated one.
    func openMeeting(dedupKey: String, calendar: Calendar = .current) {
        guard !dedupKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        route = .today
        searchQuery = ""
        selection = .meeting(dedupKey)
        requestedMeeting = appState.agenda.first { $0.dedupKey == dedupKey }
        if requestedMeeting == nil {
            let visibleAccounts = Set(appState.accounts.map(\.email))
            requestedMeeting = try? AppDatabase.shared.dbQueue.read { db in
                guard let event = try UnifiedEvent.fetchOne(db, key: dedupKey),
                      AppState.visible(event, accounts: visibleAccounts) else { return nil }
                return event
            }
        }
        agendaDay = Self.agendaDay(showing: requestedMeeting, calendar: calendar)
    }

    /// Which day the Today list lands on for a meeting. A meeting that is
    /// nowhere to be found — neither on the agenda nor in the database — puts
    /// the list back on today rather than leaving it on whatever unrelated day
    /// was last shown; the inspector beside it says the item is unavailable.
    nonisolated static func agendaDay(showing event: UnifiedEvent?,
                                      calendar: Calendar = .current) -> Date? {
        guard let start = event?.startTs else { return nil }
        return calendar.isDateInToday(start) ? nil : calendar.startOfDay(for: start)
    }

    /// The Today list has to show the meeting that was asked for even when the
    /// live agenda no longer holds it — a meeting opened from the database by
    /// `openMeeting(dedupKey:)`, for instance, after a calendar stopped syncing.
    nonisolated static func agendaEvents(_ agenda: [UnifiedEvent],
                                         including requested: UnifiedEvent?) -> [UnifiedEvent] {
        guard let requested,
              !agenda.contains(where: { $0.dedupKey == requested.dedupKey }) else { return agenda }
        return agenda + [requested]
    }

    func openRecording(id: UUID) {
        route = .recordings
        searchQuery = ""
        selection = .recording(id)
    }

    func openToday(date: Date? = nil) {
        route = .today
        searchQuery = ""
        agendaDay = date
        selection = nil
    }

    /// A day picked in the Today calendar. Unlike `openToday`, it leaves the
    /// selection alone: the meeting open in the detail column stays open while
    /// the list beside it moves to another day. `nil` is today.
    func openDay(_ date: Date?, calendar: Calendar = .current) {
        agendaDay = date.flatMap { calendar.isDateInToday($0) ? nil : calendar.startOfDay(for: $0) }
    }

    var searchQuery = "" { didSet { scheduleSearch() } }
    private var foundNotes: [VaultDocument] = []
    var searchResults: [VaultDocument] {
        guard let key = NotesFolderAccounts.currentIndexKey else { return [] }
        return foundNotes.filter { $0.notesFolderKey == key }
    }
    var isSearching = false
    var searchError: String?
    var directoryRevision = 0
    private var searchTask: Task<Void, Never>?
    private var followUpStore = ProjectFollowUpStore()
    private(set) var followUpPersistenceError: String?

    convenience init() { self.init(appState: .shared) }

    init(appState: AppState, placeStore: WorkspacePlaceStore = WorkspacePlaceStore()) {
        self.appState = appState
        self.placeStore = placeStore
        let restoration = placeStore.restore()
        self.route = restoration.place
        self.pendingSearchFocus = restoration.focusesSearch
        // `didSet` does not run for the assignment above, so a retired value
        // (the old "search" route) would otherwise be read, and would grab the
        // search field, on every launch until the person changed place once.
        if restoration.focusesSearch { placeStore.save(restoration.place) }
        self.followUpPersistenceError = followUpStore.loadError
    }

    var visibility: WorkspaceVisibility {
        WorkspaceVisibility(hasCloudAccount: AccountAgendaModel.shared.account != nil,
                            hasCalendarAccount: !appState.accounts.isEmpty)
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

    /// Every transcript in one list — recorded here, imported from a file, or
    /// delivered by an account — flattened for the Recordings place.
    var recordingRows: [RecordingRow] {
        let index = projectMeetings
        let agenda = Dictionary(appState.agenda.map { ($0.dedupKey, $0) }, uniquingKeysWith: { first, _ in first })
        let decisions = appState.projectDecisions
        return recordings.map { session in
            let event = agenda[session.eventDedupKey] ?? session.eventSnapshot
            let attendees = session.eventSnapshot?.attendees ?? event?.attendees ?? []
            let people = attendees.flatMap { [$0.name, $0.email] }.compactMap { $0?.lowercased() }
            let origin: RecordingRow.Origin = if session.accountImport != nil { .importedFromAccount }
                else if session.importedAudio != nil { .importedFile } else { .recorded }
            let projectID = index.recordingProjectIDs[session.id]
            return RecordingRow(id: session.id, title: session.eventTitle,
                                date: session.eventStartAt ?? session.startedAt,
                                projectID: projectID,
                                projectName: index.recordingProjectNames[session.id],
                                status: session.transcriptStatus, people: people,
                                origin: origin, isTextOnly: session.isTextOnly,
                                wasAudioPruned: session.wasAudioPruned,
                                needsProject: projectID == nil
                                    && (event.map { decisions.needsProject($0) } ?? false))
        }
    }

    var groupedSearchResults: WorkspaceSearchResults {
        WorkspaceSearch.group(query: searchQuery, recordings: recordingRows, projects: projects,
                              people: people, notes: searchResults, meetings: appState.agenda,
                              projectReference: { [decisions = appState.projectDecisions] event in
                                  switch decisions.decision(for: event) {
                                  case .assigned(let id): return id
                                  case .none: return event.projectId
                                  }
                              })
    }

    /// The Today list, including a meeting opened from the database fallback.
    var todayEvents: [UnifiedEvent] {
        let visible = Set(appState.accounts.map(\.email))
        let requested = requestedMeeting.flatMap { DebugFixtures.isActive || AppState.visible($0, accounts: visible) ? $0 : nil }
        return Self.agendaEvents(appState.agenda, including: requested)
    }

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
            case .localGit: .localGit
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
                          title: $0.title,
                          detail: PublicUICopy.text("Assign this meeting to a project.",
                                                    "Asigna esta reunión a un proyecto."),
                          selection: .meeting($0.dedupKey))
        }
        result += Self.transcriptionAttentionItems(from: recordings) { sessionID in
            RecordingCoordinator.isProcessing(sessionID: sessionID)
        }
        if let error = appState.lastSyncError, !appState.accounts.isEmpty {
            result.append(AttentionItem(id: "sync", kind: .sync, severity: .error,
                                        title: PublicUICopy.text("Calendar sync needs attention",
                                                                 "La sincronización del calendario necesita atención"),
                                        detail: error, selection: nil))
        }
        return result.sorted { $0.severity > $1.severity }
    }

    /// Deduplicates failed transcription notices by recording ID and exposes a
    /// direct Retry action only when `MeetingTranscriptionAction` permits it
    /// (never for ambiguous billing / already-queued jobs).
    static func transcriptionAttentionItems(
        from recordings: [RecordingSession],
        hasPlayableAudio: (RecordingSession) -> Bool = { $0.hasPlayableAudio },
        isProcessing: (UUID) -> Bool
    ) -> [AttentionItem] {
        var seen = Set<UUID>()
        var items: [AttentionItem] = []
        for session in recordings where session.transcriptStatus == .failed {
            guard seen.insert(session.id).inserted else { continue }
            let processing = isProcessing(session.id)
            let action = MeetingTranscriptionAction.evaluate(
                isFinished: session.isFinished,
                hasAudio: hasPlayableAudio(session),
                job: session.transcriptionJob ?? .legacy(status: session.transcriptStatus),
                isProcessing: processing || session.transcriptStatus == .inProgress,
                isTextOnly: session.isTextOnly,
                isAudioPruned: session.wasAudioPruned
            )
            let detail: String
            let retrySessionID: UUID?
            let inFlight: Bool
            switch action {
            case .transcribe:
                detail = PublicUICopy.text("Transcription failed. Audio remains safe on this Mac.",
                                           "La transcripción falló. El audio sigue a salvo en este Mac.")
                retrySessionID = session.id
                inFlight = false
            case .unavailable(.processing):
                detail = PublicUICopy.text("This recording is already queued or being transcribed.",
                                           "Esta grabación ya está en cola o se está transcribiendo.")
                retrySessionID = nil
                inFlight = true
            case .unavailable(.providerReview):
                detail = PublicUICopy.text("Review whether the last upload completed before retrying.",
                                           "Revisa si el último envío se completó antes de reintentar.")
                retrySessionID = nil
                inFlight = false
            default:
                detail = action.help
                retrySessionID = nil
                inFlight = false
            }
            items.append(AttentionItem(
                id: "transcript-\(session.id.uuidString)",
                kind: .transcription,
                severity: .error,
                title: session.eventTitle,
                detail: detail,
                selection: .recording(session.id),
                retrySessionID: retrySessionID,
                isProcessing: inFlight
            ))
        }
        return items
    }

    func badge(for route: WorkspaceRoute) -> Int {
        switch route {
        case .today: attentionItems.count
        // Only what the user can act on — a badge that counts transcripts
        // still being written asks for attention that changes nothing.
        case .recordings: recordingRows.filter(\.needsAction).count
        case .projects: 0
        }
    }

    /// Runs the current query again. Rebuilding the note index changes what a
    /// search would find, so the results on screen are asked for once more
    /// instead of waiting for the user to retype.
    func refreshSearch() { scheduleSearch() }

    private func scheduleSearch() {
        searchTask?.cancel()
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { foundNotes = []; isSearching = false; searchError = nil; return }
        isSearching = true; searchError = nil
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let docs = await VaultIndex.shared.search(query, limit: 50)
            guard !Task.isCancelled else { return }
            self?.foundNotes = docs
            self?.isSearching = false
        }
    }
}

/// Shared actions keep the status menu and popover consistent.
@MainActor
enum WorkspaceNavigation {
    /// The one meeting the popover, the status menu and the Workspace put
    /// forward: timed, not over, not cancelled, not declined.
    ///
    /// - Of the meetings already running, the one that started **last** — a
    ///   9:00–13:00 block does not hide the 10:00 call inside it.
    /// - A meeting about to start (`PopoverFocusState.nearWindow`) wins over a
    ///   running one only when the two overlap and the running one has been
    ///   going for longer than that window. Back-to-back meetings do not
    ///   overlap, so the one in progress keeps the focus until it ends.
    /// - A timed event longer than a day ("Mon → Fri, out of office") is a
    ///   banner, not a meeting to join or record: it is never the focus.
    static func nextMeeting(in events: [UnifiedEvent], now: Date = Date()) -> UnifiedEvent? {
        let candidates = events.filter {
            !$0.isAllDay && $0.endTs > now && $0.status != "cancelled" && $0.effectiveResponse != "declined"
                && $0.endTs.timeIntervalSince($0.startTs) <= 24 * 60 * 60
        }
        let upcoming = candidates.filter { $0.startTs > now }
            .min { $0.startTs == $1.startTs ? $0.dedupKey < $1.dedupKey : $0.startTs < $1.startTs }
        // Latest start first; the same tie-break as before on equal starts.
        let running = candidates.filter { $0.startTs <= now }
            .min { $0.startTs == $1.startTs ? $0.dedupKey < $1.dedupKey : $0.startTs > $1.startTs }
        guard let running else { return upcoming }
        let window = PopoverFocusState.nearWindow
        if let upcoming, upcoming.startTs.timeIntervalSince(now) < window,
           upcoming.startTs < running.endTs, now.timeIntervalSince(running.startTs) >= window {
            return upcoming
        }
        return running
    }

    /// One click, and it records. Every caller of this used to open the 560×510
    /// New Recording window, whose only two decisions — the name and the audio
    /// source — both already had safe answers: the name is optional and asked
    /// for again afterwards, and the source is the one the owner last chose by
    /// hand. The window is still one item away, as *Recording options…*.
    static func startRecording() {
        RecordingQuickStart.startWithDefaults()
    }

    static func showRecordingOptions() {
        NewRecordingWindowController.shared.show()
    }
}
