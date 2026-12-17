import Testing
import Foundation
@testable import HallE

/// The window has three places. These cover the pure parts of that shell:
/// where an old stored route lands, what the toolbar hides without an account,
/// and how the Recordings filters and the toolbar search narrow a list.
@Suite("Workspace places")
struct WorkspacePlacesTests {

    // MARK: - Routes

    @Test func thereAreThreePlaces() {
        #expect(WorkspaceRoute.allCases.map(\.rawValue) == ["today", "recordings", "projects"])
        for place in WorkspaceRoute.allCases {
            #expect(!place.title.isEmpty)
            #expect(!place.symbol.isEmpty)
        }
    }

    @Test func placeTitlesAreBilingual() {
        PublicUICopy.$languageOverride.withValue("en") {
            #expect(WorkspaceRoute.today.title == "Today")
            #expect(WorkspaceRoute.recordings.title == "Recordings")
            #expect(WorkspaceRoute.projects.title == "Projects")
        }
        PublicUICopy.$languageOverride.withValue("es") {
            #expect(WorkspaceRoute.today.title == "Hoy")
            #expect(WorkspaceRoute.recordings.title == "Grabaciones")
            #expect(WorkspaceRoute.projects.title == "Proyectos")
        }
    }

    @Test func oldStoredRoutesMapOntoTheThreePlaces() {
        #expect(WorkspaceRoute.restoration(forStoredValue: "today") == WorkspaceRestoration(place: .today))
        // Inbox became the attention section inside Today.
        #expect(WorkspaceRoute.restoration(forStoredValue: "inbox") == WorkspaceRestoration(place: .today))
        #expect(WorkspaceRoute.restoration(forStoredValue: "meetings") == WorkspaceRestoration(place: .recordings))
        // People became a filter in Recordings.
        #expect(WorkspaceRoute.restoration(forStoredValue: "people") == WorkspaceRestoration(place: .recordings))
        #expect(WorkspaceRoute.restoration(forStoredValue: "projects") == WorkspaceRestoration(place: .projects))
    }

    @Test func theRetiredSearchRouteRestoresFocusInTheToolbarField() {
        let restored = WorkspaceRoute.restoration(forStoredValue: "search")
        #expect(restored.place == .today)
        #expect(restored.focusesSearch)
        // Nothing else asks for focus.
        for stored in ["today", "inbox", "meetings", "people", "projects", "recordings"] {
            #expect(!WorkspaceRoute.restoration(forStoredValue: stored).focusesSearch)
        }
    }

    @Test func unknownAndMissingStoredValuesFallBackToToday() {
        #expect(WorkspaceRoute.restoration(forStoredValue: nil) == WorkspaceRestoration(place: .today))
        #expect(WorkspaceRoute.restoration(forStoredValue: "") == WorkspaceRestoration(place: .today))
        #expect(WorkspaceRoute.restoration(forStoredValue: "briefing") == WorkspaceRestoration(place: .today))
    }

    @Test func thePlaceIsRestoredAcrossLaunches() {
        let suite = "cl.gabriel.hall-e.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspacePlaceStore(defaults: defaults)

        #expect(store.restore() == WorkspaceRestoration(place: .today))
        store.save(.projects)
        #expect(WorkspacePlaceStore(defaults: defaults).restore() == WorkspaceRestoration(place: .projects))

        // A value written by the six-route build still opens a real place.
        defaults.set("people", forKey: WorkspacePlaceStore.key)
        #expect(store.restore() == WorkspaceRestoration(place: .recordings))
    }

    // MARK: - Visibility

    @Test func accountSurfacesStayHiddenUntilAnAccountExists() {
        let none = WorkspaceVisibility()
        #expect(!none.showsProjectSyncStatus)
        #expect(!none.showsCalendarSyncHealth(syncing: true, failed: true))

        let cloud = WorkspaceVisibility(hasCloudAccount: true)
        #expect(cloud.showsProjectSyncStatus)
        #expect(!cloud.showsCalendarSyncHealth(syncing: true, failed: true))

        let both = WorkspaceVisibility(hasCloudAccount: true, hasCalendarAccount: true)
        #expect(!both.showsCalendarSyncHealth(syncing: false, failed: false))
        #expect(both.showsCalendarSyncHealth(syncing: true, failed: false))
        #expect(both.showsCalendarSyncHealth(syncing: false, failed: true))
    }

    // MARK: - Recordings filters

    private func row(_ title: String, days: Int = 0, project: String? = nil,
                     status: TranscriptStatus = .completed, people: [String] = [],
                     origin: RecordingRow.Origin = .recorded,
                     needsProject: Bool = false) -> RecordingRow {
        RecordingRow(id: UUID(), title: title,
                     date: Date(timeIntervalSince1970: 1_700_000_000).addingTimeInterval(-Double(days) * 86_400),
                     projectID: project, projectName: project.map { $0.capitalized },
                     status: status, people: people, origin: origin,
                     needsProject: needsProject)
    }
    private var now: Date { Date(timeIntervalSince1970: 1_700_000_000) }

    private func event(_ key: String, title: String, at seconds: Double,
                       project: String? = nil) -> UnifiedEvent {
        UnifiedEvent(dedupKey: key, title: title, startTs: Date(timeIntervalSince1970: seconds),
                     endTs: Date(timeIntervalSince1970: seconds + 3_600), isAllDay: false,
                     status: "confirmed", winnerAccountEmail: "me@example.com",
                     projectId: project, sourcesJSON: "[]")
    }

    @Test func needsReviewMeansUnfinishedOrUnfiled() {
        #expect(row("filed", project: "accurate", status: .completed).needsReview == false)
        #expect(row("unfiled", status: .completed, needsProject: true).needsReview)
        #expect(row("failed", project: "accurate", status: .failed).needsReview)
        #expect(row("pending", project: "accurate", status: .pending).needsReview)
        // "No project" decided on purpose is settled, not outstanding.
        #expect(row("deliberately unfiled", status: .completed, needsProject: false).needsReview == false)
    }

    /// The badge is narrower than the filter on purpose: a transcript still
    /// being written is in the "needs review" list, but asking the user to look
    /// at it would be asking for something they cannot give.
    @Test func theBadgeCountsOnlyWhatTheUserCanActOn() {
        #expect(row("failed", project: "accurate", status: .failed).needsAction)
        #expect(row("unfiled", status: .completed, needsProject: true).needsAction)
        #expect(row("pending", project: "accurate", status: .pending).needsAction == false)
        #expect(row("transcribing", project: "accurate", status: .inProgress).needsAction == false)
        #expect(row("filed", project: "accurate", status: .completed).needsAction == false)

        // Transient states stay in the list the filter shows, all the same.
        #expect(row("pending", project: "accurate", status: .pending).needsReview)
        #expect(row("transcribing", project: "accurate", status: .inProgress).needsReview)
    }

    @Test func filtersNarrowTheOneList() {
        let rows = [
            row("Kickoff", days: 1, project: "accurate", people: ["ana@example.com", "ana ruiz"]),
            row("Imported call", days: 40, status: .failed, origin: .importedFile),
            row("Board", days: 2, project: "macul", people: ["bruno@example.com"])
        ]
        var filter = RecordingsFilter()
        #expect(RecordingsBrowser.rows(rows, matching: filter, now: now).count == 3)

        filter.needsReviewOnly = true
        #expect(RecordingsBrowser.rows(rows, matching: filter, now: now).map(\.title) == ["Imported call"])

        filter = RecordingsFilter(); filter.projectID = "macul"
        #expect(RecordingsBrowser.rows(rows, matching: filter, now: now).map(\.title) == ["Board"])

        filter = RecordingsFilter(); filter.period = .week
        #expect(RecordingsBrowser.rows(rows, matching: filter, now: now).map(\.title) == ["Kickoff", "Board"])
    }

    @Test func thePersonFilterMatchesNameOrEmail() {
        let ana = Person(id: "p-ana", name: "Ana Ruiz", emails: ["ANA@example.com"])
        let kickoff = row("Kickoff", project: "accurate", people: ["ana@example.com"])
        let board = row("Board", project: "macul", people: ["bruno@example.com", "bruno díaz"])
        #expect(RecordingsBrowser.matches(kickoff, person: ana))
        #expect(!RecordingsBrowser.matches(board, person: ana))

        let bruno = Person(id: "p-bruno", name: "Bruno Díaz", emails: [])
        #expect(RecordingsBrowser.matches(board, person: bruno))

        var filter = RecordingsFilter(); filter.personID = ana.id
        #expect(RecordingsBrowser.rows([kickoff, board], matching: filter, person: ana, now: now)
            .map(\.title) == ["Kickoff"])
    }

    @Test func filtersCombineAndTheListStaysNewestFirst() {
        let old = row("Old kickoff", days: 200, project: "accurate", status: .failed)
        let recent = row("Recent kickoff", days: 3, project: "accurate", status: .failed)
        let filed = row("Filed", days: 1, project: "accurate")
        var filter = RecordingsFilter()
        filter.needsReviewOnly = true
        filter.projectID = "accurate"
        filter.period = .month
        #expect(RecordingsBrowser.rows([old, filed, recent], matching: filter, now: now)
            .map(\.title) == ["Recent kickoff"])
        #expect(RecordingsBrowser.rows([old, filed, recent], matching: RecordingsFilter(), now: now)
            .map(\.title) == ["Filed", "Recent kickoff", "Old kickoff"])
    }

    @Test func anActiveFilterIsVisibleToTheUI() {
        #expect(!RecordingsFilter().isActive)
        var filter = RecordingsFilter(); filter.period = .year
        #expect(filter.isActive)
    }

    // MARK: - Toolbar search

    @Test func searchGroupsResultsByWhatTheyAre() {
        let recordings = [row("Kickoff with Ana", project: "accurate", people: ["ana@example.com"])]
        let projects = [Project(id: "accurate", name: "Accurate", aliases: [ProjectAlias("kickoff")])]
        let people = [Person(id: "p-ana", name: "Ana Ruiz", emails: ["ana@example.com"])]
        let notes = [VaultDocument(path: "Meetings/kickoff.md", title: "Kickoff note", type: "meeting",
                                   project: "Accurate", eventId: nil, contentHash: "h",
                                   modifiedAt: Date(), body: "body")]

        let results = WorkspaceSearch.group(query: "kickoff", recordings: recordings,
                                            projects: projects, people: people, notes: notes)
        #expect(results.transcripts.map(\.title) == ["Kickoff with Ana"])
        // The project matches through an alias, not its name.
        #expect(results.projects.map(\.title) == ["Accurate"])
        #expect(results.people.isEmpty)
        #expect(results.notes.map(\.title) == ["Kickoff note"])
        #expect(results.total == 3)

        let byPerson = WorkspaceSearch.group(query: "ana", recordings: recordings,
                                             projects: projects, people: people, notes: [])
        #expect(byPerson.people.map(\.title) == ["Ana Ruiz"])
        #expect(byPerson.transcripts.map(\.title) == ["Kickoff with Ana"])
    }

    /// Every group says where it goes: a transcript to its recording, a
    /// calendar meeting to the meeting itself, a person to the person detail.
    /// (Where the People sheet sends a row is view code, not covered here.)
    @Test func searchResultsCarryWhereToGo() {
        let recording = row("Kickoff", project: "accurate")
        let results = WorkspaceSearch.group(query: "kick", recordings: [recording],
                                            projects: [], people: [], notes: [],
                                            meetings: [event("k-kick", title: "Kickoff", at: 1_700_001_000)],
                                            now: now)
        #expect(results.transcripts.first?.selection == .recording(recording.id))
        #expect(results.meetings.first?.selection == .meeting("k-kick"))

        let ana = Person(id: "p-ana", name: "Ana Ruiz", emails: ["ana@example.com"])
        let byPerson = WorkspaceSearch.group(query: "ana", recordings: [], projects: [],
                                             people: [ana], notes: [], now: now)
        #expect(byPerson.people.first?.selection == .person("p-ana"))
    }

    @Test func anEmptyQueryReturnsNothing() {
        let results = WorkspaceSearch.group(query: "   ", recordings: [row("Kickoff")],
                                            projects: [Project(id: "a", name: "A", aliases: [])],
                                            people: [], notes: [])
        #expect(results.isEmpty)
    }

    /// A meeting that has not been recorded exists only on the calendar, so
    /// search is the one way left to reach it now that the Meetings place is
    /// gone. It opens through `openMeeting`, which is why the result carries a
    /// `.meeting` selection rather than a recording.
    @Test func searchFindsACalendarMeetingThatWasNeverRecorded() {
        let meetings = [
            event("k-board", title: "Board review", at: 1_700_090_000),
            event("k-kickoff", title: "Kickoff with Ana", at: 1_700_003_000),
            event("k-other", title: "Dentist", at: 1_700_004_000)
        ]
        let results = WorkspaceSearch.group(query: "kickoff", recordings: [], projects: [],
                                            people: [], notes: [], meetings: meetings, now: now)
        #expect(results.meetings.map(\.title) == ["Kickoff with Ana"])
        #expect(results.meetings.first?.selection == .meeting("k-kickoff"))
        // The day travels with the result: recurring meetings share a title.
        #expect(results.meetings.first?.date == Date(timeIntervalSince1970: 1_700_003_000))
        #expect(results.total == 1)
    }

    @Test func searchSkipsCancelledMeetingsAndUsesTheProjectThePersonChose() {
        var cancelled = event("k-gone", title: "Kickoff cancelled", at: 1_700_001_000)
        cancelled.status = "cancelled"
        let live = event("k-live", title: "Kickoff", at: 1_700_002_000, project: "Calendar guess")
        let results = WorkspaceSearch.group(query: "kickoff", recordings: [], projects: [],
                                            people: [], notes: [], meetings: [cancelled, live],
                                            projectReference: { _ in "Chosen" }, now: now)
        #expect(results.meetings.map(\.id) == ["meeting-k-live"])
        #expect(results.meetings.first?.detail == "Chosen")
        // The calendar's own guess no longer matches once the person overrode it.
        let byOldProject = WorkspaceSearch.group(query: "guess", recordings: [], projects: [],
                                                 people: [], notes: [], meetings: [live],
                                                 projectReference: { _ in "Chosen" }, now: now)
        #expect(byOldProject.meetings.isEmpty)
    }

    @Test func meetingsMatchTheirProjectAndArriveNearestToNowFirst() {
        let meetings = [
            event("k-far", title: "Planning", at: 1_700_500_000, project: "Accurate"),
            event("k-near", title: "Standup", at: 1_700_001_000, project: "Accurate"),
            event("k-later", title: "Retro", at: 1_700_002_000, project: "Accurate")
        ]
        // The agenda can hold the same meeting twice; the list cannot.
        let results = WorkspaceSearch.group(query: "accurate", recordings: [], projects: [],
                                            people: [], notes: [],
                                            meetings: meetings + [meetings[1]], now: now)
        // Matched by project, nearest to now first, one row per meeting.
        #expect(results.meetings.map(\.id) == ["meeting-k-near", "meeting-k-later", "meeting-k-far"])
        #expect(results.meetings.map(\.title) == ["Standup", "Retro", "Planning"])
    }

    @Test func notesKeepTheFiftyTheVaultSearchReturns() {
        let notes = (0..<60).map { index in
            VaultDocument(path: "Meetings/kickoff-\(index).md", title: "Kickoff \(index)",
                          type: "meeting", project: "Accurate", eventId: nil,
                          contentHash: "h\(index)", modifiedAt: now, body: "body")
        }
        let recordings = (0..<15).map { row("Kickoff \($0)", days: $0) }
        let results = WorkspaceSearch.group(query: "kickoff", recordings: recordings, projects: [],
                                            people: [], notes: notes, now: now)
        #expect(results.notes.count == 50)
        // The short groups stay short: a sidebar list, not a second search.
        #expect(results.transcripts.count == 10)
    }

    // MARK: - Opening a meeting

    @Test func aMeetingOpensOnItsOwnDayAndAnUnknownOneGoesBackToToday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Santiago")!
        let today = Date()
        let elsewhere = Date(timeIntervalSince1970: 1_700_003_000)

        #expect(WorkspaceViewModel.agendaDay(showing: event("k", title: "Today", at: today.timeIntervalSince1970),
                                             calendar: calendar) == nil)
        #expect(WorkspaceViewModel.agendaDay(showing: event("k", title: "Another day", at: elsewhere.timeIntervalSince1970),
                                             calendar: calendar) == calendar.startOfDay(for: elsewhere))
        // Nothing found anywhere: the list goes back to today rather than
        // staying on whatever unrelated day it was showing.
        #expect(WorkspaceViewModel.agendaDay(showing: nil, calendar: calendar) == nil)
    }

    @Test func theTodayListKeepsTheMeetingThatWasAskedFor() {
        let onAgenda = event("k-live", title: "Weekly sync", at: 1_700_000_000)
        let fromDatabase = event("k-gone", title: "Old review", at: 1_699_000_000)

        #expect(WorkspaceViewModel.agendaEvents([onAgenda], including: fromDatabase)
            .map(\.dedupKey) == ["k-live", "k-gone"])
        // Already there: no second row for the same meeting.
        #expect(WorkspaceViewModel.agendaEvents([onAgenda], including: onAgenda)
            .map(\.dedupKey) == ["k-live"])
        #expect(WorkspaceViewModel.agendaEvents([onAgenda], including: nil)
            .map(\.dedupKey) == ["k-live"])
    }

    @Test func transcriptStatusLabelsAreBilingual() {
        PublicUICopy.$languageOverride.withValue("en") {
            #expect(TranscriptStatus.completed.displayLabel == "Ready")
            #expect(TranscriptStatus.failed.displayLabel == "Failed")
        }
        PublicUICopy.$languageOverride.withValue("es") {
            #expect(TranscriptStatus.completed.displayLabel == "Lista")
            #expect(TranscriptStatus.failed.displayLabel == "Falló")
        }
    }
}
