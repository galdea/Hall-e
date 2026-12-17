import Foundation
import GRDB
import Testing
@testable import HallE

@Suite("Session event linking & WhatsApp User Story")
@MainActor
struct SessionEventLinkingServiceTests {
    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("halle-linking-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func linkingAbsorbsLocalEventAndUnlinkRestoresCleanlyAndEnforcesConflictGuard() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try AppDatabase(inMemory: true)

        let base = Date(timeIntervalSince1970: 1_797_400_000)
        let identity = CallIdentity(provider: .whatsApp, normalizedURL: "whatsapp://1234")
        var local = LocalCaptureEvent(identity: identity, title: "WhatsApp call", startedAt: base)
        try await db.dbQueue.write { conn in try local.insert(conn) }

        var session = RecordingSession(event: local.unifiedEvent, notePath: nil, sourceKind: .whatsAppCall, startedAt: base)
        session.callIdentityKey = identity.key
        session.localCaptureEventID = local.id
        session.endedAt = base.addingTimeInterval(600)
        try session.persist(in: root)

        let scheduled = UnifiedEvent(
            dedupKey: "account:part:11111111-1111-1111-1111-111111111111",
            title: "Revisión Accurate",
            startTs: base.addingTimeInterval(60),
            endTs: base.addingTimeInterval(3660),
            isAllDay: false,
            status: "confirmed",
            meetingURL: "https://meet.google.com/acc-test-123",
            attendeesJSON: String(decoding: try JSONEncoder().encode([
                EventAttendee(name: "Sebastián", email: "sebastian@getaccurate.cl", responseStatus: "accepted", isSelf: false, isOrganizer: false),
                EventAttendee(name: "Álvaro", email: "alvaro@getaccurate.cl", responseStatus: "accepted", isSelf: false, isOrganizer: false),
            ]), as: UTF8.self),
            winnerAccountEmail: "gabriel@imba.cl",
            projectId: nil,
            sourcesJSON: "[]"
        )

        // Verify cloud request builder captures startedAt + nearbyMeetings for local:* events.
        let transcript = Transcript(
            sessionID: session.id,
            localeUsed: "es-CL",
            segments: [TranscriptSegment(start: 0, duration: 4, text: "Hola Sebastián y Álvaro, veamos Accurate.", track: "mic", speaker: 1)],
            status: .completed,
            source: "test"
        )
        let req = try #require(RecordingCoordinator.makeCloudContextAnalysisRequest(
            session: session,
            event: local.unifiedEvent,
            transcript: transcript,
            scheduledAgenda: [scheduled],
            projects: ClassificationFixtures.seed,
            people: []
        ))
        #expect(req.startedAt != nil)
        #expect(req.nearbyMeetings?.count == 1)
        #expect(req.nearbyMeetings?.first?.dedupKey == scheduled.dedupKey)
        #expect(req.nearbyMeetings?.first?.attendees.count == 2)

        // Link absorbs the local event row & updates session onto scheduled.dedupKey.
        let linked = await SessionEventLinkingService.link(
            sessionID: session.id,
            to: scheduled,
            assignedProject: "Accurate",
            in: root,
            database: db,
            postNotification: false
        )
        #expect(linked)

        // Idempotent second call succeeds without resetting originalUnlinkedTitle.
        let relinked = await SessionEventLinkingService.link(
            sessionID: session.id,
            to: scheduled,
            assignedProject: "Accurate",
            in: root,
            database: db,
            postNotification: false
        )
        #expect(relinked)

        let storedSession = try #require(RecordingStore.sessions(in: root).first(where: { $0.id == session.id }))
        #expect(storedSession.eventDedupKey == scheduled.dedupKey)
        #expect(storedSession.eventTitle == "Revisión Accurate")
        #expect(storedSession.mergedFromLocalEventID == local.id)
        #expect(storedSession.originalUnlinkedTitle == "WhatsApp call")
        #expect(storedSession.callIdentityKey == identity.key)

        let mergedLocalRow = try await db.dbQueue.read { conn in try LocalCaptureEvent.fetchOne(conn, key: local.id) }
        #expect(mergedLocalRow?.mergedIntoDedupKey == scheduled.dedupKey)

        // Conflict guard: another session cannot overwrite an occupied scheduled meeting.
        var competing = RecordingSession(
            event: LocalCaptureEvent(identity: identity, title: "WhatsApp call", startedAt: base.addingTimeInterval(120)).unifiedEvent,
            notePath: nil,
            sourceKind: .whatsAppCall,
            startedAt: base.addingTimeInterval(120)
        )
        try competing.persist(in: root)
        let blocked = await SessionEventLinkingService.link(
            sessionID: competing.id,
            to: scheduled,
            in: root,
            database: db,
            postNotification: false
        )
        #expect(!blocked)

        // 1-click unlink restores local:<id> and clears mergedIntoDedupKey.
        let unlinked = await SessionEventLinkingService.unlink(
            sessionID: session.id,
            in: root,
            database: db,
            postNotification: false
        )
        #expect(unlinked)

        let restoredSession = try #require(RecordingStore.sessions(in: root).first(where: { $0.id == session.id }))
        #expect(restoredSession.eventDedupKey == "local:\(local.id)")
        #expect(restoredSession.eventTitle == "WhatsApp call")
        #expect(restoredSession.mergedFromLocalEventID == nil)

        let restoredLocalRow = try await db.dbQueue.read { conn in try LocalCaptureEvent.fetchOne(conn, key: local.id) }
        #expect(restoredLocalRow?.mergedIntoDedupKey == nil)
    }
}
