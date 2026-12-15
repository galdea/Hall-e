import Foundation
import Testing
@testable import HallE

@Suite("Team review")
struct TeamSuggestionsTests {
    private let ana = "ana@example.test"
    private let beto = "beto@example.test"
    private func meeting(_ id: String, title: String = "Estúdio Sur · revisión",
                         assigned: String? = nil, status: String = "confirmed") throws -> UnifiedEvent {
        func guest(_ email: String, _ response: String = "accepted", me: Bool = false) -> EventAttendee {
            EventAttendee(name: nil, email: email, responseStatus: response, isSelf: me, isOrganizer: false)
        }
        let guests = [guest(ana.uppercased()), guest(ana), guest(beto), guest("no@example.test", "declined"),
                      guest("me@example.test", me: true), guest("room@resource.calendar.google.com")]
        return UnifiedEvent(dedupKey: id, title: title, startTs: .distantPast, endTs: .distantPast,
                            isAllDay: false, status: status,
                            attendeesJSON: String(decoding: try JSONEncoder().encode(guests), as: UTF8.self),
                            winnerAccountEmail: "me@example.test", projectId: assigned, sourcesJSON: "[]")
    }
    private var mail: GmailProjectPeople.Evidence {
        .init(people: [ana, beto].map { .init(email: $0, name: $0) }, senders: [ana])
    }
    @Test func distinctMeetingsAndSenderRequired() throws {
        let one = try meeting("1")
        let events = try [one, one, meeting("2", title: "Estudio Sureste"), meeting("3", assigned: "other"),
                          meeting("4", status: "cancelled")]
        let rows = TeamSuggestion.suggestions(name: "Estudio Sur", aliases: "", projectID: nil,
                                              agenda: events, mail: mail, saved: [ana], excluded: [])
        #expect(rows.map(\.email) == [ana, beto])
        #expect(rows.allSatisfy { !$0.likely && $0.meetings == 1 })
        let more = TeamSuggestion.suggestions(name: "Estudio Sur", aliases: "", projectID: nil,
                                              agenda: events + [try meeting("5")], mail: mail, saved: [], excluded: [])
        #expect(more.filter(\.likely).map(\.email) == [ana])
        var choice = TeamChoice()
        choice.update(more)
        #expect(choice.selected == [ana])
        choice.choose(ana, false)
        choice.update(more)
        #expect(choice.selected.isEmpty)
        choice.choose(beto, true)
        choice.update(more)
        #expect(choice.selected == [beto])
        choice.update([])
        #expect(choice.selected.isEmpty)
    }
    @Test func alreadyAssignedAndExclusions() throws {
        let event = try meeting("1", title: "Planning", assigned: "sur")
        let rows = TeamSuggestion.suggestions(name: "Estudio Sur", aliases: "", projectID: "sur",
                                              agenda: [event], mail: mail, saved: [beto], excluded: [beto.uppercased()])
        #expect(rows.count == 1 && rows.first?.email == ana && rows.first?.meetings == 1)
    }
    @Test func hyphenatedProjectNamesAreSearchable() {
        #expect(GmailProjectPeople.searchQuery(name: "Imba-Context", aliases: "") == #"{subject:"Imba Context"}"#)
        #expect(GmailProjectPeople.searchQuery(name: "Imba-Context from:somebody", aliases: "") == nil)
    }
    @Test func metadataDistinguishesSenderAndCopy() async throws {
        let finder = GmailProjectPeople(fetch: { request in
            let json = request.url!.path.hasSuffix("/messages") ? #"{"messages":[{"id":"a"}]}"# :
                #"{"payload":{"headers":[{"name":"From","value":"Ana <ana@example.test>"},{"name":"Cc","value":"beto@example.test"}]}}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let result = try await finder.evidence(accessToken: "fixture", accountEmail: "me@example.test", name: "Estudio Sur", aliases: "")
        #expect(result == mail)
    }
    @Test func olderConsentOnlyCoversCreation() throws {
        let suite = "team-choice-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = SetupSuggestionPreferences(defaults: defaults)
        prefs.setGmail(ana, scope: "one")
        #expect(prefs.gmail(scope: "one", existingProject: true) == nil)
        prefs.setGmail(ana, scope: "one", includeExisting: true)
        #expect(prefs.gmail(scope: "one", existingProject: true) == ana)
        #expect(prefs.gmail(scope: "two", existingProject: true) == nil)
        prefs.setGmail(nil, scope: "one", includeExisting: true)
        #expect(prefs.gmail(scope: "one") == nil)
        #expect(prefs.gmail(scope: "one", existingProject: true) == nil)
    }

    @Test func contactSearchFiltersVisibleRowsWithoutClearingReviewedChoice() throws {
        let rows = try TeamSuggestion.suggestions(
            name: "Estudio Sur", aliases: "", projectID: nil,
            agenda: [meeting("1"), meeting("2")], mail: mail, saved: [], excluded: []
        )
        var choice = TeamChoice()
        choice.update(rows)
        choice.choose(beto, true)
        let filtered = TeamSuggestion.filter(rows, query: "ANA")
        #expect(filtered.map(\.email) == [ana])
        // Choice updates on the unfiltered list must keep reviewed selections across search typing.
        choice.update(rows)
        #expect(choice.selected == [ana, beto])
        #expect(TeamSuggestion.filter(rows, query: "nadie").isEmpty)
    }
}
