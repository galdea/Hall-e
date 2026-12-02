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
        #expect(!none.showsAccountCalendar)
        #expect(!none.showsProjectSyncStatus)
        #expect(!none.showsCalendarSyncHealth)

        let cloud = WorkspaceVisibility(hasCloudAccount: true)
        #expect(cloud.showsAccountCalendar)
        #expect(cloud.showsProjectSyncStatus)
        // A Hall-e account is not a calendar: calendar sync health stays away.
        #expect(!cloud.showsCalendarSyncHealth)

        let calendar = WorkspaceVisibility(hasCalendarAccount: true)
        #expect(calendar.showsCalendarSyncHealth)
        #expect(!calendar.showsAccountCalendar)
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

    @Test func needsReviewMeansUnfinishedOrUnfiled() {
        #expect(row("filed", project: "accurate", status: .completed).needsReview == false)
        #expect(row("unfiled", status: .completed, needsProject: true).needsReview)
        #expect(row("failed", project: "accurate", status: .failed).needsReview)
        #expect(row("pending", project: "accurate", status: .pending).needsReview)
        // "No project" decided on purpose is settled, not outstanding.
        #expect(row("deliberately unfiled", status: .completed, needsProject: false).needsReview == false)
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

    @Test func searchResultsCarryWhereToGo() {
        let recording = row("Kickoff", project: "accurate")
        let results = WorkspaceSearch.group(query: "kick", recordings: [recording],
                                            projects: [], people: [], notes: [])
        #expect(results.transcripts.first?.selection == .recording(recording.id))
    }

    @Test func anEmptyQueryReturnsNothing() {
        let results = WorkspaceSearch.group(query: "   ", recordings: [row("Kickoff")],
                                            projects: [Project(id: "a", name: "A", aliases: [])],
                                            people: [], notes: [])
        #expect(results.isEmpty)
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
