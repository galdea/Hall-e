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
