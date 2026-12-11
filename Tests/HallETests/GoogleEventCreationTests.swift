import Foundation
import Testing
import GRDB
@testable import HallE

@MainActor
@Suite("Google Calendar event creation")
struct GoogleEventCreationTests {
    private let account = "organizer@example.test"
    private let calendarID = "team/shared@example.test"

    private func draft() -> GoogleEventRequest {
        GoogleEventRequest(email: account, calendarID: calendarID, title: "  Team review  ",
            start: ISO8601DateFormatter().date(from: "2027-03-14T15:00:00Z")!,
            end: ISO8601DateFormatter().date(from: "2027-03-14T16:00:00Z")!,
            timeZoneID: "America/New_York", allDay: false, notes: "Agenda",
            guests: "one@example.test, TWO@example.test;One@example.test")
    }

    @Test func validationsAndOptInConsent() throws {
        var request = draft()
        let config = GoogleClientConfig(clientId: "fixture", clientSecret: "fixture",
            authURI: "https://example.test/auth", tokenURI: "https://example.test/token")
        func items(_ client: GoogleOAuthClient) -> [String: String] {
            let url = client.buildAuthURL(pkce: PKCE(), redirectURI: "http://127.0.0.1:1234")
            return Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") })
        }
        #expect(items(GoogleOAuthClient(config: config))["scope"] == GoogleOAuthClient.scope)
        var publicClient = config
        publicClient.clientSecret = ""
        #expect(GoogleOAuthClient(config: publicClient).tokenFields(["grant_type":"refresh_token"])["client_secret"] == nil)
        #expect(GoogleOAuthClient(config: config).tokenFields(["grant_type":"authorization_code"])["client_secret"] == "fixture")
        let scopes = GoogleOAuthClient.scope + " " + GoogleOAuthClient.writeScope
        #expect(!GoogleOAuthClient.hasReadAndWrite(GoogleOAuthClient.writeScope))
        let consent = items(GoogleOAuthClient(config: config, requestedScopes: scopes, loginHint: account))
        #expect(consent["scope"] == scopes && consent["login_hint"] == account)
        request.allDay = true
        let body = try #require(JSONSerialization.jsonObject(with: request.payload()) as? [String: Any])
        #expect(body["start"] as? [String: String] == ["date": "2027-03-14"])
        #expect(body["end"] as? [String: String] == ["date": "2027-03-15"])
        #expect(try request.guestAddresses() == ["one@example.test", "TWO@example.test"])
        request.guests = "a..b@example.test"
        #expect(throws: GoogleCreationError.self) { try request.validated() }
        request.guests = ""; request.allDay = false; request.end = request.start
        #expect(throws: GoogleCreationError.self) { try request.validated() }
    }

    @Test func lostReplyRecoveredAfterRestartWithOneGuestListAndScopedRefresh() async throws {
        final class Provider {
            var submitted: Data?
            var auth = [String]()
            var posts = 0
            func respond(_ req: URLRequest) throws -> (Data, URLResponse) {
                let url = req.url!
                auth.append(req.value(forHTTPHeaderField: "Authorization") ?? "")
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                if req.httpMethod == "POST" {
                    posts += 1; submitted = req.httpBody
                    #expect(url.absoluteString.hasSuffix("calendars/team%2Fshared%40example.test/events?sendUpdates=all"))
                    throw URLError(.networkConnectionLost)
                }
                if url.absoluteString.contains("/users/me/calendarList/") {
                    return (Data(#"{"id":"team/shared@example.test","accessRole":"writer"}"#.utf8), response)
                }
                return (try #require(submitted), response)
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("test.sqlite").path
        let db = try AppDatabase(path: path)
        let req = try draft().validated()
        let owner = ConnectedAccount(email: account, displayName: nil, colorHex: "#aaa", addedAt: Date(), needsReauth: false,
            grantedScopes: GoogleOAuthClient.scope + " " + GoogleOAuthClient.writeScope)
        try await db.dbQueue.write { db in
            try owner.insert(db)
            try CalendarSource(accountEmail: req.email, calendarId: req.calendarID, summary: "Team", isPrimary: false,
                               accessRole: "writer", isSelected: true).insert(db)
        }
        let google = Provider()
        let writer = GoogleEventWriter(token: { $0 }, invalidate: { _ in }, transport: google.respond)
        var refreshed = [String]()
        let service = GoogleEventSubmission(database: db.dbQueue, writer: writer, refresh: { _ in Issue.record("premature refresh") })
        await #expect(throws: URLError.self) { try await service.submit(req, retry: false) }
        let restored = try AppDatabase(path: path)
        let stored = try GoogleEventSubmission.pending(account, in: restored.dbQueue)
        let frozen = try #require(stored)
        #expect(try GoogleEventSubmission.pending("other@example.test", in: restored.dbQueue) == nil)
        let retry = GoogleEventSubmission(database: restored.dbQueue, writer: writer, refresh: { refreshed.append($0.email + "/" + $0.calendarID) })
        var changed = req; changed.guests = "wrong@example.test"
        let different = changed
        await #expect(throws: GoogleCreationError.self) { try await retry.submit(different, retry: true) }
        try await retry.submit(frozen, retry: true)
        #expect(refreshed == [account + "/" + calendarID])
        #expect(google.posts == 1 && Set(google.auth) == ["Bearer " + account])
        let captured = try #require(google.submitted)
        let body = try #require(JSONSerialization.jsonObject(with: captured) as? [String: Any])
        #expect(body["attendees"] as? [[String: String]] == [["email": "one@example.test"], ["email": "TWO@example.test"]])
        #expect(try GoogleEventSubmission.pending(account, in: restored.dbQueue) == nil)
        #expect(try await restored.dbQueue.read { try CalendarEvent.fetchAll($0).map(\.calendarId) } == [calendarID])
    }

    @Test func writableCalendarDiscoveryPreservesLocalChoicesPerAccount() throws {
        let database = try AppDatabase(inMemory: true)
        let other = "other@example.test"
        let added = Date()
        try database.dbQueue.write { db in
            for email in [account, other] {
                try ConnectedAccount(email: email, displayName: nil, colorHex: "#aaa",
                                     addedAt: added, needsReauth: false).insert(db)
            }
            func entry(_ id: String, _ name: String, primary: Bool = false) -> CalendarListEntry {
                CalendarListEntry(id: id, summary: name, summaryOverride: nil, primary: primary,
                                  accessRole: "writer", backgroundColor: nil, selected: true)
            }
            try CalendarSource.updateGoogleList([entry(account, "Primary", primary: true)],
                accountEmail: account, selectNewPrimary: true, in: db)
            try CalendarSource.updateGoogleList([entry(calendarID, "Other view", primary: true)],
                accountEmail: other, selectNewPrimary: true, in: db)

            try CalendarSource.updateGoogleList([entry(account, "Renamed", primary: true), entry(calendarID, "Shared")],
                accountEmail: account, selectNewPrimary: false, in: db)
            func source(_ email: String, _ id: String) throws -> CalendarSource? {
                try CalendarSource.fetchOne(db, key: ["accountEmail": email, "calendarId": id])
            }
            #expect(try source(account, account)?.summary == "Renamed")
            #expect(try source(account, account)?.isSelected == true)
            #expect(try source(account, calendarID)?.isSelected == false)
            #expect(try source(account, calendarID)?.accessRole == "writer")
            #expect(try source(other, calendarID)?.summary == "Other view")
            #expect(try source(other, calendarID)?.isSelected == true)
        }
    }

    @Test func anOldRefreshCannotRestoreReplacedGoogleCredentials() async throws {
        let key = KeychainStore.googleRefreshAccount(email: account)
        let backend = MemoryKeychainBackend(items: [key: "original-refresh"])
        let (started, begin) = AsyncStream<Void>.makeStream()
        let (replies, reply) = AsyncStream<Void>.makeStream()
        let store = TokenStore { _ in
            begin.yield(())
            for await _ in replies { break }
            return TokenResponse(accessToken: "old-access", expiresIn: 3600, refreshToken: "old-rotation",
                                 scope: nil, tokenType: nil)
        }
        try await KeychainStore.$backendOverride.withValue(backend) {
            let pending = Task { try await store.accessToken(for: account) }
            for await _ in started { break }
            try await KeychainStore.setAsync("new-refresh", account: key)
            await store.seed(email: account, accessToken: "new-access", expiresIn: 3600)
            reply.yield(())
            await #expect(throws: CancellationError.self) { try await pending.value }
            #expect(try await store.accessToken(for: account) == "new-access")
            #expect(backend.snapshot()[key] == "new-refresh")
        }
        begin.finish()
        reply.finish()
    }

    @Test func revokedAclAndConflictWithDifferentMarker() async throws {
        let request = draft()
        func reply(_ req: URLRequest, _ code: Int, _ body: String) -> (Data, URLResponse) {
            (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
        let denied = GoogleEventWriter(token: { $0 }, invalidate: { _ in }) { req in
            #expect(req.httpMethod == "GET")
            return reply(req, 200, #"{"id":"team/shared@example.test","accessRole":"reader"}"#)
        }
        await #expect(throws: GoogleCreationError.self) { try await denied.create(request, retry: false) }
        let conflict = GoogleEventWriter(token: { $0 }, invalidate: { _ in }) { req in
            if req.url!.absoluteString.contains("/calendarList/") {
                return reply(req, 200, #"{"id":"team/shared@example.test","accessRole":"owner"}"#)
            }
            if req.httpMethod == "POST" { return reply(req, 409, "{}") }
            return reply(req, 200, #"{"id":"\#(request.eventID)","extendedProperties":{"private":{"halleRequest":"other"}}}"#)
        }
        await #expect(throws: GoogleCreationError.self) { try await conflict.create(request, retry: false) }
    }
}

@MainActor
@Suite("Owner-wide booking safety")
struct OwnerBookingTests {
    @Test func cancellationWithoutMarkerRequiresAnExactLookupOfACommittedEventAndAFreshTimestamp() throws {
        var ref = GoogleBookingReference(account: "owner@example.test", calendarId: "selected", eventId: "abc12",
                                         marker: "expected", updatedAt: "2027-01-01T09:00:00Z", status: "confirmed")
        func event(id: String = "abc12", status: String = "cancelled", marker: String? = nil,
                   updated: String? = "2027-01-01T10:00:00Z") throws -> GEvent {
            var value: [String: Any] = ["id": id, "status": status]
            value["updated"] = updated
            if let marker { value["extendedProperties"] = ["private": ["halleRequest": marker]] }
            return try JSONDecoder().decode(GEvent.self, from: JSONSerialization.data(withJSONObject: value))
        }
        #expect(try ref.accepts(event(), exactLookupOfCommittedEvent: true))
        #expect(try !ref.accepts(event(), exactLookupOfCommittedEvent: false))
        #expect(try !ref.accepts(event(id: "other"), exactLookupOfCommittedEvent: true))
        #expect(try !ref.accepts(event(marker: "wrong"), exactLookupOfCommittedEvent: true))
        #expect(try !ref.accepts(event(status: "confirmed"), exactLookupOfCommittedEvent: true))
        #expect(try !ref.accepts(event(updated: nil), exactLookupOfCommittedEvent: true))
        #expect(try !ref.accepts(event(updated: "2026-01-01T08:00:00Z"), exactLookupOfCommittedEvent: true))
        #expect(try ref.accepts(event(marker: "EXPECTED"), exactLookupOfCommittedEvent: false))
        #expect(try ref.accepts(event(updated: ref.updatedAt), exactLookupOfCommittedEvent: true))
        ref.status = "cancelled"
        #expect(try !ref.accepts(event(updated: ref.updatedAt), exactLookupOfCommittedEvent: true))
        #expect(try !ref.accepts(event(), exactLookupOfCommittedEvent: true))
        ref.status = "confirmed"
        ref.updatedAt = nil
        #expect(try !ref.accepts(event(), exactLookupOfCommittedEvent: true))
        #expect(try ref.accepts(event(marker: "expected"), exactLookupOfCommittedEvent: true))
    }

    @Test func mirrorMatchesProviderAccountCalendarAndEventInsteadOfPrivateUUID() throws {
        var meeting = AccountMeeting.draft(title: "Fixture")
        meeting.googleBooking = GoogleBookingReference(account: "a@example.test", calendarId: "work", eventId: "androidgeneratedid", marker: UUID().uuidString)
        var event = UnifiedEvent(dedupKey: "fixture", title: "Fixture", startTs: .now, endTs: .now, isAllDay: false, status: "confirmed",
                                 winnerAccountEmail: "a@example.test", sourcesJSON: "[]")
        func rows(_ email: String, _ cal: String) throws -> [AccountMeeting] {
            let source = EventSource(accountEmail: email, calendarId: cal, eventId: "androidgeneratedid")
            event.sourcesJSON = String(decoding: try JSONEncoder().encode([source]), as: UTF8.self)
            return AccountMeeting.forSchedule([meeting], alongside: [event])
        }
        #expect(try rows("a@example.test","work").isEmpty)
        #expect(try rows("b@example.test","work").count == 1)
        #expect(try rows("a@example.test","private").count == 1)
    }

    @Test func phoneRecordingsShowOnTheCalendarButMacArchivesDoNot() {
        var phone = AccountMeeting.draft(title: "Phone recording")
        phone.kind = "capture"
        phone.recordings = [.init(id: "p", status: "completed", transcript: nil, source: "local-import", transcriptAvailable: true, transcriptBytes: 10)]
        var mac = AccountMeeting.draft(title: "Mac recording")
        mac.kind = "capture"
        mac.recordings = [.init(id: "m", status: "completed", transcript: nil, source: "mac-archive", transcriptAvailable: true, transcriptBytes: 10)]
        var deleted = phone
        deleted.id = "deleted-capture"
        deleted.deleted = true
        let rows = AccountMeeting.forSchedule([phone, mac, deleted], alongside: [])
        #expect(rows.map(\.title) == ["Phone recording"])
        #expect(rows.first?.isCapture == true)
    }

    @Test func primaryAndSecondaryAvailabilityMustBothSucceed() throws {
        let from = try #require(AccountMeeting.date("2027-06-01T11:00:00Z"))
        let to = from.addingTimeInterval(3600)
        let previous = GoogleBusyResponse.CalendarResult.Range(start: "2027-06-01T10:00:00Z", end: "2027-06-01T11:00:00Z")
        let next = GoogleBusyResponse.CalendarResult.Range(start: "2027-06-01T12:00:00Z", end: "2027-06-01T13:00:00Z")
        let ok = GoogleBusyResponse.CalendarResult(errors: nil, busy: [previous, next])
        try GoogleBusyResponse(calendars: ["a":ok, "b":ok]).confirm(["a","b"], start: from, end: to)
        #expect(throws: GoogleCreationError.self) { try GoogleBusyResponse(calendars: ["a":ok]).confirm(["a","b"], start: from, end: to) }
        let conflict = GoogleBusyResponse.CalendarResult(errors: nil, busy: [.init(start: "2027-06-01T11:59:00Z", end: "2027-06-01T13:00:00Z")])
        #expect(throws: AccountAgendaError.self) { try GoogleBusyResponse(calendars: ["a":ok, "b":conflict]).confirm(["a","b"], start: from, end: to) }
        // A busy first calendar must not hide that another linked calendar could not be checked.
        #expect(throws: GoogleCreationError.self) { try GoogleBusyResponse(calendars: ["a":conflict]).confirm(["a","b"], start: from, end: to) }
    }

    @Test func journalRejectsWrongOwnerAndStaleDiscardAndKeepsUncertainInsert() async throws {
        let db = try AppDatabase(path: ":memory:")
        let draft = try GoogleEventRequest(email: "one@example.test", calendarID: "work", title: "Fixture",
            start: Date(timeIntervalSince1970: 1_800_000_000), end: Date(timeIntervalSince1970: 1_800_001_000),
            timeZoneID: "UTC", allDay: false, notes: "", guests: "", ownerPartition: "owner-A").validated()
        try await db.dbQueue.write {
            try ConnectedAccount(email: draft.email, colorHex: "#aaa", addedAt: .now, needsReauth: false,
                grantedScopes: GoogleOAuthClient.scope + " " + GoogleOAuthClient.writeScope, ownerPartition: "owner-A").insert($0)
        }
        var signedIn = false
        var reserveState = "reserved"
        var offline = true
        var transitions: [String] = []
        let booking = CalendarBookingActions(checkIdentity: { _ in
            guard signedIn else { throw AccountAgendaError.session }
        }, transition: { _, action, _ in
            transitions.append(action)
            if offline { throw URLError(.notConnectedToInternet) }
            return action == "cancel" ? "cancelled" : reserveState
        }, availability: { _ in })
        var posts = 0
        let writer = GoogleEventWriter(token: { _ in "fake" }, invalidate: { _ in }, transport: { req in
            if req.httpMethod == "POST" { posts += 1; throw URLError(.timedOut) }
            let url = try #require(req.url)
            let target = url.path.contains("calendarList")
            let status = HTTPURLResponse(url: url, statusCode: target ? 200 : 404, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"id":"work","accessRole":"owner"}"#.utf8), status)
        })
        let service = GoogleEventSubmission(database: db.dbQueue, writer: writer, booking: booking, refresh: { _ in })
        await #expect(throws: AccountAgendaError.self) { try await service.submit(draft, retry: false) }
        #expect(try GoogleEventSubmission.pending(draft.email, in: db.dbQueue) == nil && transitions.isEmpty)
        signedIn = true
        await #expect(throws: URLError.self) { try await service.submit(draft, retry: false) }
        var stale = draft
        stale.id = UUID()
        let other = stale
        await #expect(throws: GoogleCreationError.self) { try await service.discard(other) }
        #expect(transitions == ["reserve"])
        offline = false
        await #expect(throws: URLError.self) { try await service.submit(draft, retry: true) }
        reserveState = "cancelled"
        await #expect(throws: GoogleCreationError.self) { try await service.submit(draft, retry: true) }
        #expect(try GoogleEventSubmission.pending(draft.email, in: db.dbQueue) == draft)
        #expect(posts == 1)
    }

    @Test func failedExternalCheckCancelsOnlyDefiniteReservationAndLostCommitNeverRepeatsInsert() async throws {
        let db = try AppDatabase(path: ":memory:")
        let request = GoogleEventRequest(email: "one@example.test", calendarID: "shared", title: "Fixture",
            start: Date(timeIntervalSince1970: 1_800_000_000), end: Date(timeIntervalSince1970: 1_800_001_000),
            timeZoneID: "UTC", allDay: false, notes: "", guests: "guest@example.test", ownerPartition: "owner-A")
        try await db.dbQueue.write {
            try ConnectedAccount(email: request.email, colorHex: "#aaa", addedAt: .now, needsReauth: false,
                grantedScopes: GoogleOAuthClient.scope + " " + GoogleOAuthClient.writeScope, ownerPartition: "owner-A").insert($0)
        }
        var blocked = true, commitLost = true
        var transitions: [String] = [], submissions = 0
        var receipt: Data?
        let booking = CalendarBookingActions(checkIdentity: { #expect($0.ownerPartition == "owner-A") },
            transition: { _, action, _ in
                transitions.append(action)
                if action == "commit" && commitLost { commitLost = false; throw URLError(.timedOut) }
                return ["reserve":"reserved","commit":"committed","cancel":"cancelled"][action]!
            }, availability: { _ in if blocked { throw AccountAgendaError.response(409, "schedule_conflict") } })
        let writer = GoogleEventWriter(token: { _ in "fake" }, invalidate: { _ in }, transport: { req in
            let url = req.url!
            let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if req.httpMethod == "POST" {
                submissions += 1
                receipt = req.httpBody
                return (try #require(receipt), ok)
            }
            if url.path.contains("calendarList") { return (Data(#"{"id":"shared","accessRole":"owner"}"#.utf8), ok) }
            return (try #require(receipt), ok)
        })
        let service = GoogleEventSubmission(database: db.dbQueue, writer: writer, booking: booking, refresh: { _ in })
        await #expect(throws: AccountAgendaError.self) { try await service.submit(request, retry: false) }
        #expect(transitions == ["reserve", "cancel"] && submissions == 0)
        #expect(try GoogleEventSubmission.pending(request.email, in: db.dbQueue) == nil)
        blocked = false
        var changed = request
        changed.id = UUID()
        let next = changed
        await #expect(throws: URLError.self) { try await service.submit(next, retry: false) }
        let saved = try #require(try GoogleEventSubmission.pending(next.email, in: db.dbQueue))
        await #expect(throws: GoogleCreationError.self) { try await service.discard(saved) }
        try await service.submit(saved, retry: true)
        #expect(submissions == 1 && transitions == ["reserve","cancel","reserve","commit","reserve","commit"])
    }
}
