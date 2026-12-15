import Foundation
import GRDB
import Testing
@testable import HallE

private final class CalendarFixtureHTTP: URLProtocol {
    static var reply: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "calendar.example.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.reply!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": request.url?.lastPathComponent == "transcript" ? "text/plain" : "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

/// A raw body, for the one route that does not send JSON: a photo's bytes.
private func requestRawBody(_ request: URLRequest) throws -> Data {
    if let direct = request.httpBody { return direct }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let read = stream.read(&chunk, maxLength: chunk.count)
        if read <= 0 { break }
        buffer.append(chunk, count: read)
    }
    return buffer
}

private func requestJSON(_ request: URLRequest) throws -> [String: Any] {
    let data: Data
    if let direct = request.httpBody { data = direct }
    else if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&chunk, maxLength: chunk.count)
            if read <= 0 { break }
            buffer.append(chunk, count: read)
        }
        data = buffer
    } else { return [:] }
    return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

/// Stands in for `ASWebAuthenticationSession`. Nothing opens; the test decides
/// when the session ends and with what, so the callback rule can be exercised
/// without a browser.
@MainActor private final class FakeWebAuth: AccountWebAuthenticating {
    private(set) var opened: [URL] = []
    private(set) var cancels = 0
    var startSucceeds = true
    private var finish: (@MainActor (URL?) -> Void)?

    func start(url: URL, callbackScheme: String, completion: @escaping @MainActor (URL?) -> Void) -> Bool {
        #expect(callbackScheme == "halle-auth")
        guard startSucceeds else { return false }
        opened.append(url)
        finish = completion
        return true
    }

    func cancel() {
        cancels += 1
        // The real session calls its completion handler when cancelled.
        let pending = finish
        finish = nil
        pending?(nil)
    }

    /// Delivers the callback the browser would have produced.
    func deliver(_ url: URL?) {
        let pending = finish
        finish = nil
        pending?(url)
    }
}

/// A signed-in model backed by the URLProtocol fake; nothing reaches the network or the Keychain.
@MainActor private struct SignedInFixture {
    let model: AccountAgendaModel
    let root: URL
    let suite: String
    let prefs: UserDefaults
    let vault: () -> String?
    let origin: URL

    static func make(receiveTranscripts: Bool = false, openURL: @escaping (URL) -> Bool = { _ in true },
                     webAuth: AccountWebAuthenticating? = nil) throws -> SignedInFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "test.halle.account.fixture." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CalendarFixtureHTTP.self]
        final class Box { var value: String? }
        let box = Box()
        let model = AccountAgendaModel(preferences: prefs, cacheRoot: { root },
                                       photoCacheDirectory: { root.appendingPathComponent("PhotoCache", isDirectory: true) },
                                       loadVault: { box.value },
                                       saveVault: { box.value = $0 }, transport: URLSession(configuration: config),
                                       openURL: openURL, webAuth: webAuth, packagedOrigin: nil,
                                       transcriptLibrary: receiveTranscripts ? .init(root: root.appendingPathComponent("Library")) : nil)
        let origin = try AccountAPI.origin("https://calendar.example.invalid")
        model.endpoint = origin.absoluteString
        return .init(model: model, root: root, suite: suite, prefs: prefs, vault: { box.value }, origin: origin)
    }

    func signIn() async {
        model.email = "a@example.invalid"
        await model.run { try await model.startEmail() }
        model.code = "12345678"
        await model.run { try await model.finishEmail() }
    }

    func revocationCount() throws -> Int {
        guard let stored = vault() else { return 0 }
        let object = try JSONSerialization.jsonObject(with: Data(stored.utf8)) as? [String: Any]
        return (object?["revocations"] as? [Any])?.count ?? 0
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: root)
        prefs.removePersistentDomain(forName: suite)
        CalendarFixtureHTTP.reply = nil
    }
}

@Suite("Private account agenda", .serialized)
struct AccountAgendaTests {
    @Test @MainActor func advertisedSignInMethodsArePublicAndOnlyLegacyNotFoundFallsBack() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        var status = 200
        var google = false
        var email = true
        var reads = 0
        CalendarFixtureHTTP.reply = { request in
            #expect(request.httpMethod == "GET" && request.url?.path == "/account/v1/auth/methods")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            reads += 1
            guard status == 200 else { return (status, Data(#"{"error":"unavailable"}"#.utf8)) }
            return (200, try JSONSerialization.data(withJSONObject: ["google":google, "email":email]))
        }
        let endpoint = fixture.model.endpoint
        #expect(try await fixture.model.signInMethods(endpoint: endpoint) == .init(google: false, email: true))
        google = true; email = false
        #expect(try await fixture.model.signInMethods(endpoint: endpoint) == .init(google: true, email: false))
        google = false
        #expect(try await fixture.model.signInMethods(endpoint: endpoint) == .init(google: false, email: false))
        status = 404
        #expect(try await fixture.model.signInMethods(endpoint: endpoint) == .init(google: true, email: true))
        status = 503
        await #expect(throws: AccountAgendaError.self) { try await fixture.model.signInMethods(endpoint: endpoint) }
        #expect(reads == 5)
    }

    @Test @MainActor func foregroundPollReadsOnlyTheOwnerVersionAppliesPhoneEditsAndBacksOffOffline() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let creds = AccountCredentials(userId: "foreground-owner", token: "synthetic-token", expiresAt: 9_999_999_999_999)
        var version = String(repeating: "a", count: 32)
        var phone = AccountMeeting.draft(title: "Before edit")
        var requests: [URLRequest] = []
        var offline = false
        CalendarFixtureHTTP.reply = { req in
            let url = try #require(req.url)
            if url.path.hasSuffix("auth/email/start") { return (200, Data(#"{"challengeId":"test"}"#.utf8)) }
            if url.path.hasSuffix("auth/email/verify") { return (200, try JSONEncoder().encode(creds)) }
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
            requests.append(req)
            if url.path.hasSuffix("auth/session") { return (200, Data(#"{"features":{"lazyTranscripts":true}}"#.utf8)) }
            guard url.path.hasSuffix("/meetings") else { return (404, Data()) }
            if offline { throw URLError(.notConnectedToInternet) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            if query?.first(where: { $0.name == "since" })?.value == version {
                return (200, try JSONSerialization.data(withJSONObject: ["unchanged": true, "version": version]))
            }
            struct Page: Encodable { let version: String; let meetings: [AccountMeeting] }
            return (200, try JSONEncoder().encode(Page(version: version, meetings: [phone])))
        }
        await fixture.signIn()
        #expect(fixture.model.cache.visible.first?.title == "Before edit")
        requests.removeAll()
        let now = Date()
        await fixture.model.automaticRefresh(maintenance: false, foreground: false, now: now)
        #expect(requests.isEmpty)
        await fixture.model.automaticRefresh(maintenance: false, foreground: true, now: now)
        #expect(requests.count == 1 && requests.first?.url?.query?.contains("since=" + version) == true)
        #expect(requests.first?.url?.query?.contains("transcripts=lazy") == true)
        phone.title = "Phone edit"; version = String(repeating: "b", count: 32)
        await fixture.model.automaticRefresh(maintenance: false, foreground: true, now: now.addingTimeInterval(5))
        #expect(requests.count == 2 && fixture.model.cache.visible.first?.title == "Phone edit")
        offline = true
        await fixture.model.automaticRefresh(maintenance: false, foreground: true, now: now.addingTimeInterval(10))
        await fixture.model.automaticRefresh(maintenance: true, foreground: false, now: now.addingTimeInterval(20))
        #expect(requests.count == 3 && fixture.model.cache.visible.first?.title == "Phone edit")
        offline = false
        await fixture.model.automaticRefresh(maintenance: false, foreground: true, now: now.addingTimeInterval(30))
        #expect(requests.count == 4 && requests.last?.url?.query?.contains("since=" + version) == true)
    }

    @Test @MainActor func durableLibraryDeliveryRetriesOnlyTheReceiptAfterLocalRemoval() async throws {
        let fixture = try SignedInFixture.make(receiveTranscripts: true)
        defer { fixture.tearDown() }
        let library = fixture.root.appendingPathComponent("Library")
        let transcript = "[0:00:01.000–0:00:03.000 · S1] Review this button."
        let digest = String(repeating: "a", count: 64)
        let cloud = AccountRecording(id: UUID().uuidString.lowercased(), status: "completed", transcript: nil,
                                     provider: "speechmatics", audioSha256: digest,
                                     transcriptAvailable: true, transcriptBytes: transcript.utf8.count)
        let copy = AccountRecording(id: UUID().uuidString, status: "completed", transcript: "Already from Mac",
                                    source: "local-import", audioSha256: digest)
        let review = AccountRecording(id: UUID().uuidString, status: "review", transcript: "Requires review", audioSha256: digest)
        var meeting = AccountMeeting.draft(title: "Design")
        meeting.revision = 1
        meeting.recordings = [cloud, copy, review]
        let expected = "meetings/\(meeting.id)/recordings/\(cloud.id)"
        let key = TranscriptDeliveryKey(meetingId: meeting.id, recordingId: cloud.id)
        var gets = 0, receipts = 0, reviewReceipts = 0, unexpected = 0
        let credentials = AccountCredentials(userId: "synthetic", token: "synthetic-token", expiresAt: 9_999_999_999_999)
        CalendarFixtureHTTP.reply = { request in
            let path = request.url!.path
            if path.hasSuffix("auth/email/start") { return (200, Data(#"{"challengeId":"test"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token" else { return (401, Data()) }
            if path.hasSuffix("auth/session") { return (200, Data(#"{"features":{"lazyTranscripts":true,"audioDelivery":true}}"#.utf8)) }
            if path.hasSuffix("/meetings") {
                struct Page: Encodable { let meetings: [AccountMeeting] }
                return (200, try JSONEncoder().encode(Page(meetings: [meeting])))
            }
            if path.hasSuffix(expected + "/transcript") { gets += 1; return (200, Data(transcript.utf8)) }
            if path.hasSuffix(expected + "/delivered"), request.httpMethod == "POST" {
                receipts += 1
                if receipts == 1 {
                    let saved = try #require(RecordingStore.sessions(in: library).first)
                    let stored = try #require(TranscriptStore.load(saved, in: library))
                    #expect(stored.segments.first?.speaker == 0)
                    #expect(stored.plainText == "Review this button.")
                    #expect(stored.sessionID == saved.id && saved.isTextOnly)
                    #expect(saved.accountImport?.accountPartition == AccountCalendarCache.partition(fixture.origin, credentials.userId))
                    return (503, Data())
                }
                return (200, try JSONSerialization.data(withJSONObject: ["id": cloud.id, "meetingId": meeting.id, "deliveredAt": 123]))
            }
            if path.hasSuffix("/recordings/\(review.id)/delivered"), request.httpMethod == "POST" {
                let saved = try #require(RecordingStore.sessions(in: library).first { $0.accountImport?.recordingID == review.id })
                #expect(TranscriptStore.load(saved, in: library)?.plainText == review.transcript)
                reviewReceipts += 1
                return (200, try JSONSerialization.data(withJSONObject: ["id": review.id, "meetingId": meeting.id, "deliveredAt": 124]))
            }
            unexpected += 1
            return (404, Data())
        }
        await fixture.signIn()
        #expect(gets == 1 && receipts == 1 && reviewReceipts == 0 && unexpected == 0)
        #expect(fixture.model.cache.pendingDeliveries == [key])
        let account = try #require(fixture.model.account)
        let persisted = try AccountCalendarCache.load(from: AccountCalendarCache.file(in: fixture.root, origin: account.origin,
                                                                                     userId: account.credentials.userId))
        #expect(persisted.pendingDeliveries == [key])
        let saved = try #require(RecordingStore.sessions(in: library).first)
        try RecordingStore.deleteSessionFolder(relativePath: try #require(saved.folderPath), recordingsDirectory: library)
        await fixture.model.run { try await fixture.model.synchronize() }
        #expect(receipts == 2 && gets == 1 && unexpected == 0)
        #expect(RecordingStore.sessions(in: library).isEmpty)
        #expect(fixture.model.cache.pendingDeliveries?.isEmpty == true)
        #expect(reviewReceipts == 0)
        await fixture.model.run {
            try await fixture.model.importReviewedTranscript(meetingId: meeting.id, recordingId: review.id, from: account)
        }
        #expect(reviewReceipts == 1 && unexpected == 0)
        #expect(RecordingStore.sessions(in: library).map { $0.accountImport?.recordingID } == [review.id])
    }

    @Test func deliveryPersistsProjectAndRejectsIncompleteTextBeforeAcknowledgement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try AppDatabase(inMemory: true)
        let importer = AccountTranscriptLibrary(root: root, database: { database })
        let text = "[0:00:02.000–0:00:04.000 · S2] A change"
        var meeting = AccountMeeting.draft(title: "Design Review")
        var rec = AccountRecording(id: UUID().uuidString, status: "completed", transcript: text,
                                   provider: "deepgram", audioSha256: String(repeating: "b", count: 64), transcriptBytes: text.utf8.count + 1)
        await #expect(throws: AccountAgendaError.self) {
            try await importer.receive(text, meeting: meeting, recording: rec, partition: "first",
                                       projectName: "Example Project", projectSlug: "example-project", occurrence: nil)
        }
        #expect(RecordingStore.sessions(in: root).isEmpty)
        rec.transcriptBytes = text.utf8.count
        for partition in ["first", "first", "second"] {
            try await importer.receive(text, meeting: meeting, recording: rec, partition: partition,
                                       projectName: "Example Project", projectSlug: "example-project", occurrence: nil)
        }
        let saved = RecordingStore.sessions(in: root)
        #expect(saved.count == 2)
        #expect(Set(saved.compactMap { $0.accountImport?.accountPartition }) == ["first", "second"])
        #expect(saved.allSatisfy { $0.folderPath?.hasPrefix("Example Project/") == true && $0.eventSnapshot?.projectId == "example-project" })
        #expect(TranscriptStore.load(try #require(saved.first), in: root)?.segments.first?.speaker == 2)
        let imported = try #require(saved.first { $0.accountImport?.accountPartition == "first" })
        meeting.recordings = [rec]
        let remoteProject = AccountProject(id: UUID().uuidString, name: "Moved Project")
        meeting.project = remoteProject
        let revised = try await importer.reconcileProjects(meetings: [meeting], partition: "first", localSlugs: [remoteProject.id: "moved-project"])
        #expect(revised)
        let assignment = try await database.dbQueue.read { try EventProjectAssignment.fetchOne($0, key: imported.eventDedupKey) }
        #expect(assignment?.projectId == "moved-project")
        let unresolved = try await importer.reconcileProjects(meetings: [meeting], partition: "first", localSlugs: [:])
        #expect(!unresolved)
        let waiting = try await database.dbQueue.read { try EventProjectAssignment.fetchOne($0, key: imported.eventDedupKey) }
        #expect(waiting?.projectId == "moved-project")
        var kept = try #require(RecordingStore.sessions(in: root).first { $0.id == imported.id })
        #expect(kept.eventSnapshot?.projectId == "moved-project" && kept.folderPath == imported.folderPath)
        #expect(RecordingStore.sessions(in: root).first { $0.accountImport?.accountPartition == "second" }?.eventSnapshot?.projectId == "example-project")
        kept.accountImport?.deletedOnAccountAt = .now
        try kept.persist(in: root)
        let key = TranscriptDeliveryKey(meetingId: meeting.id, recordingId: rec.id)
        #expect(await importer.keptKeys(partition: "first") == [key])
        #expect(await importer.keptKeys(partition: "second").isEmpty)
        let deliver = try await importer.receive(text, meeting: meeting, recording: rec, partition: "first",
                                                 projectName: "Example Project", projectSlug: "example-project", occurrence: nil)
        #expect(!deliver)
    }

    @Test func verifiedArchivedOccurrencesAreOfferedOnce() throws {
        let start = Date(timeIntervalSince1970: 1000)
        func recorded(_ id: String) -> RecordingSession {
            let event = UnifiedEvent(dedupKey: id, title: "Past review", startTs: start, endTs: start.addingTimeInterval(120),
                                     isAllDay: false, status: "confirmed", winnerAccountEmail: "host@example.invalid", sourcesJSON: "[]")
            var session = RecordingSession(event: event, notePath: nil)
            session.state = .completed
            return session
        }
        let current = recorded("current"), historical = recorded("earlier")
        var cancelled = try #require(current.eventSnapshot)
        cancelled.status = "cancelled"
        var missing = recorded("missing")
        missing.eventSnapshot = nil
        var mismatch = recorded("mismatch")
        mismatch.eventSnapshot = current.eventSnapshot
        var unfinished = recorded("unfinished")
        unfinished.state = .recording
        var newRetry = recorded("earlier")
        newRetry.startedAt = historical.startedAt.addingTimeInterval(1)
        newRetry.eventSnapshot?.title = "Retry in progress"
        newRetry.state = .recording
        var retryWithoutSnapshot = recorded("earlier")
        retryWithoutSnapshot.startedAt = newRetry.startedAt.addingTimeInterval(1)
        retryWithoutSnapshot.eventSnapshot = nil

        let original = recorded("cancelled-after-recording")
        var changed = recorded("cancelled-after-recording")
        changed.startedAt = original.startedAt.addingTimeInterval(1)
        changed.eventSnapshot?.status = "cancelled"
        changed.state = .recording
        let sessions = [current, historical, missing, mismatch, unfinished, newRetry, retryWithoutSnapshot, original, changed]
        let recordingIndex = RecordingStore.EventIndex(sessions)
        #expect(recordingIndex.latest["earlier"]?.id == retryWithoutSnapshot.id)
        #expect(recordingIndex.withSnapshot["earlier"]?.id == newRetry.id)
        #expect(recordingIndex.finishedWithSnapshot["earlier"]?.id == historical.id)
        let offered = AccountMeeting.recordedOccurrences(outside: [cancelled], recordings: recordingIndex.finishedWithSnapshot)
        #expect(offered.map(\.id) == ["earlier"])
        #expect(offered.first?.title == historical.eventSnapshot?.title)
    }

    @Test func copyConfirmedLocalProjectOnlyWhenSelected() throws {
        let origin = try AccountAPI.origin("https://calendar.example.invalid")
        func account(_ id: String) -> AccountConnection {
            .init(origin: origin, credentials: .init(userId: id, token: "test", expiresAt: 4_102_444_800_000))
        }
        let owner = account("A")
        let now = Date(timeIntervalSince1970: 1_000)
        let local = Project(id: "synthetic-local", name: "Prototype", aliases: [.init("Former name", .projectName)])
        let event = UnifiedEvent(dedupKey: "occurrence", title: "Design review", startTs: now, endTs: now.addingTimeInterval(60),
                                 isAllDay: false, status: "confirmed", iCalUID: "series", winnerAccountEmail: "host@example.invalid",
                                 projectId: "Inferred label", sourcesJSON: "[]")
        var decisions = LocalProjectDecisions()
        func candidate(_ who: AccountConnection, projects: [Project] = [local], existing: [AccountProject] = []) -> AccountProject? {
            AccountProject.confirmedCopy(for: event, decisions: decisions, projects: projects, account: who, existing: existing)
        }
        #expect(candidate(owner) == nil)
        decisions.recurring = [.init(seriesId: "series", effectiveFrom: now, projectId: local.id, updatedAt: now)]
        let project = try #require(candidate(owner))
        #expect(project.name == local.name && UUID(uuidString: project.id) != nil)
        #expect(candidate(account("B"))?.id != project.id)
        var renamed = local
        renamed.name = "Renamed prototype"
        #expect(candidate(owner, projects: [renamed])?.id == project.id)
        #expect(candidate(owner, projects: [renamed], existing: [project]) == project)
        decisions.occurrences[event.id] = .init(dedupKey: event.id, projectId: nil, updatedAt: now)
        #expect(candidate(owner) == nil)
        decisions.occurrences[event.id]?.projectId = "Former name"
        #expect(candidate(owner) == project)
        var archived = local
        archived.isArchived = true
        #expect(candidate(owner, projects: [archived]) == nil)
        let other = Project(id: "other", name: "Former name", aliases: [])
        #expect(candidate(owner, projects: [local, other]) == nil)

        var cache = AccountCalendarCache()
        #expect(try cache.importOccurrence(event, project: nil, into: owner))
        let first = try #require(cache.pending.first)
        #expect(first.body["project"] == nil)
        #expect(throws: AccountAgendaError.self) { try cache.importOccurrence(event, project: project, into: owner) }
        #expect(cache.pending.first?.mutationId == first.mutationId)
        var fromPhone = first.meeting
        fromPhone.title = "Updated on the phone"
        fromPhone.revision = 2
        cache.acknowledge(first, result: fromPhone)
        #expect(try cache.importOccurrence(event, project: project, into: owner))
        let withProject = try #require(cache.pending.first)
        #expect(withProject.meeting.id == first.meeting.id && withProject.meeting.title == fromPhone.title)
        #expect(withProject.body["project"] as? [String: String] == ["id": project.id, "name": project.name])
        var remote = withProject.meeting
        remote.revision = 3
        cache.acknowledge(withProject, result: remote)
        #expect(try !cache.importOccurrence(event, project: project, into: owner))
        cache.meetings[0].project = .init(id: UUID().uuidString, name: "Separate mobile choice")
        #expect(try !cache.importOccurrence(event, project: project, into: owner))
        cache.meetings[0].project = nil
        cache.meetings[0].deleted = true
        #expect(try !cache.importOccurrence(event, project: project, into: owner))
        #expect(cache.pending.isEmpty)
    }

    @Test func privateProjectIntentsPreserveOfflineAndLegacyEdits() throws {
        var cache = AccountCalendarCache()
        let project = AccountProject(id: UUID().uuidString.lowercased(), name: "Synthetic project")
        var meeting = AccountMeeting.draft(title: "Synthetic design review")
        meeting.project = project
        try cache.enqueue(meeting)
        var op = try #require(cache.pending.first)
        #expect((op.body["project"] as? [String: String])?["id"] == project.id)
        meeting.revision = 1
        cache.acknowledge(op, result: meeting)
        meeting.title = "Revised time"
        try cache.enqueue(meeting)
        op = try #require(cache.pending.first)
        #expect(op.body["project"] == nil)
        meeting.revision = 2
        cache.acknowledge(op, result: meeting)
        meeting.project = nil
        try cache.enqueue(meeting)
        let reopened = try JSONDecoder().decode(AccountCalendarCache.self, from: JSONEncoder().encode(cache))
        #expect(reopened.pending.first?.body["project"] is NSNull)
    }
    @Test func importsKeepTheSameOccurrenceAndPartitionsArePrivate() throws {
        let first = try AccountAPI.origin("https://Calendar.example.invalid:443/account/v1/")
        let same = try AccountAPI.origin("https://calendar.example.invalid")
        let second = try AccountAPI.origin("https://other.example.invalid")
        let id = AccountCalendarCache.importID(source: "fixture-occurrence", origin: first, userId: "A")
        #expect(UUID(uuidString: id) != nil)
        #expect(id == AccountCalendarCache.importID(source: "fixture-occurrence", origin: same, userId: "A"))
        #expect(id != AccountCalendarCache.importID(source: "fixture-occurrence", origin: second, userId: "A"))
        #expect(id != AccountCalendarCache.importID(source: "fixture-occurrence", origin: first, userId: "B"))
        #expect(id != AccountCalendarCache.importID(source: "second-occurrence", origin: first, userId: "A"))
        #expect(AccountCalendarCache.partition(first, "A") != AccountCalendarCache.partition(second, "A"))
        #expect(AccountCalendarCache.partition(first, "A") != AccountCalendarCache.partition(first, "B"))
        for bad in ["http://calendar.example.invalid", "https://calendar.example.invalid#token", "https://name@calendar.example.invalid",
                    "https://calendar.example.invalid?key=fixture", "https://calendar.example.invalid/custom"] {
            #expect(throws: AccountAgendaError.self) { try AccountAPI.origin(bad) }
        }
        #expect(AccountMeeting.date("2026-11-20T13:00:00Z") == AccountMeeting.date("2026-11-20T10:00:00.000-03:00"))
    }

    @Test func handleConflictAndShowOccurrenceAcrossLocalMidnight() throws {
        let start = try #require(AccountMeeting.date("2026-11-21T02:30:00Z"))
        let end = try #require(AccountMeeting.date("2026-11-21T03:30:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: -3 * 3600))
        var original = AccountMeeting.draft(title: "Synthetic", start: start, end: end)
        #expect(original.occurs(on: start, calendar: calendar))
        #expect(original.occurs(on: end, calendar: calendar))
        #expect(!original.occurs(on: start.addingTimeInterval(-86400), calendar: calendar))
        original.revision = 2
        var cache = AccountCalendarCache(meetings: [original])
        var stale = original
        stale.revision = 1
        stale.title = "Pending local title"
        try cache.enqueue(stale)
        cache.pending[0].conflict = true
        let conflict = cache.pending[0]
        #expect(cache.visible.first?.title == original.title)
        try cache.reapply(conflict)
        #expect(cache.pending.first?.meeting.revision == 2)
        #expect(cache.pending.first?.mutationId != conflict.mutationId)
        #expect(cache.visible.first?.title == stale.title)
        cache.pending[0].conflict = true
        cache.meetings[0].deleted = true
        let tombstoneConflict = cache.pending[0]
        #expect(throws: AccountAgendaError.self) { try cache.reapply(tombstoneConflict) }
        #expect(cache.visible.isEmpty)
        var invalid = original
        invalid.endAt = invalid.startAt
        var empty = AccountCalendarCache()
        #expect(throws: AccountAgendaError.self) { try empty.enqueue(invalid) }
    }

    @MainActor @Test func replayAfterLostResponseAndUserSwitch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "test.halle.account." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: root)
            prefs.removePersistentDomain(forName: suite)
            CalendarFixtureHTTP.reply = nil
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CalendarFixtureHTTP.self]
        let transport = URLSession(configuration: config)
        var fakeVault: String?
        func device(packagedOrigin: String? = "https://Packaged.example.invalid:443/account/v1/") -> AccountAgendaModel {
            AccountAgendaModel(preferences: prefs, cacheRoot: { root }, loadVault: { fakeVault },
                               saveVault: { fakeVault = $0 }, transport: transport, packagedOrigin: packagedOrigin)
        }
        let origin = try AccountAPI.origin("https://calendar.example.invalid")
        let credentialsA = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: 4_102_444_800_000)
        let credentialsB = AccountCredentials(userId: "test-B", token: "fixture-B", expiresAt: 4_102_444_800_000)
        var login = credentialsA
        var isOffline = false
        var revoked = false
        var puts: [String] = []
        var unchangedCount = 0
        let stableVersion = String(repeating: "a", count: 32)
        var serverMeeting: AccountMeeting?
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        let draft = AccountMeeting.draft(title: "Synthetic A")
        CalendarFixtureHTTP.reply = { req in
            if isOffline { throw URLError(.notConnectedToInternet) }
            let path = req.url!.path
            let token = req.value(forHTTPHeaderField: "Authorization")
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "fixture-challenge"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(login)) }
            if path.hasSuffix("/auth/logout") { return (204, Data()) }
            if revoked { return (401, try json(["error":"session_expired"])) }
            if req.httpMethod == "PUT", token == "Bearer fixture-A", path.hasSuffix("/" + draft.id) {
                let stream = req.httpBodyStream
                stream?.open()
                defer { stream?.close() }
                let object: Any
                if let direct = req.httpBody { object = try JSONSerialization.jsonObject(with: direct) }
                else if let stream { object = try JSONSerialization.jsonObject(with: stream) }
                else { throw AccountAgendaError.invalidResponse }
                let payload = try #require(object as? [String: Any])
                puts.append(try #require(payload["mutationId"] as? String))
                if serverMeeting == nil {
                    var accepted = draft
                    accepted.revision = 1
                    accepted.recordings = [.init(id: "fixture-recording", status: "completed", transcript: "Synthetic transcript")]
                    serverMeeting = accepted
                    isOffline = true
                    throw URLError(.networkConnectionLost)
                }
                return (200, try JSONEncoder().encode(["meeting":serverMeeting!]))
            }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" {
                let records: [AccountMeeting] = token == "Bearer fixture-A" ? [serverMeeting].compactMap { $0 } : []
                if serverMeeting != nil && token == "Bearer fixture-A" {
                    let cursor = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "since" }?.value
                    if cursor == stableVersion {
                        unchangedCount += 1
                        return (200, try json(["version":stableVersion, "unchanged":true]))
                    }
                    struct Page: Encodable { var meetings: [AccountMeeting]; var version: String }
                    return (200, try JSONEncoder().encode(Page(meetings: records, version: stableVersion)))
                }
                return (200, try JSONEncoder().encode(["meetings":records]))
            }
            return (404, Data())
        }
        func signIn(_ client: AccountAgendaModel, email: String) async {
            client.endpoint = origin.absoluteString
            client.email = email
            await client.run { try await client.startEmail() }
            client.code = "12345678"
            await client.run { try await client.finishEmail() }
        }
        #expect(device(packagedOrigin: nil).endpoint.isEmpty)
        #expect(device(packagedOrigin: "http://invalid.example.invalid").endpoint.isEmpty)
        let first = device()
        #expect(first.endpoint == "https://packaged.example.invalid")
        await signIn(first, email: "a@example.invalid")
        #expect(first.account?.credentials == credentialsA)
        try first.enqueue(draft)
        await first.run { try await first.synchronize() }
        #expect(first.cache.pending.count == 1)
        #expect(puts.count == 1)
        let queuedID = try #require(first.cache.pending.first?.id)
        let restarted = device()
        await restarted.run {}
        #expect(restarted.cache.pending.first?.id == queuedID)
        isOffline = false
        await restarted.run { try await restarted.synchronize() }
        #expect(puts == [queuedID, queuedID])
        #expect(restarted.cache.pending.isEmpty)
        #expect(restarted.cache.visible.first?.recordings.first?.transcript == "Synthetic transcript")

        #expect(restarted.cache.version == stableVersion)
        await restarted.run { try await restarted.synchronize() }
        #expect(unchangedCount == 1)
        #expect(restarted.cache.visible.first?.recordings.first?.transcript == "Synthetic transcript")
        await restarted.run { try await restarted.synchronize(force: true) }
        #expect(unchangedCount == 1)
        isOffline = true
        await restarted.run { try await restarted.signOut() }
        #expect(restarted.account == nil && restarted.cache.visible.isEmpty)
        #expect(device().endpoint == origin.absoluteString)
        isOffline = false
        login = credentialsB
        await signIn(restarted, email: "b@example.invalid")
        #expect(restarted.account?.credentials == credentialsB)
        #expect(restarted.cache.visible.isEmpty && restarted.cache.pending.isEmpty)
        let savedA = try AccountCalendarCache.load(from: AccountCalendarCache.file(in: root, origin: origin, userId: credentialsA.userId))
        #expect(savedA.visible.first?.id == draft.id)
        revoked = true
        await restarted.run { try await restarted.synchronize() }
        #expect(restarted.account == nil && restarted.cache.visible.isEmpty)
    }

    @MainActor @Test func permanent4xxParksConflictWithoutBlockingSyncAndRunSerializesUserActions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "test.halle.account.resilience." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: root)
            prefs.removePersistentDomain(forName: suite)
            CalendarFixtureHTTP.reply = nil
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CalendarFixtureHTTP.self]
        let transport = URLSession(configuration: config)
        var fakeVault: String?
        let model = AccountAgendaModel(preferences: prefs, cacheRoot: { root }, loadVault: { fakeVault },
                                       saveVault: { fakeVault = $0 }, transport: transport, openURL: { _ in true })
        let origin = try AccountAPI.origin("https://calendar.example.invalid")
        let credentials = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: 4_102_444_800_000)
        let badDraft = AccountMeeting.draft(title: "Rejected by server")
        let goodDraft = AccountMeeting.draft(title: "Accepted by server")
        var serverMeetings: [AccountMeeting] = []
        var importedCalls: [String] = []
        var googleFinishStatus = 401
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/browser/start") {
                return (200, try json(["url": "https://accounts.google.com/o/oauth2/v2/auth?state=s", "pollToken": "poll-1"]))
            }
            if path.hasSuffix("/auth/browser/finish") {
                return (googleFinishStatus, try json(["error": googleFinishStatus == 401 ? "invalid_confirmation" : "attempt_expired"]))
            }
            if req.httpMethod == "PUT", path.hasSuffix("/" + badDraft.id) {
                return (400, try json(["error": "invalid_meeting"]))
            }
            if req.httpMethod == "PUT", path.hasSuffix("/" + goodDraft.id) {
                var saved = goodDraft
                saved.revision = 1
                serverMeetings = [saved]
                return (200, try JSONEncoder().encode(["meeting": saved]))
            }
            if path.contains("/imports/") {
                importedCalls.append("\(req.httpMethod ?? "") \(path)")
                if req.httpMethod == "PUT" {
                    return (200, try json(["recording": ["id": "imp", "status": "completed", "transcript": "hi", "source": "local-import"]]))
                }
                if req.httpMethod == "DELETE" { return (204, Data()) }
            }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" {
                return (200, try JSONEncoder().encode(["meetings": serverMeetings]))
            }
            return (404, Data())
        }

        // Terminal Google browser errors clear browserToken; 401 keeps it for retry.
        model.endpoint = origin.absoluteString
        await model.run { try await model.startBrowserSignIn(.google) }
        #expect(model.waitingForBrowser)
        model.confirmationCode = "12345678"
        googleFinishStatus = 401
        await model.run { try await model.finishGoogle() }
        #expect(model.waitingForBrowser)
        googleFinishStatus = 410
        await model.run { try await model.finishGoogle() }
        #expect(!model.waitingForBrowser)

        // Sign in and verify permanent 400 parks as conflict without blocking goodDraft or GET /meetings.
        model.email = "a@example.invalid"
        await model.run { try await model.startEmail() }
        model.code = "12345678"
        await model.run { try await model.finishEmail() }
        try model.enqueue(badDraft)
        try model.enqueue(goodDraft)
        await model.run { try await model.synchronize() }
        #expect(model.cache.pending.count == 1)
        #expect(model.cache.pending.first?.meeting.id == badDraft.id)
        #expect(model.cache.pending.first?.conflict == true)
        #expect(model.cache.visible.contains { $0.id == goodDraft.id && $0.revision == 1 })

        // Transcript import uses injected transport and meeting-scoped import IDs.
        let account = try #require(model.account)
        let sessionId = UUID()
        let idA = AccountAgendaModel.transcriptImportID(meetingId: goodDraft.id, sessionId: sessionId, account: account)
        let idB = AccountAgendaModel.transcriptImportID(meetingId: badDraft.id, sessionId: sessionId, account: account)
        #expect(idA != idB)
        await model.run { try await model.importTranscript(meetingId: goodDraft.id, importId: idA, text: "Synthetic", into: account) }
        await model.run { try await model.removeImportedTranscript(meetingId: goodDraft.id, importId: idA, from: account) }
        #expect(importedCalls.count == 2)
        #expect(importedCalls[0].hasPrefix("PUT "))
        #expect(importedCalls[1].hasPrefix("DELETE "))

        // Concurrent user run serializes behind background run instead of dropping; extra background run skips.
        // Gated, not timed: the background run holds the slot until the test opens the gate, so the order
        // does not depend on task start order or on how quickly a loaded machine schedules the main actor.
        var order: [String] = []
        let (bgStarted, signalBgStarted) = AsyncStream.makeStream(of: Void.self)
        let (bgGate, openBgGate) = AsyncStream.makeStream(of: Void.self)
        let bg = Task { @MainActor in
            await model.run(background: true) {
                order.append("bg-start")
                signalBgStarted.finish()
                for await _ in bgGate {}
                order.append("bg-end")
            }
            signalBgStarted.finish()  // also unblocks the test if this run was wrongly skipped
        }
        for await _ in bgStarted {}
        #expect(model.busy)
        var bgDroppedReturned = false
        Task { @MainActor in
            await model.run(background: true) { order.append("bg-dropped") }
            bgDroppedReturned = true
        }
        try await waitUntil { bgDroppedReturned }  // skipped at once while busy, never queued
        let user = Task { @MainActor in
            await model.run { order.append("user") }
        }
        try await waitUntil { model.queuedRunCount == 1 }
        #expect(order == ["bg-start"])
        openBgGate.finish()
        await bg.value
        await user.value
        #expect(order == ["bg-start", "bg-end", "user"])
        #expect(!model.busy && model.queuedRunCount == 0)

        // Debug fixture mode isolates shared instance from real Keychain/defaults.
        let fixtureShared = AccountAgendaModel.makeShared(environment: ["HALLE_DEBUG_FIXTURES": "1"])
        await fixtureShared.run {}
        #expect(fixtureShared.account == nil)
    }

    /// Polls without sleeping: each `Task.yield()` lets other main-actor work run. Fails instead of hanging.
    @MainActor private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    @MainActor @Test func runQueuesUserActionsInOrderAndCancelledWaitersPassTheSlotOn() async throws {
        let suite = "test.halle.account.run-queue." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = AccountAgendaModel(preferences: prefs, cacheRoot: { root }, loadVault: { nil },
                                       saveVault: { _ in }, openURL: { _ in false })
        var order: [String] = []
        let (started, signalStarted) = AsyncStream.makeStream(of: Void.self)
        let (gate, openGate) = AsyncStream.makeStream(of: Void.self)
        let holder = Task { @MainActor in
            await model.run {
                order.append("holder")
                signalStarted.finish()
                for await _ in gate {}
            }
            signalStarted.finish()
        }
        for await _ in started {}
        #expect(model.busy)

        // Queue three user actions one at a time so their arrival order is known.
        var queued: [Task<Void, Never>] = []
        for name in ["first", "cancelled", "last"] {
            let before = model.queuedRunCount
            queued.append(Task { @MainActor in await model.run { order.append(name) } })
            try await waitUntil { model.queuedRunCount == before + 1 }
        }
        queued[1].cancel()
        // A periodic background sync while busy is skipped, not queued.
        var backgroundReturned = false
        Task { @MainActor in
            await model.run(background: true) { order.append("background") }
            backgroundReturned = true
        }
        try await waitUntil { backgroundReturned }
        #expect(model.queuedRunCount == 3)

        openGate.finish()
        await holder.value
        await queued[0].value
        await queued[1].value
        // The cancelled waiter must hand the slot on; otherwise "last" would wait forever.
        try await waitUntil { !model.busy }
        await queued[2].value
        #expect(order == ["holder", "first", "last"])
        #expect(model.queuedRunCount == 0)
    }

    @Test func conflictShowsServerCopyAndOnlySavesDeletedEditsAsNewMeetings() throws {
        let project = AccountProject(id: UUID().uuidString.lowercased(), name: "Synthetic project")
        var server = AccountMeeting.draft(title: "Server title")
        server.revision = 3
        server.project = project
        server.recordings = [.init(id: "rec", status: "completed", transcript: "Synthetic")]
        var stale = server
        stale.revision = 2
        stale.title = "Mac title"
        stale.endAt = AccountMeeting.timestamp(Date(timeIntervalSince1970: 9_000_000))
        stale.startAt = AccountMeeting.timestamp(Date(timeIntervalSince1970: 8_000_000))
        var cache = AccountCalendarCache(meetings: [server])
        try cache.enqueue(stale)
        cache.pending[0].conflict = true
        let edit = cache.pending[0]

        // Live server copy: show both versions, offer rebase, never "save as new".
        let live = cache.conflict(for: edit)
        #expect(live.server == .live(server))
        #expect(live.local.title == "Mac title")
        #expect(live.canReapply && !live.canSaveAsNew && !live.localDeletes)
        #expect(throws: AccountAgendaError.self) { try cache.saveAsNew(edit) }

        // Deleted on another device: the edit can become a fresh meeting.
        cache.meetings[0].deleted = true
        let tombstone = cache.conflict(for: edit)
        guard case .deleted(let gone) = tombstone.server else { Issue.record("expected tombstone"); return }
        #expect(gone.id == server.id)
        #expect(!tombstone.canReapply && tombstone.canSaveAsNew)
        let freshID = UUID().uuidString.lowercased()
        #expect(throws: AccountAgendaError.self) { try cache.saveAsNew(edit, id: server.id) }
        let copy = try cache.saveAsNew(edit, id: freshID)
        #expect(copy.id == freshID && copy.id != server.id)
        #expect(copy.revision == 0 && !copy.deleted && copy.recordings.isEmpty)
        #expect(copy.title == stale.title && copy.startAt == stale.startAt && copy.endAt == stale.endAt && copy.project == project)
        #expect(cache.pending.count == 1)
        let queued = try #require(cache.pending.first)
        #expect(!queued.conflict && queued.mutationId != edit.mutationId)
        #expect(queued.body["baseRevision"] as? Int == 0)
        #expect((queued.body["project"] as? [String: String])?["id"] == project.id)
        #expect(cache.meetings == [gone])
        #expect(cache.visible.map(\.id) == [freshID])
        #expect(throws: AccountAgendaError.self) { try cache.saveAsNew(edit) }

        // A pending delete must never be resurrected as a new meeting.
        var deleteCache = AccountCalendarCache(meetings: [server])
        var deletion = stale
        deletion.deleted = true
        try deleteCache.enqueue(deletion)
        deleteCache.pending[0].conflict = true
        deleteCache.meetings[0].deleted = true
        let deleteConflict = deleteCache.conflict(for: deleteCache.pending[0])
        #expect(deleteConflict.localDeletes && !deleteConflict.canSaveAsNew && !deleteConflict.canReapply)
        #expect(throws: AccountAgendaError.self) { try deleteCache.saveAsNew(deleteCache.pending[0]) }
        #expect(deleteCache.pending.count == 1 && deleteCache.pending[0].conflict)

        // A rejected new meeting has no server copy; it may be retried under a new ID or discarded.
        var rejectedCache = AccountCalendarCache()
        try rejectedCache.enqueue(.draft(title: "Rejected"))
        let unparked = rejectedCache.pending[0]
        #expect(throws: AccountAgendaError.self) { try rejectedCache.saveAsNew(unparked) }
        rejectedCache.pending[0].conflict = true
        let missing = rejectedCache.conflict(for: rejectedCache.pending[0])
        #expect(missing.server == .missing && missing.canSaveAsNew && !missing.canReapply)
    }

    @MainActor @Test func savingADeletedMeetingAsNewSyncsAFreshMeetingAtRevisionZero() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        var original = AccountMeeting.draft(title: "Deleted on the phone")
        original.revision = 4
        var tombstone = original
        tombstone.deleted = true
        tombstone.revision = 5
        var serverMeetings = [original]
        var puts: [(id: String, body: [String: Any])] = []
        let credentials = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: 4_102_444_800_000)
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if req.httpMethod == "PUT", path.contains("/meetings/") {
                let id = String(path.split(separator: "/").last!)
                let body = try requestJSON(req)
                puts.append((id, body))
                if id == original.id { return (409, try json(["error": "revision_conflict"])) }
                var saved = AccountMeeting.draft(id: id, title: body["title"] as? String ?? "")
                saved.startAt = body["startAt"] as? String ?? saved.startAt
                saved.endAt = body["endAt"] as? String ?? saved.endAt
                saved.revision = 1
                serverMeetings.append(saved)
                return (200, try JSONEncoder().encode(["meeting": saved]))
            }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" {
                return (200, try JSONEncoder().encode(["meetings": serverMeetings]))
            }
            return (404, Data())
        }
        await fixture.signIn()
        #expect(model.cache.visible.map(\.id) == [original.id])
        var edit = original
        edit.title = "Kept on the Mac"
        try model.enqueue(edit)
        serverMeetings = [tombstone]
        await model.run { try await model.synchronize() }
        let parked = try #require(model.cache.pending.first)
        #expect(parked.conflict)
        guard case .deleted = model.conflict(for: parked).server else { Issue.record("expected tombstone"); return }
        #expect(model.conflict(for: parked).local.title == "Kept on the Mac")

        try model.saveAsNewMeeting(parked)
        await model.run { try await model.synchronize() }
        let last = try #require(puts.last)
        #expect(last.id != original.id && UUID(uuidString: last.id) != nil)
        #expect(last.body["baseRevision"] as? Int == 0)
        #expect(last.body["title"] as? String == "Kept on the Mac")
        #expect(last.body["deleted"] as? Bool == false)
        #expect(last.body["mutationId"] as? String != parked.mutationId)
        #expect(model.cache.pending.isEmpty)
        #expect(model.cache.visible.map(\.title) == ["Kept on the Mac"])
    }

    @Test func transcriptImportPolicyEnforcesTheLimitAndRejectsBlankText() throws {
        let limit = AccountTranscriptImportPolicy.maxBytes
        #expect(limit == 512 * 1024)
        let exact = String(repeating: "a", count: limit)
        #expect(try AccountTranscriptImportPolicy.copy(plainText: "a", speakerLabeledText: exact) == exact)
        #expect(throws: TranscriptImportFailure.tooLarge) {
            try AccountTranscriptImportPolicy.copy(plainText: "a", speakerLabeledText: exact + "a")
        }
        // The limit is in UTF-8 bytes, not characters.
        let multibyte = String(repeating: "é", count: limit / 2 + 1)
        #expect(multibyte.count < limit)
        #expect(throws: TranscriptImportFailure.tooLarge) {
            try AccountTranscriptImportPolicy.copy(plainText: "é", speakerLabeledText: multibyte)
        }
        #expect(throws: TranscriptImportFailure.unavailable) {
            try AccountTranscriptImportPolicy.copy(plainText: " \n\t ", speakerLabeledText: "Speaker 1: ")
        }
        #expect(throws: TranscriptImportFailure.unavailable) {
            try AccountTranscriptImportPolicy.copy(plainText: "Hello", speakerLabeledText: "\n  ")
        }
        #expect(try AccountTranscriptImportPolicy.copy(plainText: "Hello", speakerLabeledText: "Speaker 1: Hello") == "Speaker 1: Hello")

        #expect(AccountTranscriptImportPolicy.message(for: AccountAgendaError.response(410, "import_removed")) != nil)
        #expect(AccountTranscriptImportPolicy.message(for: AccountAgendaError.response(409, "import_conflict")) != nil)
        #expect(AccountTranscriptImportPolicy.message(for: AccountAgendaError.response(410, "gone")) == nil)
        #expect(AccountTranscriptImportPolicy.message(for: AccountAgendaError.response(409, "revision_conflict")) == nil)
        #expect(AccountTranscriptImportPolicy.message(for: AccountAgendaError.response(500, "import_removed")) == nil)
        #expect(AccountTranscriptImportPolicy.message(for: URLError(.timedOut)) == nil)
    }

    @MainActor @Test func transcriptImportUsesInjectedTransportAndSurfacesRemovedAndConflictingCopies() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        var meeting = AccountMeeting.draft(title: "Synthetic review")
        meeting.revision = 1
        var other = AccountMeeting.draft(title: "Other review")
        other.revision = 1
        let credentials = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: 4_102_444_800_000)
        var importStatus = 200
        var importCode = ""
        var requests: [(method: String, path: String, auth: String?, body: [String: Any])] = []
        var gets = 0
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.contains("/imports/") {
                requests.append((req.httpMethod ?? "", path, req.value(forHTTPHeaderField: "Authorization"), try requestJSON(req)))
                if req.httpMethod == "DELETE" { return (204, Data()) }
                if importStatus != 200 { return (importStatus, try json(["error": importCode])) }
                return (200, try json(["recording": ["id": "imp", "status": "completed", "transcript": "hi", "source": "local-import"]]))
            }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" {
                gets += 1
                return (200, try JSONEncoder().encode(["meetings": [meeting, other]]))
            }
            return (404, Data())
        }
        await fixture.signIn()
        let account = try #require(model.account)
        let session = UUID()
        let importID = AccountAgendaModel.transcriptImportID(meetingId: meeting.id, sessionId: session, account: account)
        #expect(UUID(uuidString: importID) != nil)
        #expect(importID == AccountAgendaModel.transcriptImportID(meetingId: meeting.id, sessionId: session, account: account))
        #expect(importID != AccountAgendaModel.transcriptImportID(meetingId: other.id, sessionId: session, account: account))
        #expect(importID != AccountAgendaModel.transcriptImportID(meetingId: meeting.id, sessionId: UUID(), account: account))
        var otherUser = account
        otherUser.credentials.userId = "test-B"
        #expect(importID != AccountAgendaModel.transcriptImportID(meetingId: meeting.id, sessionId: session, account: otherUser))

        // Success: PUT through the injected transport with consent, then a forced sync.
        let getsBefore = gets
        try await model.importTranscript(meetingId: meeting.id, importId: importID, text: "Speaker 1: Hi", into: account)
        #expect(gets == getsBefore + 1)
        let put = try #require(requests.last)
        #expect(put.method == "PUT")
        #expect(put.path.hasSuffix("/account/v1/meetings/\(meeting.id)/imports/\(importID)"))
        #expect(put.auth == "Bearer fixture-A")
        #expect(put.body["consent"] as? Bool == true && put.body["transcript"] as? String == "Speaker 1: Hi")

        // 410 import_removed and 409 import_conflict are surfaced with their own copy and skip the sync.
        for (status, code) in [(410, "import_removed"), (409, "import_conflict")] {
            importStatus = status
            importCode = code
            let getsBeforeFailure = gets
            var caught: Error?
            do { try await model.importTranscript(meetingId: meeting.id, importId: importID, text: "x", into: account) }
            catch { caught = error }
            let failure = try #require(caught)
            guard case AccountAgendaError.response(status, code) = failure else { Issue.record("unexpected \(failure)"); continue }
            #expect(AccountTranscriptImportPolicy.message(for: failure) != nil)
            #expect(gets == getsBeforeFailure)
        }

        // Removal sends DELETE for the same meeting and import.
        importStatus = 200
        try await model.removeImportedTranscript(meetingId: meeting.id, importId: importID, from: account)
        let delete = try #require(requests.last)
        #expect(delete.method == "DELETE" && delete.path.hasSuffix("/meetings/\(meeting.id)/imports/\(importID)"))
        #expect(delete.auth == "Bearer fixture-A")

        // A different account than the active one is refused before any request.
        let count = requests.count
        await #expect(throws: AccountAgendaError.self) {
            try await model.importTranscript(meetingId: meeting.id, importId: importID, text: "x", into: otherUser)
        }
        await #expect(throws: AccountAgendaError.self) {
            try await model.removeImportedTranscript(meetingId: meeting.id, importId: importID, from: otherUser)
        }
        #expect(requests.count == count)
    }

    @MainActor @Test func googleSignInOpensOnlyTheExactAuthorizationEndpointAndClearsTerminalAttempts() async throws {
        var opened: [URL] = []
        var openResult = true
        let fixture = try SignedInFixture.make(openURL: { opened.append($0); return openResult })
        defer { fixture.tearDown() }
        let model = fixture.model
        var authURL = "https://accounts.google.com/o/oauth2/v2/auth?state=s"
        var finishStatus = 202
        var finishCalls = 0
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/browser/start") { return (200, try json(["url": authURL, "pollToken": "poll-1"])) }
            if path.hasSuffix("/auth/browser/finish") {
                finishCalls += 1
                return (finishStatus, try json(finishStatus == 202 ? ["status": "pending"] : ["error": "attempt_failed"]))
            }
            return (404, Data())
        }
        let rejected = [
            "http://accounts.google.com/o/oauth2/v2/auth",
            "https://accounts.google.com:443/o/oauth2/v2/auth",
            "https://accounts.google.com:8443/o/oauth2/v2/auth",
            "https://user@accounts.google.com/o/oauth2/v2/auth",
            "https://user:secret@accounts.google.com/o/oauth2/v2/auth",
            "https://accounts.google.com/o/oauth2/v2/auth/extra",
            "https://accounts.google.com/o/oauth2/auth",
            "https://accounts.google.com/",
            "https://accounts.google.com.example.invalid/o/oauth2/v2/auth",
            "https://example.invalid/o/oauth2/v2/auth",
        ]
        for candidate in rejected {
            authURL = candidate
            await model.run { try await model.startBrowserSignIn(.google) }
            #expect(!model.waitingForBrowser, "accepted \(candidate)")
            #expect(model.message == AccountAgendaError.browser.localizedDescription)
        }
        #expect(opened.isEmpty)

        // The exact endpoint is opened once; a failed open does not leave a pending attempt.
        authURL = "https://accounts.google.com/o/oauth2/v2/auth?state=s"
        openResult = false
        await model.run { try await model.startBrowserSignIn(.google) }
        #expect(!model.waitingForBrowser && opened.count == 1)
        openResult = true
        await model.run { try await model.startBrowserSignIn(.google) }
        #expect(model.waitingForBrowser && opened.last == URL(string: authURL))

        // A malformed code is refused locally and keeps the attempt.
        model.confirmationCode = "1234567"
        await model.run { try await model.finishGoogle() }
        #expect(finishCalls == 0 && model.waitingForBrowser)

        // 202 keeps the attempt open; 403/409/410 end it.
        model.confirmationCode = "12345678"
        finishStatus = 202
        await model.run { try await model.finishGoogle() }
        #expect(finishCalls == 1 && model.waitingForBrowser && model.account == nil)
        for status in [403, 409, 410] {
            if !model.waitingForBrowser { await model.run { try await model.startBrowserSignIn(.google) } }
            #expect(model.waitingForBrowser)
            model.confirmationCode = "12345678"
            finishStatus = status
            await model.run { try await model.finishGoogle() }
            #expect(!model.waitingForBrowser, "kept attempt after \(status)")
            #expect(model.confirmationCode.isEmpty)
        }
    }

    @MainActor @Test func signOutRevokesOnlineAndRetriesQueuedRevocations() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let credentials = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: 4_102_444_800_000)
        var logoutStatus = 204
        var logouts: [String?] = []
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/logout") {
                logouts.append(req.value(forHTTPHeaderField: "Authorization"))
                return (logoutStatus, logoutStatus == 204 ? Data() : try json(["error": "unavailable"]))
            }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" { return (200, try json(["meetings": []])) }
            return (404, Data())
        }

        // Online: the server session is revoked immediately and nothing stays queued.
        await fixture.signIn()
        #expect(model.account?.credentials == credentials)
        // Other people's projects this account could read do not outlive the session on this Mac.
        let sharedWithMe = SharedWithMeCacheStore(root: fixture.root, origin: fixture.origin, userId: credentials.userId)
        sharedWithMe.save(.init(projects: [.init(projectId: "p", projectName: "Atlas", ownerUserId: "o", role: "member",
                                                 status: "active")]))
        #expect(FileManager.default.fileExists(atPath: sharedWithMe.file.path))
        await model.run { try await model.signOut() }
        #expect(model.account == nil)
        #expect(!FileManager.default.fileExists(atPath: sharedWithMe.file.path))
        #expect(logouts == ["Bearer fixture-A"])
        #expect(try fixture.revocationCount() == 0)
        #expect(model.message.isEmpty)

        // Server failure: signed out locally, revocation queued and retried on the next sync.
        await fixture.signIn()
        logoutStatus = 503
        await model.run { try await model.signOut() }
        #expect(model.account == nil)
        #expect(logouts.count == 2)
        #expect(try fixture.revocationCount() == 1)
        #expect(!model.message.isEmpty)
        logoutStatus = 204
        await model.run { try await model.synchronize() }
        #expect(logouts.count == 3 && logouts.last == "Bearer fixture-A")
        #expect(try fixture.revocationCount() == 0)

        // Already revoked (401) counts as done.
        await fixture.signIn()
        logoutStatus = 401
        await model.run { try await model.signOut() }
        #expect(logouts.count == 4)
        #expect(try fixture.revocationCount() == 0)
        #expect(model.message.isEmpty)
    }

    @MainActor @Test func discardRecordingSendsDeleteForReviewOrFailedRecordingsAndSurfacesActive() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let credentials = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: 4_102_444_800_000)
        let review = AccountRecording(id: "rec-review", status: "review")
        let failed = AccountRecording(id: "rec-failed", status: "failed")
        var meeting = AccountMeeting.draft(title: "Oversize transcript")
        meeting.revision = 2
        meeting.recordings = [review, failed]
        var deleteStatus = 204
        var deletes: [(path: String, auth: String?)] = []
        var gets = 0
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if req.httpMethod == "DELETE", path.contains("/recordings/") {
                deletes.append((path, req.value(forHTTPHeaderField: "Authorization")))
                if deleteStatus == 204 {
                    meeting.recordings.removeAll { path.hasSuffix("/" + $0.id) }
                    return (204, Data())
                }
                return (deleteStatus, try json(["error": "recording_active"]))
            }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" {
                gets += 1
                return (200, try JSONEncoder().encode(["meetings": [meeting]]))
            }
            return (404, Data())
        }
        #expect(review.canDiscard && failed.canDiscard)
        for status in ["queued", "uploading", "processing", "completed", "disposing"] {
            #expect(!AccountRecording(id: "x", status: status).canDiscard, "\(status) must not be discardable")
        }
        await fixture.signIn()
        let account = try #require(model.account)

        // 204: DELETE through the injected transport, then a forced sync drops the recording.
        let getsBefore = gets
        try await model.discardRecording(meetingId: meeting.id, recording: review, from: account)
        let first = try #require(deletes.last)
        #expect(first.path.hasSuffix("/account/v1/meetings/\(meeting.id)/recordings/\(review.id)"))
        #expect(first.auth == "Bearer fixture-A")
        #expect(gets == getsBefore + 1)
        #expect(model.cache.visible.first?.recordings.map(\.id) == [failed.id])

        // 409 recording_active: no sync, readable message through run().
        deleteStatus = 409
        let getsBeforeConflict = gets
        var caught: Error?
        do { try await model.discardRecording(meetingId: meeting.id, recording: failed, from: account) }
        catch { caught = error }
        guard case AccountAgendaError.response(409, "recording_active")? = caught else {
            Issue.record("unexpected \(String(describing: caught))"); return
        }
        #expect(gets == getsBeforeConflict)
        #expect(deletes.count == 2)
        await model.run { try await model.discardRecording(meetingId: meeting.id, recording: failed, from: account) }
        #expect(model.message == AccountAgendaError.response(409, "recording_active").localizedDescription)
        #expect(!model.message.contains("HTTP"))
        #expect(model.cache.visible.first?.recordings.map(\.id) == [failed.id])

        // Active recordings and other accounts are refused before any request.
        let count = deletes.count
        await #expect(throws: AccountAgendaError.self) {
            try await model.discardRecording(meetingId: meeting.id, recording: .init(id: "rec-live", status: "processing"), from: account)
        }
        var otherUser = account
        otherUser.credentials.userId = "test-B"
        await #expect(throws: AccountAgendaError.self) {
            try await model.discardRecording(meetingId: meeting.id, recording: failed, from: otherUser)
        }
        #expect(deletes.count == count)
    }

    // MARK: ADR 0007 — capabilities, account deletion, lazy transcripts

    @Test func lazyTranscriptFieldsDecodeAndOldCachesStillLoad() throws {
        // A cache written before ADR 0007: no lazy fields anywhere.
        let old = """
        {"meetings":[{"id":"m1","title":"Old","startAt":"2026-11-20T13:00:00Z","endAt":"2026-11-20T14:00:00Z",
          "revision":1,"deleted":false,"recordings":[{"id":"r1","status":"completed","transcript":"Inline text"}]}],
         "pending":[],"version":"\(String(repeating: "a", count: 32))"}
        """
        let legacy = try JSONDecoder().decode(AccountCalendarCache.self, from: Data(old.utf8))
        let inline = try #require(legacy.meetings.first?.recordings.first)
        #expect(legacy.lazyTranscripts == nil)
        #expect(inline.inlineTranscript == "Inline text" && !inline.transcriptIsRemote && inline.hasTranscript)
        #expect(inline.transcriptAvailable == nil && inline.transcriptBytes == nil && inline.transcriptStoredSeparately == nil)

        let lazy = """
        [{"id":"r2","status":"completed","transcript":null,"transcriptAvailable":true,"transcriptBytes":2048},
         {"id":"r3","status":"processing","transcript":null,"transcriptAvailable":false,"transcriptBytes":null},
         {"id":"r4","status":"completed","transcript":null,"transcriptStoredSeparately":true},
         {"id":"r5","status":"completed","transcript":"","source":"local-import"}]
        """
        let recordings = try JSONDecoder().decode([AccountRecording].self, from: Data(lazy.utf8))
        #expect(recordings.map(\.transcriptIsRemote) == [true, false, true, false])
        #expect(recordings.map(\.hasTranscript) == [true, false, true, false])
        #expect(recordings[0].transcriptBytes == 2048 && recordings[1].transcriptBytes == nil)
        var cache = legacy
        cache.meetings[0].recordings = recordings
        cache.lazyTranscripts = true
        let reopened = try JSONDecoder().decode(AccountCalendarCache.self, from: JSONEncoder().encode(cache))
        #expect(reopened.meetings == cache.meetings && reopened.lazyTranscripts == true)

        // Missing or partial features mean "not supported".
        struct Session: Decodable { var features: AccountFeatures? }
        let none = try JSONDecoder().decode(Session.self, from: Data(#"{"userId":"u","expiresAt":1}"#.utf8))
        #expect((none.features ?? .init()) == AccountFeatures())
        let partial = try JSONDecoder().decode(Session.self, from: Data(#"{"features":{"lazyTranscripts":true}}"#.utf8))
        #expect(partial.features == AccountFeatures(accountDeletion: false, lazyTranscripts: true))
    }

    @MainActor @Test func capabilitiesComeFromTheSessionOncePerConnectionAndSelectLazyAgendas() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let credentials = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: 4_102_444_800_000)
        let version = String(repeating: "b", count: 32)
        var sessionReply: (Int, [String: Any]) = (200, ["userId": "test-A", "expiresAt": 4_102_444_800_000])
        var sessionOffline = false
        var sessionGets: [String?] = []
        var meetingQueries: [[String: String]] = []
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/logout") { return (204, Data()) }
            if path.hasSuffix("/auth/session"), req.httpMethod == "GET" {
                sessionGets.append(req.value(forHTTPHeaderField: "Authorization"))
                if sessionOffline { throw URLError(.notConnectedToInternet) }
                return (sessionReply.0, try json(sessionReply.1))
            }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" {
                let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
                meetingQueries.append(query)
                if query["since"] == version { return (200, try json(["unchanged": true, "version": version])) }
                return (200, try json(["meetings": [], "version": version]))
            }
            return (404, Data())
        }

        // No `features` in the session: nothing optional, ordinary agenda, asked once per connection.
        await fixture.signIn()
        #expect(sessionGets == ["Bearer fixture-A"])
        #expect(model.features == AccountFeatures())
        #expect(meetingQueries.last == [:])
        await model.run { try await model.synchronize() }
        #expect(sessionGets.count == 1)
        #expect(meetingQueries.last == ["since": version])

        // A new connection asks again; lazy support switches to lazy agendas with a full first pull.
        await model.run { try await model.signOut() }
        sessionReply.1["features"] = ["accountDeletion": true, "lazyTranscripts": true]
        await fixture.signIn()
        #expect(sessionGets.count == 2)
        #expect(model.features == AccountFeatures(accountDeletion: true, lazyTranscripts: true))
        #expect(meetingQueries.last == ["transcripts": "lazy"])
        #expect(model.cache.lazyTranscripts == true)
        await model.run { try await model.synchronize() }
        #expect(meetingQueries.last == ["transcripts": "lazy", "since": version])
        #expect(sessionGets.count == 2)

        // A transport failure leaves capabilities unknown: retried next sync, lazy mode kept meanwhile.
        await model.run { try await model.signOut() }
        sessionOffline = true
        await fixture.signIn()
        #expect(model.features == AccountFeatures())
        #expect(meetingQueries.last == ["transcripts": "lazy", "since": version])
        sessionOffline = false
        await model.run { try await model.synchronize() }
        #expect(sessionGets.count == 4)
        #expect(model.features.accountDeletion)
        await model.run { try await model.synchronize() }
        #expect(sessionGets.count == 4)

        // A busy or broken service leaves capabilities unknown rather than latching "none": asked
        // again next sync, and the real answer still arrives without a relaunch.
        await model.run { try await model.signOut() }
        sessionReply = (503, ["error": "service_unavailable"])
        await fixture.signIn()
        #expect(model.features == AccountFeatures())
        // Unknown is not "none": the agenda keeps the mode its cache was last filled in.
        #expect(meetingQueries.last == ["transcripts": "lazy", "since": version])
        await model.run { try await model.synchronize() }
        #expect(sessionGets.count == 6)
        sessionReply = (200, ["userId": "test-A", "features": ["accountDeletion": true, "lazyTranscripts": false]])
        await model.run { try await model.synchronize() }
        #expect(sessionGets.count == 7)
        #expect(model.features == AccountFeatures(accountDeletion: true, lazyTranscripts: false))
        await model.run { try await model.synchronize() }
        #expect(sessionGets.count == 7)

        // A definite answer that carries no features does settle: nothing optional, asked once.
        await model.run { try await model.signOut() }
        sessionReply = (404, ["error": "not_found"])
        await fixture.signIn()
        #expect(model.features == AccountFeatures())
        #expect(meetingQueries.last == ["since": version])
        await model.run { try await model.synchronize() }
        #expect(sessionGets.count == 8)

        // 401 from auth/session ends the session like any other request.
        await model.run { try await model.signOut() }
        sessionReply = (401, ["error": "unauthorized"])
        await fixture.signIn()
        #expect(model.account == nil)
        #expect(model.message == AccountAgendaError.session.localizedDescription)
    }

    /// A session the service slid forward has to land in the stored credentials, or this Mac signs
    /// itself out on the original expiry while the service still honours the token.
    @MainActor @Test func aSlidSessionExpiryIsAdoptedIntoTheStoredCredentials() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let nearing = (Date().addingTimeInterval(10 * 24 * 60 * 60).timeIntervalSince1970 * 1_000).rounded()
        let slid = (Date().addingTimeInterval(30 * 24 * 60 * 60).timeIntervalSince1970 * 1_000).rounded()
        let credentials = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: nearing)
        var sessionExpiry: Double?
        var sessionGets = 0
        var meetingGets = 0
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/logout") { return (204, Data()) }
            if path.hasSuffix("/auth/session"), req.httpMethod == "GET" {
                sessionGets += 1
                var body: [String: Any] = ["userId": "test-A", "features": ["accountDeletion": true]]
                if let sessionExpiry { body["expiresAt"] = sessionExpiry }
                return (200, try json(body))
            }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" {
                meetingGets += 1
                return (200, try json(["meetings": [], "version": String(repeating: "c", count: 32)]))
            }
            return (404, Data())
        }

        // The extension is adopted in place: same token, no revocation, and the sync that asked for
        // it carries on with the longer session rather than aborting on a changed connection.
        sessionExpiry = slid
        await fixture.signIn()
        #expect(model.account?.credentials.expiresAt == slid)
        #expect(model.account?.credentials.token == "fixture-A")
        #expect(model.features.accountDeletion)
        #expect(meetingGets == 1)
        #expect(model.cache.version == String(repeating: "c", count: 32))
        #expect(try fixture.revocationCount() == 0)
        let stored = try #require(fixture.vault())
        #expect(stored.contains("\(Int(slid))") && !stored.contains("\(Int(nearing))"))

        // Still one connection, so capabilities are not asked for again.
        await model.run { try await model.synchronize() }
        #expect(sessionGets == 1 && meetingGets == 2)

        // A session near its end is re-asked as the days pass; a freshly extended one is not.
        model.nextSessionRenewalAt = .distantPast
        await model.run { try await model.synchronize() }
        #expect(sessionGets == 1)

        // An earlier expiry, or none at all, never shortens the stored session.
        for reply in [nearing - 1, nil] {
            await model.run { try await model.signOut() }
            sessionExpiry = reply
            await fixture.signIn()
            #expect(model.account?.credentials.expiresAt == nearing)
            #expect(try fixture.revocationCount() == 0)
        }

        // Near its end, the read happens again even though capabilities are already known.
        let before = sessionGets
        model.nextSessionRenewalAt = .distantPast
        sessionExpiry = slid
        await model.run { try await model.synchronize() }
        #expect(sessionGets == before + 1)
        #expect(model.account?.credentials.expiresAt == slid)
    }

    /// A single 429 or 503 used to latch "no features" for the rest of the launch, which silently
    /// turned off lazy transcripts, project sync and recording deletes until the next relaunch.
    @MainActor @Test func aFailedCapabilityReadIsRetriedAndKeepsTheLastKnownFeatures() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        // Near enough to its end that `synchronize` is willing to re-read the session once a day.
        let expiry = (Date().addingTimeInterval(10 * 24 * 60 * 60).timeIntervalSince1970 * 1_000).rounded()
        let credentials = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: expiry)
        let known = AccountFeatures(lazyTranscripts: true, projectSync: true,
                                    recordingDelete: true, scheduleProtection: true)
        let granted: [String: Any] = ["userId": "test-A",
                                      "features": ["lazyTranscripts": true, "projectSync": true,
                                                   "recordingDelete": true, "scheduleProtection": true]]
        var sessionReply = (503, Data(#"{"error":"unavailable"}"#.utf8))
        var sessionGets = 0
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/session"), req.httpMethod == "GET" {
                sessionGets += 1
                return sessionReply
            }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" {
                return (200, try json(["meetings": [], "version": String(repeating: "d", count: 32)]))
            }
            return (404, Data())
        }

        // A busy service on the very first read of a connection leaves the capabilities unknown
        // instead of settling them as "none", so the next ordinary sync asks again and gets them.
        await fixture.signIn()
        #expect(sessionGets == 1 && model.features == AccountFeatures())
        sessionReply = (200, try json(granted))
        await model.run { try await model.synchronize() }
        #expect(sessionGets == 2 && model.features == known)
        await model.run { try await model.synchronize() }
        #expect(sessionGets == 2)

        // Once they are known, a rate limit, a service error or an unreadable body never takes them
        // away: lazy transcripts, project sync and recording deletes keep working.
        for (index, failure) in [(429, Data(#"{"error":"rate_limited"}"#.utf8)),
                                 (503, Data(#"{"error":"unavailable"}"#.utf8)),
                                 (200, Data("not json".utf8))].enumerated() {
            sessionReply = failure
            model.nextSessionRenewalAt = .distantPast
            await model.run { try await model.synchronize() }
            #expect(sessionGets == 3 + index)
            #expect(model.features == known)
            #expect(model.account != nil)
        }

        // A definite answer that carries no features still settles them, so an account that loses a
        // capability does not keep it until relaunch.
        sessionReply = (200, try json(["userId": "test-A"]))
        model.nextSessionRenewalAt = .distantPast
        await model.run { try await model.synchronize() }
        #expect(sessionGets == 6 && model.features == AccountFeatures())
    }

    @MainActor @Test func lazyTranscriptsAreFetchedOnDemandCachedPrivatelyAndEvicted() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let credentials = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: 4_102_444_800_000)
        var meeting = AccountMeeting.draft(title: "Lazy review")
        meeting.revision = 3
        let recorded = AccountRecording(id: UUID().uuidString.lowercased(), status: "completed", transcript: nil,
                                        transcriptAvailable: true, transcriptBytes: 12)
        let imported = AccountRecording(id: UUID().uuidString.lowercased(), status: "completed", transcript: nil,
                                        source: "local-import", transcriptAvailable: true, transcriptBytes: 9)
        let pending = AccountRecording(id: UUID().uuidString.lowercased(), status: "processing", transcript: nil,
                                       transcriptAvailable: false)
        meeting.recordings = [recorded, imported, pending]
        var versionCounter = 0
        var transcriptGets: [(path: String, auth: String?)] = []
        var transcriptStatus: [String: Int] = [:]
        var logouts = 0
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/logout") { logouts += 1; return (204, Data()) }
            if path.hasSuffix("/auth/session") {
                return (200, try json(["userId": "test-A", "features": ["accountDeletion": false, "lazyTranscripts": true]]))
            }
            if path.hasSuffix("/transcript"), req.httpMethod == "GET" {
                transcriptGets.append((path, req.value(forHTTPHeaderField: "Authorization")))
                let rid = path.split(separator: "/").dropLast().last.map(String.init) ?? ""
                let status = transcriptStatus[rid] ?? 200
                if status != 200 { return (status, try json(["error": status == 404 ? "not_found" : "service_unavailable"])) }
                return (200, Data((rid == recorded.id ? "Señora: hola" : "Copied text").utf8))
            }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" {
                versionCounter += 1
                struct Page: Encodable { var meetings: [AccountMeeting]; var version: String }
                return (200, try JSONEncoder().encode(Page(meetings: [meeting], version: String(format: "%032x", versionCounter))))
            }
            return (404, Data())
        }
        await fixture.signIn()
        let account = try #require(model.account)
        let listed = try #require(model.cache.visible.first?.recordings)
        #expect(listed.allSatisfy { $0.transcript == nil })
        #expect(model.transcriptState(meetingId: meeting.id, recording: recorded) == .idle)
        #expect(transcriptGets.isEmpty)

        // Opening the row fetches the text through the injected transport and stores it privately.
        let loaded = await model.loadTranscript(meetingId: meeting.id, recording: recorded)
        #expect(loaded == .loaded("Señora: hola"))
        #expect(model.transcriptState(meetingId: meeting.id, recording: recorded) == .loaded("Señora: hola"))
        #expect(transcriptGets.count == 1)
        #expect(transcriptGets[0].path.hasSuffix("/account/v1/meetings/\(meeting.id)/recordings/\(recorded.id)/transcript"))
        #expect(transcriptGets[0].auth == "Bearer fixture-A")
        let store = AccountTranscriptCache(root: fixture.root, origin: account.origin, userId: account.credentials.userId)
        let cached = store.file(meetingId: meeting.id, recordingId: recorded.id)
        #expect(store.directory.deletingLastPathComponent().standardizedFileURL.path == fixture.root.standardizedFileURL.path)
        #expect(store.directory.lastPathComponent == AccountCalendarCache.partition(account.origin, account.credentials.userId) + ".transcripts")
        #expect(try String(contentsOf: cached, encoding: .utf8) == "Señora: hola")
        let fileMode = try FileManager.default.attributesOfItem(atPath: cached.path)[.posixPermissions] as? Int
        let dirMode = try FileManager.default.attributesOfItem(atPath: store.directory.path)[.posixPermissions] as? Int
        #expect(fileMode == 0o600 && dirMode == 0o700)

        // Held in memory, and read from disk after a restart without another request.
        _ = await model.loadTranscript(meetingId: meeting.id, recording: recorded)
        #expect(transcriptGets.count == 1)
        let offline = URLSessionConfiguration.ephemeral
        offline.protocolClasses = [CalendarFixtureHTTP.self]
        let restarted = AccountAgendaModel(preferences: fixture.prefs, cacheRoot: { fixture.root },
                                           loadVault: { fixture.vault() }, saveVault: { _ in },
                                           transport: URLSession(configuration: offline), packagedOrigin: nil)
        await restarted.run {}
        #expect(await restarted.loadTranscript(meetingId: meeting.id, recording: recorded) == .loaded("Señora: hola"))
        #expect(transcriptGets.count == 1)

        // Errors stay on the row; a retry succeeds. Inline text and text-less recordings never fetch.
        transcriptStatus[imported.id] = 503
        guard case .failed(let message) = await model.loadTranscript(meetingId: meeting.id, recording: imported) else {
            Issue.record("expected failure"); return
        }
        #expect(!message.isEmpty)
        #expect(model.cache.pending.isEmpty && model.account == account)
        transcriptStatus[imported.id] = 404
        guard case .failed = await model.loadTranscript(meetingId: meeting.id, recording: imported, force: true) else {
            Issue.record("expected not found"); return
        }
        transcriptStatus[imported.id] = 200
        #expect(await model.loadTranscript(meetingId: meeting.id, recording: imported, force: true) == .loaded("Copied text"))
        let count = transcriptGets.count
        var inline = recorded
        inline.transcript = "Inline wins"
        #expect(await model.loadTranscript(meetingId: meeting.id, recording: inline) == .loaded("Inline wins"))
        guard case .failed = await model.loadTranscript(meetingId: meeting.id, recording: pending) else {
            Issue.record("expected unavailable"); return
        }
        #expect(transcriptGets.count == count)

        // A recording that leaves the agenda loses its cached text; the others keep theirs.
        meeting.recordings = [imported, pending]
        await model.run { try await model.synchronize() }
        #expect(!FileManager.default.fileExists(atPath: cached.path))
        #expect(model.transcriptState(meetingId: meeting.id, recording: recorded) == .idle)
        #expect(store.load(meetingId: meeting.id, recordingId: imported.id) == "Copied text")
        #expect(model.transcriptState(meetingId: meeting.id, recording: imported) == .loaded("Copied text"))

        // Sign-out removes fetched transcripts but keeps the calendar cache (and its offline queue).
        try model.enqueue(.draft(title: "Queued offline"))
        await model.run { try await model.signOut() }
        #expect(model.account == nil && logouts == 1)
        #expect(!FileManager.default.fileExists(atPath: store.directory.path))
        let calendar = AccountCalendarCache.file(in: fixture.root, origin: account.origin, userId: account.credentials.userId)
        #expect(try AccountCalendarCache.load(from: calendar).pending.count == 1)
        #expect(model.transcriptState(meetingId: meeting.id, recording: imported) == .idle)
        guard case .failed = await model.loadTranscript(meetingId: meeting.id, recording: imported) else {
            Issue.record("expected signed-out failure"); return
        }
    }

    @MainActor @Test func refreshedArchiveReadsNewTextAndWordTimingFromTheCorrectOwner() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let credentials = AccountCredentials(userId: "reader", token: "reader-fixture", expiresAt: 4_102_444_800_000)
        var meeting = AccountMeeting.draft(title: "2017 archive")
        meeting.revision = 1
        var raw = "aaa"
        var structure = #"{"version":1,"localeUsed":"en","segments":[{"start":0,"duration":1,"track":"mic","text":"aaa"}]}"#
        var fetches = 0
        var version = 1
        func publish() {
            meeting.recordings = [AccountRecording(id: meeting.id, status: "completed", transcript: nil, source: "mac-archive",
                                                    transcriptAvailable: true, transcriptBytes: raw.utf8.count,
                                                    sha256: MacArchivePayload.digest(Data(raw.utf8)),
                                                    structuredSHA256: MacArchivePayload.digest(Data(structure.utf8)))]
            version += 1
        }
        publish()
        CalendarFixtureHTTP.reply = { req in
            let path = try #require(req.url?.path)
            if path.hasSuffix("/auth/email/start") { return (200, Data(#"{"challengeId":"example"}"#.utf8)) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer reader-fixture")
            if path.hasSuffix("/auth/session") { return (200, Data(#"{"userId":"reader","features":{"lazyTranscripts":true}}"#.utf8)) }
            if path.hasSuffix("/meetings") {
                struct Page: Encodable { var meetings: [AccountMeeting]; var version: String }
                return (200, try JSONEncoder().encode(Page(meetings: [meeting], version: String(format: "%032x", version))))
            }
            if path.hasSuffix("/transcript") || path.hasSuffix("/transcript-structure") {
                fetches += 1
                return (200, Data((path.hasSuffix("/transcript") ? raw : structure).utf8))
            }
            return (404, Data())
        }
        await fixture.signIn()
        let first = try #require(model.cache.visible.first?.recordings.first)
        #expect(await model.loadTranscript(meetingId: meeting.id, recording: first) == .loaded("aaa"))
        #expect(await model.loadTranscript(meetingId: meeting.id, recording: first, structured: true) == .loaded(structure))
        let original = try #require(model.account)
        let disk = AccountTranscriptCache(root: fixture.root, origin: original.origin, userId: original.credentials.userId)
        structure = structure.replacingOccurrences(of: #""duration":1"#, with: #""duration":2"#)
        publish()
        try await model.synchronize(force: true)
        let timingOnly = try #require(model.cache.visible.first?.recordings.first)
        #expect(model.transcriptState(meetingId: meeting.id, recording: timingOnly) == .loaded("aaa"))
        #expect(model.transcriptState(meetingId: meeting.id, recording: timingOnly, structured: true) == .idle)
        #expect(disk.load(meetingId: meeting.id, recordingId: first.transcriptCacheID(structured: true)) == nil)
        #expect(await model.loadTranscript(meetingId: meeting.id, recording: timingOnly, structured: true) == .loaded(structure))
        raw = "bbb"
        publish()
        try await model.synchronize(force: true)
        let changed = try #require(model.cache.visible.first?.recordings.first)
        #expect(disk.load(meetingId: meeting.id, recordingId: first.transcriptCacheID()) == nil)
        #expect(await model.loadTranscript(meetingId: meeting.id, recording: changed) == .loaded(raw))
        #expect(fetches == 4)
        #expect(try #require(model.account).credentials.userId == "reader")
    }

    @MainActor @Test func deleteAccountWipesThisAccountOnlyAfterTheServiceAcceptsIt() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        var credentials = AccountCredentials(userId: "test-A", token: "fixture-A", expiresAt: 4_102_444_800_000)
        var meeting = AccountMeeting.draft(title: "Private")
        meeting.revision = 1
        meeting.recordings = [AccountRecording(id: UUID().uuidString.lowercased(), status: "completed", transcript: nil,
                                               transcriptAvailable: true)]
        var deletionEnabled = true
        var deleteReply: (Int, [String: Any])? = (403, ["error": "deletion_disabled"])
        var deletes: [(auth: String?, body: [String: Any])] = []
        var logouts: [String?] = []
        var logoutStatus = 204
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
            if path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/logout") {
                logouts.append(req.value(forHTTPHeaderField: "Authorization"))
                return (logoutStatus, logoutStatus == 204 ? Data() : try json(["error": "unavailable"]))
            }
            if path.hasSuffix("/auth/session") {
                return (200, try json(["userId": "test-A", "features": ["accountDeletion": deletionEnabled, "lazyTranscripts": true]]))
            }
            if path.hasSuffix("/account/v1/account/delete") {
                deletes.append((req.value(forHTTPHeaderField: "Authorization"), try requestJSON(req)))
                guard let reply = deleteReply else { throw URLError(.networkConnectionLost) }
                return (reply.0, try json(reply.1))
            }
            if path.hasSuffix("/transcript") { return (200, Data("Private words".utf8)) }
            if path.hasSuffix("/meetings"), req.httpMethod == "GET" {
                struct Page: Encodable { var meetings: [AccountMeeting]; var version: String }
                return (200, try JSONEncoder().encode(Page(meetings: [meeting], version: String(repeating: "c", count: 32))))
            }
            return (404, Data())
        }

        // Without the capability the option is hidden (the view reads `features`).
        deletionEnabled = false
        await fixture.signIn()
        #expect(!model.features.accountDeletion)
        // Queue a revocation for an earlier session of the same user, then sign in again.
        logoutStatus = 503
        await model.run { try await model.signOut() }
        #expect(try fixture.revocationCount() == 1)
        logoutStatus = 204
        deletionEnabled = true
        credentials.token = "fixture-A2"
        logoutStatus = 503
        await fixture.signIn()
        #expect(model.features.accountDeletion)
        let account = try #require(model.account)
        _ = await model.loadTranscript(meetingId: meeting.id, recording: meeting.recordings[0])
        let calendar = AccountCalendarCache.file(in: fixture.root, origin: account.origin, userId: account.credentials.userId)
        let transcripts = AccountTranscriptCache.directory(in: fixture.root, origin: account.origin, userId: account.credentials.userId)
        #expect(FileManager.default.fileExists(atPath: calendar.path))
        #expect(FileManager.default.fileExists(atPath: transcripts.path))
        let logoutsBefore = logouts.count

        // The typed confirmation is checked before any request.
        await #expect(throws: AccountAgendaError.self) { try await model.deleteAccount(confirmation: "delete") }
        #expect(deletes.isEmpty)

        // 403 deletion_disabled, 400, 500 and transport errors: plain message, nothing changes on this Mac.
        for reply in [(403, ["error": "deletion_disabled"]), (400, ["error": "confirmation_required"]),
                      (500, ["error": "service_unavailable"])] as [(Int, [String: Any])] {
            deleteReply = reply
            await model.run { try await model.deleteAccount(confirmation: "DELETE") }
            #expect(model.account == account)
            #expect(!model.message.isEmpty && !model.message.contains("(deletion_disabled)"))
            #expect(FileManager.default.fileExists(atPath: calendar.path))
            #expect(FileManager.default.fileExists(atPath: transcripts.path))
        }
        #expect(model.message == AccountAgendaError.deletionFailed(500, "service_unavailable").localizedDescription)
        deleteReply = (403, ["error": "deletion_disabled"])
        await model.run { try await model.deleteAccount(confirmation: "DELETE") }
        #expect(model.message.contains(PublicUICopy.text("turned off", "desactivada")))
        deleteReply = nil
        await model.run { try await model.deleteAccount(confirmation: "DELETE") }
        #expect(model.account == account && model.canEdit)
        #expect(deletes.count == 5)
        #expect(deletes.allSatisfy { $0.auth == "Bearer fixture-A2" && $0.body as? [String: String] == ["confirmation": "DELETE"] })

        // 202: cache, transcripts and stored sessions for this account go; no revocation is attempted.
        deleteReply = (202, ["status": "deleting"])
        logoutStatus = 204
        await model.run { try await model.deleteAccount(confirmation: "DELETE") }
        #expect(deletes.count == 6)
        #expect(model.account == nil && !model.canEdit && model.cache.visible.isEmpty)
        #expect(model.features == AccountFeatures())
        #expect(!FileManager.default.fileExists(atPath: calendar.path))
        #expect(!FileManager.default.fileExists(atPath: transcripts.path))
        #expect(try fixture.revocationCount() == 0)
        let stored = try #require(fixture.vault())
        let vault = try #require(try JSONSerialization.jsonObject(with: Data(stored.utf8)) as? [String: Any])
        #expect(vault["active"] == nil || vault["active"] is NSNull)
        #expect(logouts.count == logoutsBefore)
        await model.run { try await model.synchronize() }
        #expect(logouts.count == logoutsBefore)
        #expect(!model.message.contains("HTTP"))
    }
}

extension AccountAgendaTests {
    @Test @MainActor func macArchiveRequiresOwnerConsentResumesAfterLostReplyAndKeepsEditsAndDeletes() async throws {
        let f = try SignedInFixture.make(receiveTranscripts: true)
        defer { f.tearDown() }
        let creds = AccountCredentials(userId: "archive-owner", token: "test-archive-owner", expiresAt: 9_999_999_999_999, email: "owner@example.invalid")
        let owner = AccountCalendarCache.partition(f.origin, creds.userId)
        let library = try #require(f.model.transcriptLibrary)
        var stored: [String: AccountMeeting] = [:]
        var puts: [String] = []
        var responses: [String: [String: String]] = [:]
        var lostReply = true
        let unavailable = false
        CalendarFixtureHTTP.reply = { request in
            let url = try #require(request.url)
            if url.path.hasSuffix("/auth/email/start") { return (200, Data(#"{"challengeId":"test"}"#.utf8)) }
            if url.path.hasSuffix("/auth/email/verify") { return (200, try JSONEncoder().encode(creds)) }
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-archive-owner")
            if url.path.hasSuffix("/auth/session") {
                let caps = ["features": ["transcriptArchive": !unavailable, "lazyTranscripts": true]]
                return (200, try JSONSerialization.data(withJSONObject: caps))
            }
            if url.path.hasSuffix("/meetings") {
                return (200, try JSONEncoder().encode(["meetings": Array(stored.values)]))
            }
            guard url.path.contains("/transcript-archive/"), request.httpMethod == "PUT" else {
                Issue.record("unexpected fixture request"); return (404, Data())
            }
            let id = url.lastPathComponent
            puts.append(id)
            let body = try requestJSON(request)
            #expect(body["consent"] as? Bool == true)
            let text = try #require(body["transcript"] as? String)
            let structure = try #require(body["structuredTranscript"] as? String)
            #expect(text.contains("Speaker 2") && !structure.contains("private-provider-id"))
            let sha = MacArchivePayload.digest(Data(text.utf8)), digest = MacArchivePayload.digest(Data(structure.utf8))
            let ack = ["recordingId": id, "meetingId": id, "sha256": sha, "structuredSHA256": digest]
            if let previous = responses[id], previous != ack {
                let base = body["previous"] as? [String: String]
                if base?["sha256"] != previous["sha256"] || base?["structuredSHA256"] != previous["structuredSHA256"] {
                    return (409, Data(#"{"error":"archive_conflict"}"#.utf8))
                }
            }
            responses[id] = ack
            var meeting = AccountMeeting.draft(id: id, title: try #require(body["title"] as? String))
            meeting.kind = "capture"
            meeting.recordings = [.init(id: id, status: "completed", transcript: nil, source: "mac-archive", transcriptAvailable: true, transcriptBytes: text.utf8.count)]
            meeting.recordings[0].sha256 = sha
            meeting.recordings[0].structuredSHA256 = digest
            stored[id] = meeting
            if lostReply { lostReply = false; throw URLError(.networkConnectionLost) }
            return (200, try JSONSerialization.data(withJSONObject: ack))
        }

        func recording(_ title: String, owner: String?, source: String = "synthetic", completed: Bool = true) throws -> RecordingSession {
            let event = LocalCaptureEvent(adHocTitle: title).unifiedEvent
            var session = RecordingSession(event: event, notePath: nil)
            session.folderPath = UUID().uuidString
            session.captureOwnerPartition = owner
            session.state = .completed
            // The old manifest is stale; the canonical finished transcript is authoritative.
            session.transcriptStatus = .failed
            session.endedAt = session.startedAt.addingTimeInterval(10)
            try FileManager.default.createDirectory(at: session.folderURL(in: library.root), withIntermediateDirectories: true)
            try session.persist(in: library.root)
            let transcript = Transcript(sessionID: session.id, localeUsed: "en", segments: [
                .init(start: 2, duration: 1, text: "Synthetic text for " + title, track: "mic", speaker: 1)
            ], status: completed ? .completed : .pending, source: source,
                                        words: [.init(word: "Synthetic", punctuatedWord: nil, start: 2, end: 2.3, confidence: 0.9)])
            try JSONEncoder().encode(transcript).write(to: session.transcriptFileURL(in: library.root), options: .atomic)
            return session
        }
        let first = try recording("First", owner: owner)
        let id = first.id.uuidString.lowercased()
        _ = try recording("Other owner", owner: "different")
        _ = try recording("Unclaimed", owner: nil)
        _ = try recording("Delivered", owner: owner, source: "account-service/test-provider")
        _ = try recording("Unfinished", owner: owner, completed: false)
        let original = try Data(contentsOf: first.transcriptFileURL(in: library.root))
        await f.signIn()
        let review = try await f.model.reviewMacArchive()
        #expect(review.eligible == 1 && review.unfinished == 1 && puts.isEmpty)
        let wrong = AccountConnection(origin: f.origin, credentials: .init(userId: "wrong", token: "wrong", expiresAt: 9_999_999_999_999))
        #expect(throws: AccountAgendaError.self) { try f.model.confirmMacArchive(MacArchiveReview(account: wrong, ids: [id], unfinished: 0)) }
        try f.model.confirmMacArchive(review)
        try await f.model.synchronize()
        #expect(puts == [id] && f.model.cache.macTranscriptArchive?.pending == 1)
        #expect(f.model.archiveLastError != nil)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CalendarFixtureHTTP.self]
        let reopened = AccountAgendaModel(preferences: f.prefs, cacheRoot: { f.root }, loadVault: { f.vault() },
                                         saveVault: { _ in }, transport: URLSession(configuration: config), packagedOrigin: nil,
                                         transcriptLibrary: AccountTranscriptLibrary(root: library.root))
        await reopened.run { try await reopened.synchronize() }
        #expect(puts == [id, id] && stored.count == 1)
        #expect(reopened.cache.macTranscriptArchive?.receipts[id]?.status == .synced)
        #expect(try Data(contentsOf: first.transcriptFileURL(in: library.root)) == original)
        try await reopened.synchronize()
        #expect(puts.count == 2)
        // A move or replacement can leave the active file briefly unavailable. The
        // visible count drops, but a later changed transcript still has a safe CAS base.
        try FileManager.default.moveItem(at: first.transcriptFileURL(in: library.root),
                                         to: f.root.appendingPathComponent("saved-synthetic-transcript.json"))
        try await reopened.synchronize()
        #expect(reopened.cache.macTranscriptArchive?.visibleReceipts.isEmpty == true)
        #expect(reopened.cache.macTranscriptArchive?.receipts[id]?.sha256 == responses[id]?["sha256"])
        var revised = try JSONDecoder().decode(Transcript.self, from: original)
        revised.segments[0].text = "An edited version retained on the Mac."
        try JSONEncoder().encode(revised).write(to: first.transcriptFileURL(in: library.root), options: .atomic)
        lostReply = true
        await reopened.completedMacTranscriptDidChange()
        #expect(puts.count == 3 && reopened.cache.macTranscriptArchive?.pending == 1)
        try await reopened.synchronize()
        #expect(puts.count == 4 && reopened.cache.macTranscriptArchive?.receipts[id]?.status == .synced)
        #expect(responses[id]?["sha256"] == MacArchivePayload.digest(Data(revised.speakerLabeledText.utf8)))
        responses[id]?["sha256"] = String(repeating: "f", count: 64)
        stored[id]?.recordings[0].sha256 = responses[id]?["sha256"]
        revised.segments[0].text = "Competing change retained on Mac."
        try JSONEncoder().encode(revised).write(to: first.transcriptFileURL(in: library.root), options: .atomic)
        try await reopened.synchronize()
        #expect(puts.count == 5 && reopened.cache.macTranscriptArchive?.receipts[id]?.status == .changed)
        try reopened.pauseMacArchive(account: review.account)
        let second = try recording("Second", owner: owner)
        await reopened.completedMacTranscriptDidChange()
        #expect(puts.count == 5)
        stored.removeValue(forKey: id)
        try reopened.confirmMacArchive(review)
        try await reopened.synchronize()
        #expect(reopened.cache.macTranscriptArchive?.receipts[id]?.status == .removed)
        #expect(puts == [id, id, id, id, id, second.id.uuidString.lowercased()])
        try #require(stored.count == 1)
    }
}

extension AccountAgendaTests {
    @Test @MainActor func boundedArchiveUploadResumesAtTheFirstUnconfirmedPart() async throws {
        let f = try SignedInFixture.make()
        defer { f.tearDown() }
        let owner = AccountConnection(origin: f.origin, credentials: .init(userId: "owner", token: "test-archive", expiresAt: 9_999_999_999_999))
        let id = UUID().uuidString.lowercased()
        let text = String(repeating: "é🟩", count: 500)
        let transcript = Transcript(sessionID: UUID(), localeUsed: "es", segments: (0..<90).map {
            .init(start: Double($0), duration: 1, text: text, track: "mic")
        }, status: .completed, source: "local")
        let payload = try MacArchivePayload(transcript)
        let transfer = try #require(MacArchiveParts(payload))
        var beginCount = 0, partRequests = 0
        var accepted: [(String, String)] = []
        var lost = false
        var stagingConflict = true
        CalendarFixtureHTTP.reply = { req in
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer test-archive")
            let url = try #require(req.url)
            #expect(url.path.contains("/transcript-archive/\(id)/uploads/"))
            let body = try requestJSON(req)
            if url.path.hasSuffix("/commit") {
                #expect(body.isEmpty && req.httpMethod == "POST" && accepted.count == transfer.parts.count)
                #expect(accepted.filter { $0.0 == "text" }.map { $0.1 }.joined() == payload.text)
                #expect(accepted.filter { $0.0 != "text" }.map { $0.1 }.joined() == payload.structure)
                return (200, try JSONEncoder().encode(["meetingId":id, "recordingId":id, "sha256":payload.digest, "structuredSHA256":payload.structuredDigest]))
            }
            if url.path.contains("/parts/") {
                let part = try #require(Int(url.lastPathComponent))
                #expect(part == accepted.count)
                if part == 1 && stagingConflict {
                    stagingConflict = false
                    return (409, Data(#"{"error":"archive_part_out_of_order"}"#.utf8))
                }
                accepted.append((try #require(body["type"] as? String), try #require(body["data"] as? String)))
                partRequests += 1
                if part == 2 && !lost { lost = true; throw URLError(.networkConnectionLost) }
            } else {
                beginCount += 1
                #expect(body["transcript"] == nil && body["structuredTranscript"] == nil)
                #expect(body["structuredBytes"] as? Int == payload.structure.utf8.count)
            }
            return (200, try JSONEncoder().encode(["nextPart": accepted.count]))
        }
        func upload() async throws -> MacArchiveAcknowledgment {
            try await transfer.upload(payload: payload, body: ["consent": true, "transcript": payload.text, "structuredTranscript": payload.structure],
                                      path: "transcript-archive/" + id, account: owner, api: f.model.api(f.origin), validateOwner: {})
        }
        await #expect(throws: MacArchiveStagingRetry.self) { _ = try await upload() }
        #expect(accepted.count == 1)
        await #expect(throws: (any Error).self) { _ = try await upload() }
        #expect(accepted.count == 3)
        let ack = try await upload()
        #expect(beginCount == 3 && partRequests == transfer.parts.count && ack.sha256 == payload.digest)
    }

    // MARK: - Account-picker sign-in (ADR 0012 revision 3, I1)

    @Test @MainActor func browserCallbackIsAcceptedOnlyForThePendingAttempt() {
        // Vector computed outside Swift:
        //   printf '%s' poll-token-abc | shasum -a 256 | cut -d' ' -f1 | xxd -r -p \
        //     | base64 | tr '+/' '-_' | tr -d '=' | cut -c1-16
        let token = "poll-token-abc"
        let ref = "Sz9LVxxag3tXMxrP"
        #expect(AccountBrowserCallback.reference(for: token) == ref)
        // base64url: no '+', '/' or padding ever reaches a query string.
        #expect(!ref.contains("+") && !ref.contains("/") && !ref.contains("="))

        func code(_ raw: String, token: String = token) -> String? {
            URL(string: raw).flatMap { AccountBrowserCallback.code(from: $0, pollToken: token) }
        }
        #expect(code("halle-auth://return?code=12345678&ref=\(ref)") == "12345678")
        #expect(code("halle-auth://return?ref=\(ref)&code=12345678") == "12345678")

        let rejected = [
            "halle-auth://return?code=12345678",                       // no ref at all
            "halle-auth://return?code=12345678&ref=",                  // empty ref
            "halle-auth://return?code=12345678&ref=\(ref)x",           // longer
            "halle-auth://return?code=12345678&ref=\(ref.dropLast())", // shorter
            "halle-auth://return?code=12345678&ref=AAAAAAAAAAAAAAAA",  // another attempt's ref
            "halle-auth://return?code=1234567&ref=\(ref)",             // seven digits
            "halle-auth://return?code=123456789&ref=\(ref)",           // nine digits
            "halle-auth://return?code=1234567a&ref=\(ref)",            // not digits
            "https://return/?code=12345678&ref=\(ref)",                // another scheme
            "halle-auth://finish?code=12345678&ref=\(ref)",            // another host
            "halle-auth://return",                                     // no query
        ]
        for raw in rejected { #expect(code(raw) == nil, "accepted \(raw)") }
        // A callback meant for a different attempt is never this attempt's.
        #expect(code("halle-auth://return?code=12345678&ref=\(ref)", token: "other-token") == nil)
    }

    @Test @MainActor func eachProviderPinsItsOwnAuthorizationEndpoint() {
        func url(_ raw: String) -> URL { URL(string: raw)! }
        #expect(AccountSignInProvider.google.accepts(url("https://accounts.google.com/o/oauth2/v2/auth?state=s")))
        #expect(AccountSignInProvider.microsoft.accepts(url("https://login.microsoftonline.com/common/oauth2/v2.0/authorize?state=s")))
        // Neither provider accepts the other's endpoint, so a service answering
        // the wrong one never opens a picker.
        #expect(!AccountSignInProvider.google.accepts(url("https://login.microsoftonline.com/common/oauth2/v2.0/authorize")))
        #expect(!AccountSignInProvider.microsoft.accepts(url("https://accounts.google.com/o/oauth2/v2/auth")))
        for raw in ["http://login.microsoftonline.com/common/oauth2/v2.0/authorize",
                    "https://login.microsoftonline.com:8443/common/oauth2/v2.0/authorize",
                    "https://user:secret@login.microsoftonline.com/common/oauth2/v2.0/authorize",
                    "https://login.microsoftonline.com/common/oauth2/v2.0/authorize/extra",
                    "https://login.microsoftonline.com.example.invalid/common/oauth2/v2.0/authorize",
                    "https://login.microsoftonline.com/"] {
            #expect(!AccountSignInProvider.microsoft.accepts(url(raw)), "accepted \(raw)")
        }
    }

    @Test @MainActor func advertisedMethodsDefaultMicrosoftOffAndOrderTheButtons() throws {
        func methods(_ json: String) throws -> AccountSignInMethods {
            try JSONDecoder().decode(AccountSignInMethods.self, from: Data(json.utf8))
        }
        // Today's service does not mention Microsoft; decoding must not fail,
        // and the button must not appear.
        let current = try methods(#"{"google":true,"email":true}"#)
        #expect(current == .init(google: true, email: true, microsoft: false))
        #expect(current.browserProviders(staging: false) == [.google])
        let both = try methods(#"{"google":true,"email":true,"microsoft":true}"#)
        #expect(both.browserProviders(staging: false) == [.google, .microsoft])
        // The staging mailbox is the point of that service: no provider buttons.
        #expect(both.browserProviders(staging: true).isEmpty)
        let microsoftOnly = try methods(#"{"google":false,"email":false,"microsoft":true}"#)
        #expect(microsoftOnly.browserProviders(staging: false) == [.microsoft])
    }

    @MainActor @Test func browserSignInAsksForTheProviderAndFinishesWithoutATypedCode() async throws {
        let auth = FakeWebAuth()
        let fixture = try SignedInFixture.make(webAuth: auth)
        defer { fixture.tearDown() }
        let model = fixture.model
        var starts: [[String: Any]] = []
        var finishes: [[String: Any]] = []
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/browser/start") {
                starts.append(try requestJSON(req))
                return (200, try JSONSerialization.data(withJSONObject: [
                    "url": "https://login.microsoftonline.com/common/oauth2/v2.0/authorize?state=s",
                    "pollToken": "poll-xyz"]))
            }
            if path.hasSuffix("/auth/browser/finish") {
                finishes.append(try requestJSON(req))
                return (200, try JSONEncoder().encode(AccountCredentials(
                    userId: "user-1", token: "tok-1",
                    expiresAt: Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000, email: "a@example.invalid")))
            }
            return (404, Data())
        }

        await model.run { try await model.startBrowserSignIn(.microsoft) }
        #expect(starts.count == 1)
        #expect(starts[0]["provider"] as? String == "microsoft")
        #expect(starts[0]["returnTo"] as? String == "mac")
        #expect(model.waitingForBrowser && model.browserSessionOpen && model.browserProvider == .microsoft)
        #expect(auth.opened.count == 1)
        // `run` must not be held for the browser trip, or the code field and
        // Cancel would be disabled for as long as the user takes.
        #expect(!model.busy)

        let ref = AccountBrowserCallback.reference(for: "poll-xyz")
        auth.deliver(URL(string: "halle-auth://return?code=87654321&ref=\(ref)")!)
        // The finish runs in a task the callback spawned; wait for the whole
        // run, synchronisation included, or its requests outlive the fixture.
        for _ in 0..<2000 where model.account == nil || model.busy { await Task.yield() }
        #expect(finishes.count == 1)
        #expect(finishes[0]["confirmationCode"] as? String == "87654321")
        #expect(finishes[0]["pollToken"] as? String == "poll-xyz")
        #expect(model.account?.credentials.userId == "user-1")
        // A finished attempt leaves nothing behind.
        #expect(!model.waitingForBrowser && !model.browserSessionOpen && model.confirmationCode.isEmpty)
    }

    @MainActor @Test func aCancelledOrMismatchedCallbackKeepsTheAttemptAndTheTypedCode() async throws {
        let auth = FakeWebAuth()
        let fixture = try SignedInFixture.make(webAuth: auth)
        defer { fixture.tearDown() }
        let model = fixture.model
        var finishes = 0
        var probes = 0
        var probeStatus = 202
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("/auth/browser/start") {
                return (200, try JSONSerialization.data(withJSONObject: [
                    "url": "https://accounts.google.com/o/oauth2/v2/auth?state=s", "pollToken": "poll-xyz"]))
            }
            if path.hasSuffix("/auth/browser/finish") {
                // A probe carries no code; a real finish does.
                if (try requestJSON(req))["confirmationCode"] == nil {
                    probes += 1
                    return (probeStatus, probeStatus == 202
                        ? try JSONSerialization.data(withJSONObject: ["status": "pending"])
                        : Data(#"{"error":"google_denied"}"#.utf8))
                }
                finishes += 1
                return (202, try JSONSerialization.data(withJSONObject: ["status": "pending"]))
            }
            return (404, Data())
        }

        // Dismissed window: no callback. The service is asked once whether the
        // attempt was refused — it was not — and the attempt survives, so the
        // code the browser displayed is still worth something.
        await model.run { try await model.startBrowserSignIn(.google) }
        auth.deliver(nil)
        for _ in 0..<2000 where probes == 0 || model.busy { await Task.yield() }
        #expect(model.waitingForBrowser && !model.browserSessionOpen)
        #expect(probes == 1 && finishes == 0)
        // No status line of its own: the view carries the fallback text, and a
        // duplicate here would print under the controls as well.
        #expect(model.message.isEmpty)
        model.confirmationCode = "12345678"
        await model.run { try await model.finishGoogle() }
        #expect(finishes == 1 && model.waitingForBrowser)

        // A callback carrying another attempt's ref is not this attempt's: it
        // is never finished with, and the code in it is never adopted.
        model.resetChallenge()
        await model.run { try await model.startBrowserSignIn(.google) }
        let probesBefore = probes
        auth.deliver(URL(string: "halle-auth://return?code=11111111&ref=AAAAAAAAAAAAAAAA")!)
        for _ in 0..<2000 where probes == probesBefore || model.busy { await Task.yield() }
        #expect(finishes == 1 && model.waitingForBrowser && model.confirmationCode != "11111111")

        // Refused on the provider's own page: that page never redirects, so the
        // only way to learn it is to ask. The attempt ends rather than asking
        // for a code the user was never shown.
        model.resetChallenge()
        await model.run { try await model.startBrowserSignIn(.google) }
        probeStatus = 403
        auth.deliver(nil)
        for _ in 0..<2000 where model.waitingForBrowser || model.busy { await Task.yield() }
        #expect(!model.waitingForBrowser && model.browserProvider == nil)
        #expect(model.message == AccountAgendaError.response(403, "google_denied").localizedDescription)
        probeStatus = 202

        // Cancel ends the session and the attempt together.
        await model.run { try await model.startBrowserSignIn(.google) }
        let before = auth.cancels
        model.resetChallenge()
        #expect(auth.cancels == before + 1 && !model.waitingForBrowser && model.browserProvider == nil)
    }

    @MainActor @Test func aSessionThatCannotOpenFallsBackToTheBrowserThenGivesUp() async throws {
        let auth = FakeWebAuth()
        auth.startSucceeds = false
        var opened: [URL] = []
        var openResult = true
        let fixture = try SignedInFixture.make(openURL: { opened.append($0); return openResult }, webAuth: auth)
        defer { fixture.tearDown() }
        let model = fixture.model
        var authURL = "https://accounts.google.com/o/oauth2/v2/auth?state=s"
        CalendarFixtureHTTP.reply = { req in
            if req.url!.path.hasSuffix("/auth/browser/start") {
                return (200, try JSONSerialization.data(withJSONObject: ["url": authURL, "pollToken": "poll-1"]))
            }
            return (404, Data())
        }
        // A session that refuses to open falls back to the system browser, and
        // the typed code then carries the attempt as it always did.
        await model.run { try await model.startBrowserSignIn(.google) }
        #expect(model.waitingForBrowser && !model.browserSessionOpen)
        #expect(opened.count == 1 && auth.opened.isEmpty)

        // Neither opens: nothing was shown, so no attempt is left pending and
        // the user is not asked for a code that does not exist.
        model.resetChallenge()
        openResult = false
        await model.run { try await model.startBrowserSignIn(.google) }
        #expect(!model.waitingForBrowser && model.browserProvider == nil)
        #expect(model.message == AccountAgendaError.browser.localizedDescription)

        // A provider URL the service should never have sent opens nothing.
        model.resetChallenge()
        openResult = true
        authURL = "https://accounts.google.com/o/oauth2/v2/auth"
        await model.run { try await model.startBrowserSignIn(.microsoft) }
        #expect(!model.waitingForBrowser && opened.count == 2)
        #expect(model.message == AccountAgendaError.browser.localizedDescription)
    }

    // MARK: - Share links (ADR 0012, S6a)

    @MainActor @Test func shareLinksNeedTheFeatureAndCarryTheDurationAndTimeZone() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let meeting = UUID().uuidString.lowercased()
        let recording = UUID().uuidString.lowercased()
        let share = UUID().uuidString.lowercased()
        var posts: [[String: Any]] = []
        var paths: [String] = []
        var methods: [String] = []
        let credentials = AccountCredentials(userId: "synthetic", token: "synthetic-token", expiresAt: 9_999_999_999_999)
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("auth/email/start") { return (200, Data(#"{"challengeId":"test"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/session") {
                return (200, try JSONSerialization.data(withJSONObject: ["features": ["shareLinks": true]]))
            }
            if path.contains("/shares") {
                paths.append(path)
                methods.append(req.httpMethod ?? "")
                switch req.httpMethod {
                case "POST":
                    posts.append(try requestJSON(req))
                    return (200, try JSONSerialization.data(withJSONObject: [
                        "shareId": share, "url": "https://calendar.example.invalid/s/secret-token",
                        "expiresAt": 1_798_970_400_000]))
                case "GET":
                    return (200, try JSONSerialization.data(withJSONObject: [
                        "shares": [["shareId": share, "createdAt": 1_796_378_400_000,
                                    "expiresAt": 1_798_970_400_000]]]))
                default:
                    return (204, Data())
                }
            }
            return (200, try JSONSerialization.data(withJSONObject: ["meetings": [], "projects": []]))
        }

        // Before there is a session — and on any service that does not offer
        // the feature — nothing is attempted, so an older coordinator is never
        // sent a route it does not have.
        #expect(!model.features.shareLinks)
        await #expect(throws: AccountAgendaError.self) {
            try await model.createShareLink(meetingId: meeting, recordingId: recording)
        }
        #expect(paths.isEmpty)

        await fixture.signIn()
        #expect(model.features.shareLinks)

        let created = try await model.createShareLink(meetingId: meeting, recordingId: recording, duration: .quarter)
        #expect(posts.count == 1)
        #expect(posts[0]["expiresInDays"] as? Int == 90)
        // The share page prints times, so it is told whose clock to print them in.
        #expect(posts[0]["timeZone"] as? String == TimeZone.current.identifier)
        #expect(paths[0] == "/account/v1/meetings/\(meeting)/recordings/\(recording)/shares")
        #expect(created.url.absoluteString == "https://calendar.example.invalid/s/secret-token")

        // The URL exists once on the wire and is kept, so Copiar enlace works later.
        let store = try model.shareLinkStore()
        #expect(store.url(meetingId: meeting, recordingId: recording, shareId: share) == created.url)

        let listed = try await model.shareLinks(meetingId: meeting, recordingId: recording)
        #expect(listed.count == 1 && listed[0].shareId == share && listed[0].isActive(now: .init(timeIntervalSince1970: 1_796_378_401)))

        try await model.revokeShareLink(meetingId: meeting, recordingId: recording, shareId: share)
        #expect(methods.last == "DELETE")
        #expect(paths.last == "/account/v1/meetings/\(meeting)/recordings/\(recording)/shares/\(share)")
        // A revoked link's URL is worthless and does not outlive it.
        #expect(store.url(meetingId: meeting, recordingId: recording, shareId: share) == nil)

        // Signing out takes every remaining URL with it.
        try await model.createShareLink(meetingId: meeting, recordingId: recording)
        #expect(store.url(meetingId: meeting, recordingId: recording, shareId: share) != nil)
        await model.run { try await model.signOut() }
        #expect(store.url(meetingId: meeting, recordingId: recording, shareId: share) == nil)
    }

    @MainActor @Test func revokingAcceptsAnyPathSafeShareIdAndTreatsAGoneLinkAsOff() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let meeting = UUID().uuidString.lowercased()
        let recording = UUID().uuidString.lowercased()
        // The contract does not say a share id is a UUID; refusing anything
        // else would make Desactivar fail without ever reaching the service.
        let share = "sh_7Bq-ZZ01"
        var deletePaths: [String] = []
        var status = 204
        let credentials = AccountCredentials(userId: "synthetic", token: "synthetic-token", expiresAt: 9_999_999_999_999)
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("auth/email/start") { return (200, Data(#"{"challengeId":"test"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/session") { return (200, Data(#"{"features":{"shareLinks":true}}"#.utf8)) }
            if req.httpMethod == "DELETE" {
                deletePaths.append(path)
                return (status, status == 204 ? Data() : Data(#"{"error":"not_found"}"#.utf8))
            }
            return (200, try JSONSerialization.data(withJSONObject: ["meetings": [], "projects": []]))
        }
        await fixture.signIn()
        let store = try model.shareLinkStore()
        let url = URL(string: "https://calendar.example.invalid/s/secret")!
        try store.remember(url, meetingId: meeting, recordingId: recording, shareId: share)

        try await model.revokeShareLink(meetingId: meeting, recordingId: recording, shareId: share)
        #expect(deletePaths == ["/account/v1/meetings/\(meeting)/recordings/\(recording)/shares/\(share)"])
        #expect(store.url(meetingId: meeting, recordingId: recording, shareId: share) == nil)

        // Already revoked elsewhere, or expired since the list was read: the
        // link is off, which is what was asked for, so the row clears.
        try store.remember(url, meetingId: meeting, recordingId: recording, shareId: share)
        for gone in [404, 410] {
            status = gone
            try store.remember(url, meetingId: meeting, recordingId: recording, shareId: share)
            try await model.revokeShareLink(meetingId: meeting, recordingId: recording, shareId: share)
            #expect(store.url(meetingId: meeting, recordingId: recording, shareId: share) == nil, "kept URL after \(gone)")
        }

        // Anything that could escape its path segment is refused before a request.
        status = 204
        let before = deletePaths.count
        for bad in ["../other", "a/b", "sh id", "", String(repeating: "x", count: 129)] {
            await #expect(throws: AccountAgendaError.self) {
                try await model.revokeShareLink(meetingId: meeting, recordingId: recording, shareId: bad)
            }
        }
        #expect(deletePaths.count == before)
    }

    @MainActor @Test func aLocalRecordingOffersALinkOnlyWhileItsArchivedCopyExists() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let session = UUID()
        let meeting = UUID().uuidString.lowercased()
        let recording = UUID().uuidString.lowercased()
        let credentials = AccountCredentials(userId: "synthetic", token: "synthetic-token", expiresAt: 9_999_999_999_999)
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("auth/email/start") { return (200, Data(#"{"challengeId":"test"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/session") { return (200, Data(#"{"features":{}}"#.utf8)) }
            return (200, try JSONSerialization.data(withJSONObject: ["meetings": [], "projects": []]))
        }
        await fixture.signIn()

        func receipt(_ status: MacTranscriptArchiveState.Receipt.Status,
                     meetingId: String?, recordingId: String?) -> MacTranscriptArchiveState.Receipt {
            .init(title: "t", stamp: MacArchiveStamp(fixture.root), status: status, sha256: nil,
                  structuredSHA256: nil, meetingId: meetingId, recordingId: recordingId)
        }
        func publish(_ receipt: MacTranscriptArchiveState.Receipt?, meetings: [AccountMeeting]) throws {
            var cache = model.cache
            cache.meetings = meetings
            var archive = MacTranscriptArchiveState()
            if let receipt { archive.receipts = [session.uuidString.lowercased(): receipt] }
            cache.macTranscriptArchive = archive
            try model.update(cache)
        }
        var row = AccountMeeting.draft(id: meeting, title: "Reunión")
        row.recordings = [AccountRecording(id: recording, status: "ready")]

        // No archive receipt at all: nothing on the service to point at.
        try publish(nil, meetings: [row])
        #expect(model.archivedShareTarget(for: session) == nil)

        // Published and still present: the link publishes what is on screen.
        try publish(receipt(.synced, meetingId: meeting, recordingId: recording), meetings: [row])
        #expect(model.archivedShareTarget(for: session) == AccountShareTarget(meetingId: meeting, recordingId: recording))

        // Edited since it was published, or never finished: not the same text.
        try publish(receipt(.changed, meetingId: meeting, recordingId: recording), meetings: [row])
        #expect(model.archivedShareTarget(for: session) == nil)

        // The meeting was deleted on the service, or the recording is gone.
        var deleted = row
        deleted.deleted = true
        try publish(receipt(.synced, meetingId: meeting, recordingId: recording), meetings: [deleted])
        #expect(model.archivedShareTarget(for: session) == nil)
        var emptied = row
        emptied.recordings = []
        try publish(receipt(.synced, meetingId: meeting, recordingId: recording), meetings: [emptied])
        #expect(model.archivedShareTarget(for: session) == nil)
    }

    // MARK: - Meeting photos (ADR 0012, P1)

    @MainActor @Test func photoUploadsCarryTheirMetadataAndSurviveTheRightFailures() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let meeting = UUID().uuidString.lowercased()
        var puts: [URLRequest] = []
        var putBodies: [Data] = []
        var putStatus = 200
        var putThrows = false
        var deleteStatus = 204
        var photoBytes = Data([0xff, 0xd8, 0xff, 0x01, 0x02])
        let credentials = AccountCredentials(userId: "synthetic", token: "synthetic-token", expiresAt: 9_999_999_999_999)
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("auth/email/start") { return (200, Data(#"{"challengeId":"test"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/session") { return (200, Data(#"{"features":{"meetingPhotos":true}}"#.utf8)) }
            guard path.contains("/photos/") else {
                return (200, try JSONSerialization.data(withJSONObject: ["meetings": [], "projects": []]))
            }
            switch req.httpMethod {
            case "PUT":
                if putThrows { throw URLError(.notConnectedToInternet) }
                puts.append(req)
                putBodies.append(Data((try? requestRawBody(req)) ?? Data()))
                return (putStatus, putStatus == 200
                    ? Data(#"{"photo":{"id":"p1","contentType":"image/jpeg","bytes":5,"createdAt":1796378400000}}"#.utf8)
                    : Data(#"{"error":"photo_too_large"}"#.utf8))
            case "DELETE":
                return (deleteStatus, deleteStatus == 204 ? Data() : Data(#"{"error":"not_found"}"#.utf8))
            default:
                return (200, photoBytes)
            }
        }
        await fixture.signIn()
        #expect(model.features.meetingPhotos)

        let encoded = EncodedMeetingPhoto(data: photoBytes, width: 2560, height: 1440, quality: 0.85)
        let pending = try model.queueMeetingPhoto(encoded, meetingId: meeting, fileName: "IMG_0001.HEIC")
        #expect(model.pendingPhotos.map(\.id) == [pending.id])

        // A failure with no answer at all is the case the retry exists for, so
        // it must leave a reason behind rather than an endless spinner.
        putThrows = true
        await #expect(throws: (any Error).self) { try await model.uploadPendingPhoto(pending) }
        #expect(model.pendingPhotos.first?.lastError != nil && model.pendingPhotos.first?.attempts == 1)
        #expect(puts.isEmpty)

        putThrows = false
        try await model.uploadPendingPhoto(pending)
        let put = try #require(puts.first)
        #expect(put.url?.path == "/account/v1/meetings/\(meeting)/photos/\(pending.id)")
        #expect(put.value(forHTTPHeaderField: "Content-Type") == "image/jpeg")
        #expect(put.value(forHTTPHeaderField: "X-Halle-Width") == "2560")
        #expect(put.value(forHTTPHeaderField: "X-Halle-Height") == "1440")
        #expect(put.value(forHTTPHeaderField: "X-Halle-Source") == "mac")
        #expect(putBodies.first == photoBytes)
        // Accepted: off the queue, so a later drain cannot send it again.
        #expect(model.pendingPhotos.isEmpty)

        // A refusal the service will repeat is not retried for ever.
        let doomed = try model.queueMeetingPhoto(encoded, meetingId: meeting, fileName: "big.jpg")
        putStatus = 413
        await #expect(throws: (any Error).self) { try await model.uploadPendingPhoto(doomed) }
        #expect(model.pendingPhotos.isEmpty, "a permanent refusal stayed queued")

        // A transient one is kept, with its reason.
        let later = try model.queueMeetingPhoto(encoded, meetingId: meeting, fileName: "again.jpg")
        putStatus = 503
        await #expect(throws: (any Error).self) { try await model.uploadPendingPhoto(later) }
        #expect(model.pendingPhotos.map(\.id) == [later.id])
        #expect(model.pendingPhotos.first?.lastError != nil)
        model.discardPendingPhoto(later.id)
        #expect(model.pendingPhotos.isEmpty)

        // Fetching: the service states the size, and bytes that disagree are
        // not the photo.
        let photo = AccountMeetingPhoto(id: "p1", contentType: "image/jpeg", bytes: photoBytes.count)
        let file = try await model.meetingPhotoFile(meetingId: meeting, photo: photo)
        #expect(file.pathExtension == "jpg")
        #expect(try Data(contentsOf: file) == photoBytes)
        // Cached: a second read does not fetch, so a changed answer is ignored.
        photoBytes = Data([0xff, 0xd8, 0xff, 0x09])
        #expect(try await model.meetingPhotoFile(meetingId: meeting, photo: photo) == file)

        let wrong = AccountMeetingPhoto(id: "p2", contentType: "image/jpeg", bytes: 999)
        await #expect(throws: AccountAgendaError.self) {
            _ = try await model.meetingPhotoFile(meetingId: meeting, photo: wrong)
        }

        // Deleting drops the cached bytes, and an already-deleted photo is not
        // an error: it is the state that was asked for.
        try await model.deleteMeetingPhoto(meetingId: meeting, photo: photo)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        deleteStatus = 404
        try await model.deleteMeetingPhoto(meetingId: meeting, photo: photo)
    }

    @MainActor @Test func queueingCountsTheCapAndBindsEachIdToOneSetOfBytes() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        let credentials = AccountCredentials(userId: "synthetic", token: "synthetic-token", expiresAt: 9_999_999_999_999)
        var uploads = 0
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("auth/email/start") { return (200, Data(#"{"challengeId":"test"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/session") { return (200, Data(#"{"features":{"meetingPhotos":true}}"#.utf8)) }
            if path.contains("/photos/"), req.httpMethod == "PUT" {
                uploads += 1
                return (200, Data(#"{"photo":{"id":"p1","contentType":"image/jpeg","bytes":4}}"#.utf8))
            }
            return (200, try JSONSerialization.data(withJSONObject: ["meetings": [], "projects": []]))
        }
        await fixture.signIn()
        let meeting = UUID().uuidString.lowercased()
        let other = UUID().uuidString.lowercased()
        let encoded = EncodedMeetingPhoto(data: Data([0xff, 0xd8, 0xff, 0x01]), width: 1200, height: 900, quality: 0.85)

        // The cap is counted at enqueue, so nothing that got through the
        // chooser's own check can push the meeting past it.
        //
        // Each photo is uploaded as it is queued, which is what the strip does:
        // an accepted photo leaves the outbox immediately and is not listed by
        // `GET meetings` until the next synchronisation, so a count that read
        // only those two would be zero all the way to the sixtieth file.
        var ids: [String] = []
        for index in 0..<AccountMeetingPhotoLimits.perMeeting {
            let pending = try model.queueMeetingPhoto(encoded, meetingId: meeting, fileName: "foto-\(index).jpg")
            ids.append(pending.id)
            try await model.uploadPendingPhoto(pending)
        }
        #expect(Set(ids).count == AccountMeetingPhotoLimits.perMeeting, "two photos shared an id")
        #expect(uploads == AccountMeetingPhotoLimits.perMeeting)
        #expect(model.pendingPhotos.isEmpty, "accepted photos stayed in the outbox")
        do {
            _ = try model.queueMeetingPhoto(encoded, meetingId: meeting, fileName: "uno-de-mas.jpg")
            Issue.record("the meeting took one photo past the cap")
        } catch let AccountAgendaError.response(status, code) {
            #expect(status == 409 && code == "photo_limit")
        }
        #expect(uploads == AccountMeetingPhotoLimits.perMeeting, "the 51st photo was sent anyway")
        // Per meeting, not per account.
        #expect(try model.queueMeetingPhoto(encoded, meetingId: other, fileName: "otra.jpg").meetingId == other)

        // Deleting one gives its place back without waiting for a sync.
        let gone = AccountMeetingPhoto(id: ids[0], contentType: "image/jpeg", bytes: 4)
        try await model.deleteMeetingPhoto(meetingId: meeting, photo: gone)
        let replacement = try model.queueMeetingPhoto(encoded, meetingId: meeting, fileName: "reemplazo.jpg")
        model.discardPendingPhoto(replacement.id)

        // An id and its bytes are bound for life: re-encoding has to take a new
        // id, or the service answers 409 photo_conflict on the retry.
        let outbox = try model.photoOutbox()
        let first = try #require(model.pendingPhotos.first)
        let reEncoded = Data([0xff, 0xd8, 0xff, 0x77, 0x77])
        try outbox.enqueue(first, bytes: reEncoded)
        #expect(outbox.bytes(of: first) == encoded.data, "the bytes behind an id were rewritten")
    }

    // MARK: - Agent tokens (ADR 0012, S7a)

    @MainActor @Test func agentTokensUseTheirOwnRoutesAndTheMcpFeatureGate() async throws {
        let fixture = try SignedInFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model
        var paths: [String] = []
        var methods: [String] = []
        var posts: [[String: Any]] = []
        var deleteStatus = 204
        let credentials = AccountCredentials(userId: "synthetic", token: "synthetic-token", expiresAt: 9_999_999_999_999)
        CalendarFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("auth/email/start") { return (200, Data(#"{"challengeId":"test"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") { return (200, try JSONEncoder().encode(credentials)) }
            if path.hasSuffix("/auth/session") { return (200, Data(#"{"features":{"mcp":true}}"#.utf8)) }
            guard path.contains("agent-tokens") else {
                return (200, try JSONSerialization.data(withJSONObject: ["meetings": [], "projects": []]))
            }
            paths.append(path)
            methods.append(req.httpMethod ?? "")
            switch req.httpMethod {
            case "POST":
                posts.append(try requestJSON(req))
                return (200, try JSONSerialization.data(withJSONObject: [
                    "tokenId": "tok_01", "token": AccountAgentTestFixture.token,
                    "label": posts.last?["label"] as? String ?? "", "createdAt": 1_796_378_400_000]))
            case "GET":
                return (200, try JSONSerialization.data(withJSONObject: ["tokens": [
                    ["tokenId": "tok_01", "label": "Claude Code en Studio", "lastUsedAt": 1_796_378_400_000],
                    ["tokenId": "tok_02", "label": "Codex", "revokedAt": 1_796_378_400_000]]]))
            default:
                return (deleteStatus, deleteStatus == 204 ? Data() : Data(#"{"error":"gone"}"#.utf8))
            }
        }

        // No session, no feature: nothing is sent to a service that may not
        // have the route.
        await #expect(throws: AccountAgendaError.self) { _ = try await model.agentTokens() }
        await #expect(throws: AccountAgendaError.self) { _ = try await model.createAgentToken(label: "x") }
        #expect(paths.isEmpty)

        await fixture.signIn()
        #expect(model.features.mcp)

        let created = try await model.createAgentToken(label: "  Claude Code en Studio  ")
        #expect(paths.last == "/account/v1/agent-tokens" && methods.last == "POST")
        // Trimmed, because the label is what the revoke list will show.
        #expect(posts.last?["label"] as? String == "Claude Code en Studio")
        #expect(created.token == AccountAgentTestFixture.token && created.tokenId == "tok_01")

        // A label that could not be read back is refused before any request.
        let before = paths.count
        for bad in ["", "   ", "a\nb", String(repeating: "x", count: 81)] {
            await #expect(throws: AccountAgendaError.self) { _ = try await model.createAgentToken(label: bad) }
        }
        #expect(paths.count == before)

        let listed = try await model.agentTokens()
        #expect(listed.count == 2)
        #expect(listed.filter(\.isActive).map(\.tokenId) == ["tok_01"])
        #expect(listed[0].lastUsedAt == Date(timeIntervalSince1970: 1_796_378_400))

        try await model.revokeAgentToken(tokenId: "tok_01")
        #expect(methods.last == "DELETE" && paths.last == "/account/v1/agent-tokens/tok_01")
        // Revoked elsewhere already: the token is dead, which is the point.
        deleteStatus = 410
        try await model.revokeAgentToken(tokenId: "tok_01")
        // And an id that could escape its path segment never reaches the wire.
        let sent = paths.count
        await #expect(throws: AccountAgendaError.self) { try await model.revokeAgentToken(tokenId: "../session") }
        #expect(paths.count == sent)
    }

    @Test @MainActor func linkAndUnverifiedEmailRefusalsAreExplained() {
        try? PublicUICopy.$languageOverride.withValue("es") {
            let link = AccountAgendaError.response(409, "link_required").localizedDescription
            // The display name is "Imba Context" (03dc818); the repository keeps the hyphen.
            #expect(link.contains("Ya tienes Imba Context con este correo"))
            #expect(link.contains("Ajustes"))
            let unverified = AccountAgendaError.response(403, "email_unverified").localizedDescription
            #expect(unverified.contains("no confirma este correo"))
            // Never the raw HTTP fallback.
            #expect(!unverified.contains("403"))
        }
    }

    /// Every refusal the revision-3 service can give has words of its own. An
    /// HTTP status in the UI is the symptom of a code nobody wrote copy for.
    @Test @MainActor func everyRevisionThreeRefusalIsExplainedRatherThanNumbered() {
        try? PublicUICopy.$languageOverride.withValue("es") {
            let refusals: [(Int, String)] = [
                (503, "microsoft_unavailable"), (403, "microsoft_denied"), (401, "microsoft_exchange_failed"),
                (403, "google_denied"), (401, "google_exchange_failed"), (403, "email_unverified"),
                (409, "link_required"),
                (413, "photo_too_large"), (400, "invalid_photo"), (415, "unsupported_media_type"),
                (409, "photo_limit"), (507, "photo_quota"), (410, "photo_deleted"), (410, "meeting_deleted"),
                (409, "photo_conflict"), (400, "invalid_photo_metadata"),
                (409, "token_limit"), (400, "invalid_label"),
            ]
            for (status, code) in refusals {
                let text = AccountAgendaError.response(status, code).localizedDescription
                #expect(!text.contains("HTTP"), "\(code) fell through to the status line")
                #expect(!text.contains(String(status)), "\(code) shows its status code")
                #expect(!text.contains(code), "\(code) shows the raw error code")
            }
            // A code nobody has written copy for still says something true.
            let unknown = AccountAgendaError.response(418, "teapot").localizedDescription
            #expect(unknown.contains("418") && unknown.contains("teapot"))
        }
    }
}
