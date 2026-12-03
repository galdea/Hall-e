import Foundation
import Testing
@testable import HallE

private final class RemovalCapabilitiesFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        let status: Int
        let body: String
        if request.httpMethod == "GET", path.hasSuffix("/auth/session") {
            status = 200
            body = #"{"features":{"recordingDelete":true}}"#
        } else if request.httpMethod == "GET", path.hasSuffix("/meetings") {
            status = 200
            body = #"{"meetings":[]}"#
        } else {
            status = 400
            body = #"{"error":"unexpected test request"}"#
        }
        let reply = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite struct AccountTranscriptRemovalTests {
    @Test @MainActor func explicitlyConfirmedRecordingDeletesSurviveRestartAndCannotCrossAccounts() async throws {
        struct Vault: Encodable { var active: AccountConnection; var revocations: [AccountConnection] = [] }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "recording-delete-outbox." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(true, forKey: "private-agenda-initialized-v1")
        let connection = AccountConnection(origin: URL(string: "https://recording-removal.example.invalid")!,
            credentials: .init(userId: "owner", token: "fixture", expiresAt: 4_000_000_000_000))
        let vault = String(decoding: try JSONEncoder().encode(Vault(active: connection)), as: UTF8.self)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RemovalCapabilitiesFixture.self]
        let transport = URLSession(configuration: config)
        defer { transport.invalidateAndCancel() }
        let libraryDirectory = root.appendingPathComponent("library")
        let library = AccountTranscriptLibrary(root: libraryDirectory)
        func device() -> AccountAgendaModel {
            AccountAgendaModel(preferences: prefs, cacheRoot: { root.appendingPathComponent("cache") }, loadVault: { vault },
                              saveVault: { _ in }, transport: transport, transcriptLibrary: library)
        }
        let model = device()
        await model.run { try await model.synchronize() }
        #expect(model.features.recordingDelete)
        let audio = AccountRecording(id: UUID().uuidString.lowercased(), status: "completed", transcript: "Fixture")
        let meeting = AccountMeeting(id: UUID().uuidString.lowercased(), title: "Fixture", startAt: "2026-01-01T10:00:00Z",
                                     endAt: "2026-01-01T11:00:00Z", revision: 2, deleted: false, recordings: [audio], project: nil)
        var loaded = model.cache
        loaded.meetings = [meeting]
        try model.update(loaded)
        let start = Date().addingTimeInterval(60)
        var stale = connection
        stale.credentials.userId = "other"
        #expect(throws: AccountAgendaError.self) {
            try model.stageRecordingDelete(meetingId: meeting.id, recordingId: audio.id, from: stale, now: start)
        }
        try model.stageRecordingDelete(meetingId: meeting.id, recordingId: audio.id, from: connection, now: start)
        let pending = try #require(model.cache.recordingDeletes?.first)
        try await model.flushRecordingDeletes(from: connection, now: start) { _ in Issue.record("Sent before undo period elapsed") }
        try model.undoRecordingDelete(pending, from: connection, now: start)
        #expect(model.cache.recordingDeletes?.isEmpty == true)
        let partition = AccountCalendarCache.partition(connection.origin, connection.credentials.userId)
        _ = try await library.receive("Synthetic text", meeting: meeting, recording: audio, partition: partition,
                                      projectName: nil, projectSlug: nil, occurrence: nil)
        let linked = try #require(RecordingStore.sessions(in: libraryDirectory).first)
        try model.stageRecordingDelete(meetingId: meeting.id, recordingId: audio.id, from: connection, localSession: linked, now: start)
        try model.stageRecordingDelete(meetingId: meeting.id, recordingId: audio.id, from: connection, localSession: linked, now: start)
        #expect(model.cache.recordingDeletes?.count == 1)
        let later = device()
        await later.run { try await later.synchronize() }
        #expect(later.cache.recordingDeletes?.first?.key == pending.key)
        var sent: [TranscriptDeliveryKey] = []
        let after = start.addingTimeInterval(11)
        do {
            try await later.flushRecordingDeletes(from: connection, now: after) { key in
                sent.append(key)
                throw URLError(.networkConnectionLost)
            }
            Issue.record("Lost acknowledgement should leave the deletion pending")
        } catch is URLError {}
        #expect(RecordingStore.sessions(in: libraryDirectory).map(\.id) == [linked.id])
        try await later.flushRecordingDeletes(from: connection, now: after, database: try AppDatabase(inMemory: true)) { key in sent.append(key) }
        #expect(RecordingStore.sessions(in: libraryDirectory).isEmpty)
        #expect(sent == [pending.key, pending.key])
        #expect(later.cache.recordingDeletes?.isEmpty == true)
    }

    @Test @MainActor func tombstonesRequireAnExplicitDecisionForTheExactImportedCopy() async throws {
        struct Vault: Encodable { var active: AccountConnection; var revocations: [AccountConnection] = [] }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryDirectory = root.appendingPathComponent("library")
        let library = AccountTranscriptLibrary(root: libraryDirectory)
        let suite = "account-transcript-removal-test." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(true, forKey: "private-agenda-initialized-v1")
        let connection = AccountConnection(origin: URL(string: "https://account.example.invalid")!,
            credentials: .init(userId: "test", token: "fixture", expiresAt: 4_000_000_000_000))
        let partition = AccountCalendarCache.partition(connection.origin, connection.credentials.userId)
        let vault = String(decoding: try JSONEncoder().encode(Vault(active: connection)), as: UTF8.self)
        let model = AccountAgendaModel(preferences: prefs, cacheRoot: { root.appendingPathComponent("cache") },
                                      loadVault: { vault }, saveVault: { _ in }, transcriptLibrary: library)
        await model.run {}
        #expect(model.account == connection)
        var meeting = AccountMeeting(id: UUID().uuidString.lowercased(), title: "Synthetic", startAt: "2026-01-01T10:00:00Z",
                                     endAt: "2026-01-01T11:00:00Z", revision: 1, deleted: false, recordings: [], project: nil)
        let first = AccountRecording(id: UUID().uuidString.lowercased(), status: "completed", transcript: "One")
        let second = AccountRecording(id: UUID().uuidString.lowercased(), status: "completed", transcript: "Two")
        for (recording, scope) in [(first, partition), (second, partition), (first, "another-partition")] {
            _ = try await library.receive("Synthetic text", meeting: meeting, recording: recording, partition: scope,
                                          projectName: nil, projectSlug: nil, occurrence: nil)
        }
        func show(_ value: AccountMeeting) async throws {
            var cache = model.cache
            cache.meetings = [value]
            try model.update(cache)
            await model.refreshTranscriptRemovals(connection)
        }
        try await show(meeting)
        #expect(model.visibleTranscriptRemovals.isEmpty)
        meeting.deletedRecordings = [.init(id: first.id, deletedAt: 1_000)]
        try await show(meeting)
        let keep = try #require(model.visibleTranscriptRemovals.first)
        #expect(model.visibleTranscriptRemovals.count == 1)
        #expect(RecordingStore.sessions(in: libraryDirectory).count == 3)
        try await model.resolveTranscriptRemoval(keep, keep: true)
        let kept = try #require(RecordingStore.sessions(in: libraryDirectory).first { $0.id == keep.id })
        #expect(kept.accountImport?.deletedOnAccountAt != nil)
        #expect(TranscriptStore.load(kept, in: libraryDirectory)?.plainText.contains("Synthetic text") == true)
        meeting.deleted = true
        try await show(meeting)
        let remove = try #require(model.visibleTranscriptRemovals.first)
        #expect(remove.recordingID == second.id)
        try await model.resolveTranscriptRemoval(remove, keep: false, database: try AppDatabase(inMemory: true))
        try await show(meeting)
        #expect(model.visibleTranscriptRemovals.isEmpty)
        let remaining = RecordingStore.sessions(in: libraryDirectory)
        #expect(remaining.count == 2)
        #expect(remaining.contains { $0.id == keep.id })
        #expect(remaining.contains { $0.accountImport?.accountPartition == "another-partition" })
    }
}
