import Foundation
import Testing
@testable import HallE

private final class ContextAnalyzeFixtureHTTP: URLProtocol {
    private static let lock = NSLock()
    private static var handlers: [String: (URLRequest, Data) throws -> (Int, Data)] = [:]

    static func register(host: String, handler: @escaping (URLRequest, Data) throws -> (Int, Data)) {
        lock.withLock { handlers[host] = handler }
    }

    static func unregister(host: String) {
        _ = lock.withLock { handlers.removeValue(forKey: host) }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ContextAnalyzeFixtureHTTP.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return lock.withLock { handlers[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let handler = Self.lock.withLock({ Self.handlers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        do {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    body.append(buffer, count: read)
                }
                stream.close()
            }
            let (status, data) = try handler(request, body)
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func makeFixtureJSON(_ object: Any) -> Data {
    try! JSONSerialization.data(withJSONObject: object)
}

@Suite("ProjectContextEngine · analyzeMeeting")
struct ProjectContextEngineAnalyzeTests {
    @Test func sendsExactURLHeadersAndWorkerContractPayload() async throws {
        let host = "analyze-contract-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        let meetingUUID = UUID()
        let expectedMeetingID = meetingUUID.uuidString.lowercased()

        final class Capture: @unchecked Sendable {
            var method: String?
            var path: String?
            var authHeader: String?
            var contentType: String?
            var body: [String: Any]?
        }
        let capture = Capture()

        ContextAnalyzeFixtureHTTP.register(host: host) { request, bodyData in
            capture.method = request.httpMethod
            capture.path = request.url?.path
            capture.authHeader = request.value(forHTTPHeaderField: "Authorization")
            capture.contentType = request.value(forHTTPHeaderField: "Content-Type")
            capture.body = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            return (200, makeFixtureJSON([
                "meetingId": expectedMeetingID,
                "analysis": [
                    "assigned_projects": ["proj-imba"],
                    "needs_user_confirmation": false,
                    "chunks_processed": 1,
                ],
                "persisted": [
                    "segments_saved": 2,
                    "tasks_created": 3,
                    "decisions_created": 1,
                    "findings_saved": 4,
                    "held_back": 0,
                ],
            ]))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }

        let req = MeetingContextAnalysisRequest(
            transcriptText: "[00:00:01] Speaker 1: Cerramos el alcance de ImbaBrain hoy.",
            title: "Sync ImbaBrain",
            date: "2026-12-15",
            currentProject: "Imba-Context",
            attendees: ["ana@imba.dev", "gabriel@imba.dev"],
            organizerEmail: "gabriel@imba.dev",
            winnerAccountEmail: "gabriel@imba.dev",
            calendarId: "primary",
            descriptionText: "Revisión de arquitectura 2-capas"
        )

        let response = try await ProjectContextEngineClient.analyzeMeeting(
            origin: origin,
            bearerToken: "tok-test-123",
            meetingId: meetingUUID.uuidString,
            request: req,
            session: ContextAnalyzeFixtureHTTP.makeSession()
        )

        #expect(capture.method == "POST")
        #expect(capture.path == "/account/v1/context/meetings/\(expectedMeetingID)/analyze")
        #expect(capture.authHeader == "Bearer tok-test-123")
        #expect(capture.contentType == "application/json")

        #expect(capture.body?["transcriptText"] as? String == req.transcriptText)
        #expect(capture.body?["title"] as? String == "Sync ImbaBrain")
        #expect(capture.body?["date"] as? String == "2026-12-15")
        #expect(capture.body?["currentProject"] as? String == "Imba-Context")
        #expect(capture.body?["attendees"] as? [String] == ["ana@imba.dev", "gabriel@imba.dev"])
        #expect(capture.body?["organizerEmail"] as? String == "gabriel@imba.dev")
        #expect(capture.body?["winnerAccountEmail"] as? String == "gabriel@imba.dev")
        #expect(capture.body?["calendarId"] as? String == "primary")
        #expect(capture.body?["descriptionText"] as? String == "Revisión de arquitectura 2-capas")

        #expect(response.meetingId == expectedMeetingID)
        #expect(response.analysis.assignedProjects == ["proj-imba"])
        #expect(response.analysis.needsUserConfirmation == false)
        #expect(response.persisted.segmentsSaved == 2)
        #expect(response.persisted.tasksCreated == 3)
        #expect(response.persisted.decisionsCreated == 1)
        #expect(response.persisted.findingsSaved == 4)
        #expect(response.persisted.heldBack == 0)
    }

    @Test func truncatesOversizedTranscriptBelowWorker512KiBLimit() async throws {
        let host = "analyze-limit-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        let oversized = String(repeating: "Linea de transcripción extensa con acentos y ñ. ", count: 14_000)
        #expect(oversized.utf8.count > 512 * 1024)

        final class Capture: @unchecked Sendable {
            var byteCount = 0
            var sentTranscript: String?
        }
        let capture = Capture()

        ContextAnalyzeFixtureHTTP.register(host: host) { _, bodyData in
            capture.byteCount = bodyData.count
            let parsed = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            capture.sentTranscript = parsed?["transcriptText"] as? String
            return (200, makeFixtureJSON([
                "meetingId": "meeting-big",
                "analysis": ["assigned_projects": [], "needs_user_confirmation": false],
                "persisted": ["segments_saved": 1, "tasks_created": 0, "decisions_created": 0, "findings_saved": 1, "held_back": 0],
            ]))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }

        let response = try await ProjectContextEngineClient.analyzeMeeting(
            origin: origin,
            bearerToken: "tok-big",
            meetingId: "meeting-big",
            request: MeetingContextAnalysisRequest(transcriptText: oversized, title: "Long Meeting", date: "2026-12-15"),
            session: ContextAnalyzeFixtureHTTP.makeSession()
        )

        #expect(response.meetingId == "meeting-big")
        #expect(capture.byteCount > 0)
        #expect(capture.byteCount <= ProjectContextEngineClient.maxAnalyzePayloadBytes)
        #expect(capture.byteCount < 512 * 1024)
        #expect(capture.sentTranscript?.contains("[transcript truncated to fit 512 KiB limit]") == true)
    }

    @Test func truncatesLeadingMultibyteEmojiAndOversizedDescriptionSafely() throws {
        // Leading multi-byte ZWJ emoji (25 UTF-8 bytes) + tight payload limit must not break binary search.
        let requestWithEmoji = MeetingContextAnalysisRequest(
            transcriptText: "👨‍👩‍👧‍👦 Reunión de arquitectura con acentos ñ y más texto extenso",
            title: "Sync",
            date: "2026-12-15",
            descriptionText: String(repeating: "D", count: 20_000)
        )
        let bounded = try ProjectContextEngineClient.boundedAnalyzeBody(
            request: requestWithEmoji,
            maxPayloadBytes: 240
        )
        let serialized = try JSONSerialization.data(withJSONObject: bounded)
        #expect(serialized.count <= 240)
        let sent = try #require(bounded["transcriptText"] as? String)
        #expect(!sent.isEmpty)
        #expect(sent.hasPrefix("👨‍👩‍👧‍👦"))
        let sentDesc = try #require(bounded["descriptionText"] as? String)
        #expect(sentDesc.count <= 8_000)
    }

    @Test func surfacesWorker401And503AsStructuredAPIErrors() async {
        let host503 = "analyze-503-\(UUID().uuidString.lowercased()).example.invalid"
        let host401 = "analyze-401-\(UUID().uuidString.lowercased()).example.invalid"

        ContextAnalyzeFixtureHTTP.register(host: host503) { _, _ in
            (503, makeFixtureJSON(["error": "context_llm_unconfigured"]))
        }
        ContextAnalyzeFixtureHTTP.register(host: host401) { _, _ in
            (401, makeFixtureJSON(["error": "unauthorized"]))
        }
        defer {
            ContextAnalyzeFixtureHTTP.unregister(host: host503)
            ContextAnalyzeFixtureHTTP.unregister(host: host401)
        }

        do {
            _ = try await ProjectContextEngineClient.analyzeMeeting(
                origin: URL(string: "https://\(host503)")!,
                bearerToken: "tok-503",
                meetingId: "meeting-503",
                request: MeetingContextAnalysisRequest(transcriptText: "Hola equipo"),
                session: ContextAnalyzeFixtureHTTP.makeSession()
            )
            Issue.record("Expected 503 error to throw")
        } catch let error as ProjectContextClientError {
            #expect(error == .apiError(status: 503, code: "context_llm_unconfigured"))
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        do {
            _ = try await ProjectContextEngineClient.analyzeMeeting(
                origin: URL(string: "https://\(host401)")!,
                bearerToken: "tok-expired",
                meetingId: "meeting-401",
                request: MeetingContextAnalysisRequest(transcriptText: "Hola equipo"),
                session: ContextAnalyzeFixtureHTTP.makeSession()
            )
            Issue.record("Expected 401 error to throw")
        } catch let error as ProjectContextClientError {
            #expect(error == .apiError(status: 401, code: "unauthorized"))
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }
}

@Suite("RecordingCoordinator · cloud context analysis hook")
struct RecordingCoordinatorCloudAnalysisHookTests {
    private func makeFixtureSessionAndEvent(tempDir: URL) throws -> (RecordingSession, UnifiedEvent, Transcript) {
        let attendeesData = try JSONEncoder().encode([
            EventAttendee(name: "Ana", email: "ana@imba.dev", responseStatus: "accepted", isSelf: false, isOrganizer: false),
            EventAttendee(name: "Gabriel", email: "gabriel@imba.dev", responseStatus: "accepted", isSelf: true, isOrganizer: true),
        ])
        let attendeesJSON = String(decoding: attendeesData, as: UTF8.self)
        let sourcesData = try JSONEncoder().encode([
            EventSource(accountEmail: "gabriel@imba.dev", calendarId: "cal-work-1", eventId: "evt-1", responseStatus: "accepted", colorHex: nil)
        ])
        let sourcesJSON = String(decoding: sourcesData, as: UTF8.self)

        let event = UnifiedEvent(
            dedupKey: "google:evt-1",
            title: "Planificación ImbaBrain",
            startTs: AccountMeeting.date("2026-12-15T15:00:00.000Z")!,
            endTs: AccountMeeting.date("2026-12-15T16:00:00.000Z")!,
            isAllDay: false,
            status: "confirmed",
            effectiveResponse: "accepted",
            meetingURL: nil,
            location: nil,
            descriptionText: "Definir entregables de contexto",
            htmlLink: nil,
            organizerEmail: "gabriel@imba.dev",
            attendeesJSON: attendeesJSON,
            iCalUID: nil,
            winnerAccountEmail: "gabriel@imba.dev",
            projectId: "Imba-Context",
            projectConfidence: 0.95,
            sourcesJSON: sourcesJSON
        )

        var session = RecordingSession(
            event: event,
            notePath: nil,
            sourceKind: .calendarMeeting,
            startedAt: event.startTs
        )
        session.endedAt = event.endTs
        session.state = .completed
        session.transcriptStatus = .completed
        session.localeUsed = "es-CL"
        session.stopReason = .manual
        session.playbackFileName = "mic.m4a"
        session.micStartedAt = event.startTs
        session.audioAvailable = true
        let folder = session.folderURL(in: tempDir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("fake-audio".utf8).write(to: session.micURL(in: tempDir))
        session.save(in: tempDir)

        let transcript = Transcript(
            sessionID: session.id,
            localeUsed: "es-CL",
            segments: [
                TranscriptSegment(start: 2, duration: 4, text: "Aprobamos lanzar el hook de Mac.", track: "mic", speaker: 0, speakerConfidence: 0.95),
                TranscriptSegment(start: 8, duration: 3, text: "Perfecto, corro los tests ahora.", track: "system", speaker: 1, speakerConfidence: 0.92),
            ],
            status: .completed,
            source: "speechmatics"
        )
        TranscriptStore.save(transcript, to: session, in: tempDir)
        return (session, event, transcript)
    }

    @Test @MainActor func finalizePostTranscriptionDispatchesCloudAnalysisWithExactPayload() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-brain-hook-\(UUID().uuidString)", isDirectory: true)
        let transcriptsDir = tempDir.appendingPathComponent("transcripts", isDirectory: true)
        let pipelineDir = tempDir.appendingPathComponent("pipeline", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, event, transcript) = try makeFixtureSessionAndEvent(tempDir: tempDir)
        let host = "hook-ok-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        let expectedID = session.id.uuidString.lowercased()

        final class Capture: @unchecked Sendable {
            var method: String?
            var path: String?
            var auth: String?
            var body: [String: Any]?
        }
        let capture = Capture()

        ContextAnalyzeFixtureHTTP.register(host: host) { request, bodyData in
            capture.method = request.httpMethod
            capture.path = request.url?.path
            capture.auth = request.value(forHTTPHeaderField: "Authorization")
            capture.body = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            return (200, makeFixtureJSON([
                "meetingId": expectedID,
                "analysis": [
                    "assigned_projects": ["proj-imba"],
                    "needs_user_confirmation": false,
                ],
                "persisted": [
                    "segments_saved": 1,
                    "tasks_created": 1,
                    "decisions_created": 1,
                    "findings_saved": 2,
                    "held_back": 0,
                ],
            ]))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }

        var scheduledTask: Task<MeetingContextAnalysisResponse?, Never>?
        var aiOffConfig = LLMProviderConfig()
        aiOffConfig.useAI = false

        await RecordingCoordinator.finalizePostTranscription(
            session: session,
            event: event,
            transcript: transcript,
            service: nil,
            notePath: nil,
            attendees: [],
            pipeline: DurablePipelineCoordinator(rootDirectory: pipelineDir),
            recordingsRoot: tempDir,
            transcriptsRoot: transcriptsDir,
            vaultMirror: .none,
            aiConfig: aiOffConfig,
            reindexVault: {},
            cloudAnalysisTarget: .init(
                origin: origin,
                bearerToken: "bearer-mac-hook",
                session: ContextAnalyzeFixtureHTTP.makeSession()
            ),
            onCloudAnalysisScheduled: { scheduledTask = $0 }
        )

        let task = try #require(scheduledTask)
        let result = await task.value

        #expect(result?.meetingId == expectedID)
        #expect(result?.analysis.assignedProjects == ["proj-imba"])
        #expect(result?.persisted.findingsSaved == 2)

        #expect(capture.method == "POST")
        #expect(capture.path == "/account/v1/context/meetings/\(expectedID)/analyze")
        #expect(capture.auth == "Bearer bearer-mac-hook")
        #expect(capture.body?["transcriptText"] as? String == transcript.speakerLabeledText)
        #expect(capture.body?["title"] as? String == "Planificación ImbaBrain")
        #expect(capture.body?["date"] as? String == HalleDate.day(event.startTs))
        #expect(capture.body?["currentProject"] as? String == "Imba-Context")
        #expect(capture.body?["attendees"] as? [String] == ["ana@imba.dev", "gabriel@imba.dev"])
        #expect(capture.body?["organizerEmail"] as? String == "gabriel@imba.dev")
        #expect(capture.body?["winnerAccountEmail"] as? String == "gabriel@imba.dev")
        #expect(capture.body?["calendarId"] as? String == "cal-work-1")
    }

    @Test @MainActor func finalizePostTranscriptionIsFailSafeOn503AndOffline() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-brain-failsafe-\(UUID().uuidString)", isDirectory: true)
        let transcriptsDir = tempDir.appendingPathComponent("transcripts", isDirectory: true)
        let pipelineDir = tempDir.appendingPathComponent("pipeline", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, event, transcript) = try makeFixtureSessionAndEvent(tempDir: tempDir)
        let host503 = "hook-503-\(UUID().uuidString.lowercased()).example.invalid"
        let hostOffline = "hook-offline-\(UUID().uuidString.lowercased()).example.invalid"

        ContextAnalyzeFixtureHTTP.register(host: host503) { _, _ in
            (503, makeFixtureJSON(["error": "context_llm_unconfigured"]))
        }
        ContextAnalyzeFixtureHTTP.register(host: hostOffline) { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        defer {
            ContextAnalyzeFixtureHTTP.unregister(host: host503)
            ContextAnalyzeFixtureHTTP.unregister(host: hostOffline)
        }

        var aiOffConfig = LLMProviderConfig()
        aiOffConfig.useAI = false

        // 1. Worker returns 503 context_llm_unconfigured
        var task503: Task<MeetingContextAnalysisResponse?, Never>?
        await RecordingCoordinator.finalizePostTranscription(
            session: session,
            event: event,
            transcript: transcript,
            service: nil,
            notePath: nil,
            attendees: [],
            pipeline: DurablePipelineCoordinator(rootDirectory: pipelineDir),
            recordingsRoot: tempDir,
            transcriptsRoot: transcriptsDir,
            vaultMirror: .none,
            aiConfig: aiOffConfig,
            reindexVault: {},
            cloudAnalysisTarget: .init(
                origin: URL(string: "https://\(host503)")!,
                bearerToken: "tok-503",
                session: ContextAnalyzeFixtureHTTP.makeSession()
            ),
            onCloudAnalysisScheduled: { task503 = $0 }
        )
        let res503 = await task503?.value
        #expect(res503 == nil)

        // Local transcript must remain intact and completed.
        let persistedAfter503 = try #require(TranscriptStore.load(session, in: tempDir))
        #expect(persistedAfter503.status == .completed)
        #expect(persistedAfter503.plainText == transcript.plainText)

        // 2. Network is offline
        var taskOffline: Task<MeetingContextAnalysisResponse?, Never>?
        await RecordingCoordinator.finalizePostTranscription(
            session: session,
            event: event,
            transcript: transcript,
            service: nil,
            notePath: nil,
            attendees: [],
            pipeline: DurablePipelineCoordinator(rootDirectory: pipelineDir),
            recordingsRoot: tempDir,
            transcriptsRoot: transcriptsDir,
            vaultMirror: .none,
            aiConfig: aiOffConfig,
            reindexVault: {},
            cloudAnalysisTarget: .init(
                origin: URL(string: "https://\(hostOffline)")!,
                bearerToken: "tok-offline",
                session: ContextAnalyzeFixtureHTTP.makeSession()
            ),
            onCloudAnalysisScheduled: { taskOffline = $0 }
        )
        let resOffline = await taskOffline?.value
        #expect(resOffline == nil)

        let persistedAfterOffline = try #require(TranscriptStore.load(session, in: tempDir))
        #expect(persistedAfterOffline.status == .completed)
        #expect(persistedAfterOffline.plainText == transcript.plainText)
    }

    @Test @MainActor func analyzeCompletedSessionPostsPendingReviewNotificationWhenHeldBack() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-brain-pending-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (session, _, _) = try makeFixtureSessionAndEvent(tempDir: tempDir)
        let host = "hook-pending-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        let expectedID = session.id.uuidString.lowercased()

        ContextAnalyzeFixtureHTTP.register(host: host) { _, _ in
            return (200, makeFixtureJSON([
                "meetingId": expectedID,
                "analysis": [
                    "assigned_projects": ["proj-simuc"],
                    "needs_user_confirmation": true,
                    "chunks_processed": 1,
                ],
                "persisted": [
                    "segments_saved": 2,
                    "tasks_created": 0,
                    "decisions_created": 0,
                    "findings_saved": 3,
                    "held_back": 2,
                ],
            ]))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }

        final class ObservedNotification: @unchecked Sendable {
            var sessionID: UUID?
            var meetingId: String?
            var pendingCount: Int?
        }
        let observed = ObservedNotification()
        let token = NotificationCenter.default.addObserver(
            forName: .imbaContextReviewPending,
            object: nil,
            queue: nil
        ) { note in
            guard note.userInfo?["sessionID"] as? UUID == session.id else { return }
            observed.sessionID = note.userInfo?["sessionID"] as? UUID
            observed.meetingId = note.userInfo?["meetingId"] as? String
            observed.pendingCount = note.userInfo?["pendingCount"] as? Int
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let response = await RecordingCoordinator.analyzeCompletedSessionWithImbaBrain(
            session: session,
            recordingsRoot: tempDir,
            target: .init(
                origin: origin,
                bearerToken: "tok-simuc",
                session: ContextAnalyzeFixtureHTTP.makeSession()
            )
        )

        #expect(response?.meetingId == expectedID)
        #expect(response?.persisted.heldBack == 2)
        #expect(observed.sessionID == session.id)
        #expect(observed.meetingId == expectedID)
        #expect(observed.pendingCount == 2)
    }
}

@Suite("ProjectContextEngine · findings review")
struct ProjectContextEngineFindingsTests {
    @Test func fetchMeetingFindingsDecodesSnakeCaseFindingsAndSegments() async throws {
        let host = "findings-get-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        let meetingUUID = UUID()
        let expectedMeetingID = meetingUUID.uuidString.lowercased()

        final class Capture: @unchecked Sendable {
            var method: String?
            var path: String?
            var authHeader: String?
        }
        let capture = Capture()

        ContextAnalyzeFixtureHTTP.register(host: host) { request, _ in
            capture.method = request.httpMethod
            capture.path = request.url?.path
            capture.authHeader = request.value(forHTTPHeaderField: "Authorization")
            return (200, makeFixtureJSON([
                "meetingId": expectedMeetingID,
                "pendingCount": 3,
                "findings": [
                    [
                        "id": "find-1",
                        "meeting_id": expectedMeetingID,
                        "segment_id": "seg-1",
                        "project_id": "proj-simuc",
                        "kind": "decision",
                        "title": "Migrar módulo clínico si pasa QA",
                        "detail_text": "Condicionado a aprobación de pruebas el viernes.",
                        "source_quote": "Si pasa QA el viernes migramos el módulo clínico.",
                        "quote_verified": 1,
                        "claim_status": "conditional",
                        "routing_confidence": 0.91,
                        "supersedes_decision_id": NSNull(),
                        "promoted_entity_id": NSNull(),
                    ],
                    [
                        "id": "find-2",
                        "meeting_id": expectedMeetingID,
                        "segment_id": "seg-1",
                        "project_id": "proj-simuc",
                        "kind": "task",
                        "title": "Revisar permisos de base de datos",
                        "detail_text": "Pendiente de verificación en transcripción.",
                        "source_quote": "",
                        "quote_verified": 0,
                        "claim_status": "held_unverified",
                        "routing_confidence": 0.72,
                    ],
                ],
                "segmentsNeedingReview": [
                    [
                        "id": "seg-ambig",
                        "meeting_id": expectedMeetingID,
                        "ordinal": 2,
                        "segment_kind": "project_topic",
                        "project_id": "proj-simuc",
                        "initiative_tag": "infra",
                        "suggested_new_project_name": "SIMUC v2",
                        "confidence": 0.58,
                        "routing_status": "needs_review",
                        "title": "Arquitectura de despliegue",
                        "summary": "Discusión entre SIMUC y otro cliente.",
                        "clean_excerpt_md": "Se evaluó separar despliegues.",
                        "revision": 1,
                    ],
                ],
            ]))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }

        let response = try await ProjectContextEngineClient.fetchMeetingFindings(
            origin: origin,
            bearerToken: "tok-findings-1",
            meetingId: meetingUUID.uuidString,
            session: ContextAnalyzeFixtureHTTP.makeSession()
        )

        #expect(capture.method == "GET")
        #expect(capture.path == "/account/v1/context/meetings/\(expectedMeetingID)/findings")
        #expect(capture.authHeader == "Bearer tok-findings-1")

        #expect(response.meetingId == expectedMeetingID)
        #expect(response.pendingCount == 3)
        #expect(response.findings.count == 2)
        #expect(response.segmentsNeedingReview.count == 1)

        let first = response.findings[0]
        #expect(first.id == "find-1")
        #expect(first.meetingId == expectedMeetingID)
        #expect(first.segmentId == "seg-1")
        #expect(first.projectId == "proj-simuc")
        #expect(first.kind == "decision")
        #expect(first.title == "Migrar módulo clínico si pasa QA")
        #expect(first.detailText == "Condicionado a aprobación de pruebas el viernes.")
        #expect(first.sourceQuote == "Si pasa QA el viernes migramos el módulo clínico.")
        #expect(first.quoteVerified == true)
        #expect(first.claimStatus == "conditional")
        #expect(first.routingConfidence == 0.91)
        #expect(first.supersedesDecisionId == nil)
        #expect(first.promotedEntityId == nil)
        #expect(first.isPendingReview == true)

        let second = response.findings[1]
        #expect(second.id == "find-2")
        #expect(second.quoteVerified == false)
        #expect(second.claimStatus == "held_unverified")
        #expect(second.isPendingReview == true)

        let seg = response.segmentsNeedingReview[0]
        #expect(seg.id == "seg-ambig")
        #expect(seg.meetingId == expectedMeetingID)
        #expect(seg.routingStatus == .needsReview)
        #expect(seg.suggestedNewProjectName == "SIMUC v2")
        #expect(seg.initiativeTag == "infra")
        #expect(seg.cleanExcerptMarkdown == "Se evaluó separar despliegues.")
    }

    @Test func resolveMeetingFindingConfirmAndDismissSendExactRequests() async throws {
        let host = "findings-resolve-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        let meetingUUID = UUID()
        let expectedMeetingID = meetingUUID.uuidString.lowercased()

        final class Capture: @unchecked Sendable {
            var calls: [(method: String?, path: String?, auth: String?, body: [String: Any]?)] = []
        }
        let capture = Capture()

        ContextAnalyzeFixtureHTTP.register(host: host) { request, bodyData in
            let parsed = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            capture.calls.append((
                method: request.httpMethod,
                path: request.url?.path,
                auth: request.value(forHTTPHeaderField: "Authorization"),
                body: parsed
            ))
            let action = parsed?["action"] as? String
            if action == "confirm" {
                return (200, makeFixtureJSON([
                    "ok": true,
                    "promoted_entity_id": "dec-promoted-42",
                ]))
            }
            return (200, makeFixtureJSON([
                "ok": true,
                "promotedEntityId": NSNull(),
            ]))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }

        let confirmRes = try await ProjectContextEngineClient.resolveMeetingFinding(
            origin: origin,
            bearerToken: "tok-resolve-1",
            meetingId: meetingUUID.uuidString,
            findingId: "find-1",
            action: "confirm",
            projectId: "proj-simuc",
            session: ContextAnalyzeFixtureHTTP.makeSession()
        )
        #expect(confirmRes.ok == true)
        #expect(confirmRes.promotedEntityId == "dec-promoted-42")

        let dismissRes = try await ProjectContextEngineClient.resolveMeetingFinding(
            origin: origin,
            bearerToken: "tok-resolve-1",
            meetingId: meetingUUID.uuidString,
            findingId: "find-2",
            action: "dismiss",
            projectId: nil,
            session: ContextAnalyzeFixtureHTTP.makeSession()
        )
        #expect(dismissRes.ok == true)
        #expect(dismissRes.promotedEntityId == nil)

        #expect(capture.calls.count == 2)

        #expect(capture.calls[0].method == "POST")
        #expect(capture.calls[0].path == "/account/v1/context/meetings/\(expectedMeetingID)/findings/find-1/resolve")
        #expect(capture.calls[0].auth == "Bearer tok-resolve-1")
        #expect(capture.calls[0].body?["action"] as? String == "confirm")
        #expect(capture.calls[0].body?["projectId"] as? String == "proj-simuc")

        #expect(capture.calls[1].method == "POST")
        #expect(capture.calls[1].path == "/account/v1/context/meetings/\(expectedMeetingID)/findings/find-2/resolve")
        #expect(capture.calls[1].auth == "Bearer tok-resolve-1")
        #expect(capture.calls[1].body?["action"] as? String == "dismiss")
        #expect(capture.calls[1].body?["projectId"] == nil)
    }

    @Test func pendingReviewNotificationCopyIsBilingualAndHandlesSingularPlural() {
        #expect(!NotificationCopy.pendingReviewTitle().isEmpty)
        let single = NotificationCopy.pendingReviewBody(meetingTitle: "SIMUC", pendingCount: 1)
        let plural = NotificationCopy.pendingReviewBody(meetingTitle: "SIMUC", pendingCount: 3)
        #expect(single.contains("1"))
        #expect(single.contains("SIMUC"))
        #expect(plural.contains("3"))
        #expect(plural.contains("SIMUC"))
    }

    @Test func projectRequiredAndApplyCorrectionSurfaceStructuredErrorsAndLowercaseMeetingId() async throws {
        let host = "findings-err-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        let meetingUUID = UUID()
        let expectedMeetingID = meetingUUID.uuidString.lowercased()

        final class Capture: @unchecked Sendable {
            var sentCorrectionMeetingId: String?
            var sentTargetProjectId: String?
        }
        let capture = Capture()

        ContextAnalyzeFixtureHTTP.register(host: host) { request, bodyData in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/resolve") {
                return (400, makeFixtureJSON(["error": "project_required"]))
            }
            let parsed = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            capture.sentCorrectionMeetingId = parsed?["meetingId"] as? String
            capture.sentTargetProjectId = parsed?["targetProjectId"] as? String
            return (404, makeFixtureJSON(["error": "project_not_found"]))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }

        do {
            _ = try await ProjectContextEngineClient.resolveMeetingFinding(
                origin: origin,
                bearerToken: "tok-simuc",
                meetingId: meetingUUID.uuidString,
                findingId: "find-noproj",
                action: "confirm",
                projectId: nil,
                session: ContextAnalyzeFixtureHTTP.makeSession()
            )
            Issue.record("Expected 400 project_required")
        } catch let error as ProjectContextClientError {
            #expect(error == .apiError(status: 400, code: "project_required"))
            let message = try #require(error.errorDescription)
            #expect(!message.contains("HTTP 400"))
        }

        do {
            try await ProjectContextEngineClient.applyCorrection(
                origin: origin,
                bearerToken: "tok-simuc",
                meetingId: meetingUUID.uuidString.uppercased(),
                segmentIds: ["seg-1"],
                targetProjectId: "proj-missing",
                matchPhrases: [],
                session: ContextAnalyzeFixtureHTTP.makeSession()
            )
            Issue.record("Expected 404 project_not_found")
        } catch let error as ProjectContextClientError {
            #expect(error == .apiError(status: 404, code: "project_not_found"))
            #expect(capture.sentCorrectionMeetingId == expectedMeetingID)
            #expect(capture.sentTargetProjectId == "proj-missing")
        }
    }
}

@Suite("ProjectContextEngine · automatic ImbaBrain backfill")
struct ProjectContextEngineAutoBackfillTests {
    private func makeCompletedSession(
        tempDir: URL,
        title: String,
        projectId: String?,
        startedAt: Date,
        transcriptLine: String
    ) throws -> RecordingSession {
        let attendeesData = try JSONEncoder().encode([
            EventAttendee(name: "Gabriel", email: "gabriel@imba.dev", responseStatus: "accepted", isSelf: true, isOrganizer: true),
        ])
        let event = UnifiedEvent(
            dedupKey: "google:evt-\(UUID().uuidString.lowercased())",
            title: title,
            startTs: startedAt,
            endTs: startedAt.addingTimeInterval(1800),
            isAllDay: false,
            status: "confirmed",
            effectiveResponse: "accepted",
            meetingURL: nil,
            location: nil,
            descriptionText: "Reunión de seguimiento",
            htmlLink: nil,
            organizerEmail: "gabriel@imba.dev",
            attendeesJSON: String(decoding: attendeesData, as: UTF8.self),
            iCalUID: nil,
            winnerAccountEmail: "gabriel@imba.dev",
            projectId: projectId,
            projectConfidence: projectId == nil ? nil : 0.9,
            sourcesJSON: "[]"
        )

        var session = RecordingSession(
            event: event,
            notePath: nil,
            sourceKind: .calendarMeeting,
            startedAt: startedAt
        )
        session.endedAt = event.endTs
        session.state = .completed
        session.transcriptStatus = .completed
        session.localeUsed = "es-CL"
        session.stopReason = .manual
        session.playbackFileName = "mic.m4a"
        session.micStartedAt = startedAt
        session.audioAvailable = true
        let folder = session.folderURL(in: tempDir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("fake-audio".utf8).write(to: session.micURL(in: tempDir))
        session.save(in: tempDir)

        let transcript = Transcript(
            sessionID: session.id,
            localeUsed: "es-CL",
            segments: [
                TranscriptSegment(start: 1, duration: 4, text: transcriptLine, track: "mic", speaker: 0, speakerConfidence: 0.95),
            ],
            status: .completed,
            source: "speechmatics"
        )
        TranscriptStore.save(transcript, to: session, in: tempDir)
        return session
    }

    @Test func trackerPersistsRecordsNormalizesIDsAndSkipsAlreadyAnalyzed() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("imba-tracker-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("imba-brain-analyzed.json")

        let meetingUUID = UUID()
        let upperID = meetingUUID.uuidString.uppercased()
        let lowerID = meetingUUID.uuidString.lowercased()

        let tracker1 = ImbaBrainAnalysisTracker(fileURL: fileURL)
        #expect(tracker1.isAnalyzed(meetingId: upperID) == false)

        tracker1.markInFlight(meetingId: upperID)
        #expect(tracker1.isInFlight(meetingId: lowerID) == true)

        tracker1.markAnalyzed(
            meetingId: upperID,
            assignedProjects: ["cim-uc"],
            pendingCount: 2,
            needsUserConfirmation: true
        )
        #expect(tracker1.isInFlight(meetingId: lowerID) == false)
        #expect(tracker1.isAnalyzed(meetingId: lowerID) == true)
        #expect(FileManager.default.fileExists(atPath: fileURL.path) == true)

        // Fresh instance reading the same persisted file must remember the analyzed session.
        let tracker2 = ImbaBrainAnalysisTracker(fileURL: fileURL)
        #expect(tracker2.isAnalyzed(meetingId: upperID) == true)
        let record = try #require(tracker2.record(for: lowerID))
        #expect(record.assignedProjects == ["cim-uc"])
        #expect(record.pendingCount == 2)
        #expect(record.needsUserConfirmation == true)

        tracker2.clear(meetingId: upperID)
        #expect(tracker2.isAnalyzed(meetingId: lowerID) == false)
        let tracker3 = ImbaBrainAnalysisTracker(fileURL: fileURL)
        #expect(tracker3.isAnalyzed(meetingId: lowerID) == false)
    }

    @Test func automaticBackfillProcessesUnanalyzedSkipsDoneReassignsUnclassifiedAndSendsSingleSummaryNotification() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("imba-backfill-ok-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let trackerURL = tempDir.appendingPathComponent("imba-brain-analyzed.json")
        let tracker = ImbaBrainAnalysisTracker(fileURL: trackerURL)
        let baseDate = AccountMeeting.date("2026-12-15T12:00:00.000Z")!

        let alreadyDone = try makeCompletedSession(
            tempDir: tempDir,
            title: "Ya analizada",
            projectId: "LCI",
            startedAt: baseDate,
            transcriptLine: "Esta reunión ya fue procesada."
        )
        let unclassifiedHighConf = try makeCompletedSession(
            tempDir: tempDir,
            title: "Reunión madera CIM UC",
            projectId: nil,
            startedAt: baseDate.addingTimeInterval(3600),
            transcriptLine: "Revisamos los ensayos de madera de CENAMAD."
        )
        let pendingMeeting1 = try makeCompletedSession(
            tempDir: tempDir,
            title: "Comité LCI",
            projectId: "LCI",
            startedAt: baseDate.addingTimeInterval(7200),
            transcriptLine: "Tal vez aprobemos el presupuesto la próxima semana."
        )
        let pendingMeeting2 = try makeCompletedSession(
            tempDir: tempDir,
            title: "Sync SUP",
            projectId: "SUP",
            startedAt: baseDate.addingTimeInterval(10800),
            transcriptLine: "Queda por confirmar la fecha de entrega con el cliente."
        )

        tracker.markAnalyzed(
            meetingId: alreadyDone.id.uuidString,
            assignedProjects: ["lci"],
            pendingCount: 0,
            needsUserConfirmation: false
        )

        let localProjects = [
            Project(id: "cim-uc", name: "CIM UC", aliases: [ProjectAlias("CENAMAD")]),
            Project(id: "lci", name: "LCI", aliases: []),
            Project(id: "sup", name: "SUP", aliases: []),
        ]

        let host = "backfill-ok-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!

        final class Capture: @unchecked Sendable {
            private let lock = NSLock()
            var syncedProjectPaths: [String] = []
            var analyzedMeetingPaths: [String] = []
            var batchCallbacks: [(meetings: Int, items: Int)] = []
            var reviewNotificationsCount = 0

            func addProjectPath(_ p: String) { lock.withLock { syncedProjectPaths.append(p) } }
            func addAnalyzePath(_ p: String) { lock.withLock { analyzedMeetingPaths.append(p) } }
            func addBatchCallback(meetings: Int, items: Int) { lock.withLock { batchCallbacks.append((meetings, items)) } }
            func incNotification() { lock.withLock { reviewNotificationsCount += 1 } }
        }
        let capture = Capture()

        let unclassifiedID = unclassifiedHighConf.id.uuidString.lowercased()
        let pending1ID = pendingMeeting1.id.uuidString.lowercased()
        let pending2ID = pendingMeeting2.id.uuidString.lowercased()

        ContextAnalyzeFixtureHTTP.register(host: host) { request, _ in
            let path = request.url?.path ?? ""
            if request.httpMethod == "PUT", path.hasPrefix("/account/v1/projects/") {
                capture.addProjectPath(path)
                let id = String(path.split(separator: "/").last ?? "")
                return (200, makeFixtureJSON([
                    "project": [
                        "id": id,
                        "name": id.uppercased(),
                        "revision": 1,
                        "archived": false,
                        "deleted": false,
                    ],
                ]))
            }
            capture.addAnalyzePath(path)
            if path.contains(unclassifiedID) {
                return (200, makeFixtureJSON([
                    "meetingId": unclassifiedID,
                    "analysis": [
                        "assigned_projects": ["cim-uc"],
                        "needs_user_confirmation": false,
                    ],
                    "persisted": [
                        "segments_saved": 1,
                        "tasks_created": 1,
                        "decisions_created": 0,
                        "findings_saved": 1,
                        "held_back": 0,
                    ],
                ]))
            }
            if path.contains(pending1ID) {
                return (200, makeFixtureJSON([
                    "meetingId": pending1ID,
                    "analysis": [
                        "assigned_projects": ["lci"],
                        "needs_user_confirmation": true,
                    ],
                    "persisted": [
                        "segments_saved": 1,
                        "tasks_created": 0,
                        "decisions_created": 0,
                        "findings_saved": 2,
                        "held_back": 2,
                    ],
                ]))
            }
            return (200, makeFixtureJSON([
                "meetingId": pending2ID,
                "analysis": [
                    "assigned_projects": ["sup"],
                    "needs_user_confirmation": true,
                ],
                "persisted": [
                    "segments_saved": 1,
                    "tasks_created": 0,
                    "decisions_created": 0,
                    "findings_saved": 1,
                    "held_back": 1,
                ],
            ]))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }

        let token = NotificationCenter.default.addObserver(
            forName: .imbaContextReviewPending,
            object: nil,
            queue: nil
        ) { note in
            if note.userInfo?["isBatchSummary"] as? Bool == true {
                capture.incNotification()
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let summary = await RecordingCoordinator.runAutomaticImbaBrainBackfill(
            sessions: [alreadyDone, unclassifiedHighConf, pendingMeeting1, pendingMeeting2],
            recordingsRoot: tempDir,
            target: .init(
                origin: origin,
                bearerToken: "tok-backfill",
                session: ContextAnalyzeFixtureHTTP.makeSession()
            ),
            tracker: tracker,
            localProjects: localProjects,
            syncLocalProjects: true,
            interRequestDelayNanoseconds: 0,
            onBatchReviewPending: { meetings, items, _ in
                capture.addBatchCallback(meetings: meetings, items: items)
            }
        )

        #expect(summary.scannedCount == 4)
        #expect(summary.skippedAlreadyAnalyzedCount == 1)
        #expect(summary.analyzedCount == 3)
        #expect(summary.reassignedCount == 1)
        #expect(summary.pendingReviewMeetingsCount == 2)
        #expect(summary.pendingReviewItemsCount == 3)
        #expect(summary.stoppedEarlyDueToTransientError == false)

        // Synced all 3 active local projects to cloud catalog.
        #expect(capture.syncedProjectPaths.count == 3)
        // Only the 3 unanalyzed meetings were sent; alreadyDone was skipped.
        #expect(capture.analyzedMeetingPaths.count == 3)
        #expect(!capture.analyzedMeetingPaths.contains(where: { $0.contains(alreadyDone.id.uuidString.lowercased()) }))

        // All 3 newly analyzed meetings are persisted in tracker.
        let persistedTracker = ImbaBrainAnalysisTracker(fileURL: trackerURL)
        #expect(persistedTracker.isAnalyzed(meetingId: unclassifiedID) == true)
        #expect(persistedTracker.isAnalyzed(meetingId: pending1ID) == true)
        #expect(persistedTracker.isAnalyzed(meetingId: pending2ID) == true)

        // Unclassified high-confidence session was refiled under CIM UC.
        let reloadedSessions = RecordingStore.sessions(in: tempDir)
        let refiled = try #require(reloadedSessions.first(where: { $0.id == unclassifiedHighConf.id }))
        #expect(refiled.eventSnapshot?.projectId == "CIM UC")
        #expect(refiled.folderPath?.hasPrefix("CIM UC/") == true)

        // Exactly 1 summary notification was emitted for the 2 meetings needing review (no spam).
        #expect(capture.batchCallbacks.count == 1)
        #expect(capture.batchCallbacks.first?.meetings == 2)
        #expect(capture.batchCallbacks.first?.items == 3)
        #expect(capture.reviewNotificationsCount == 1)

        // Bilingual batch notification copy sanity check.
        let batchBody = NotificationCopy.pendingReviewBatchBody(meetingsCount: 2, pendingCount: 3)
        #expect(batchBody.contains("3"))
        #expect(batchBody.contains("2"))
    }

    @Test func automaticBackfillStopsEarlyOn503AndOfflineWithoutMarkingAnalyzed() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("imba-backfill-err-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let trackerURL = tempDir.appendingPathComponent("imba-brain-analyzed.json")
        let tracker = ImbaBrainAnalysisTracker(fileURL: trackerURL)
        let baseDate = AccountMeeting.date("2026-12-15T14:00:00.000Z")!

        let session1 = try makeCompletedSession(
            tempDir: tempDir,
            title: "Reunión 1",
            projectId: "LCI",
            startedAt: baseDate.addingTimeInterval(3600),
            transcriptLine: "Primera reunión sin analizar."
        )
        let session2 = try makeCompletedSession(
            tempDir: tempDir,
            title: "Reunión 2",
            projectId: "SUP",
            startedAt: baseDate,
            transcriptLine: "Segunda reunión sin analizar."
        )

        // 1. Worker returns 503 on first meeting -> stops batch immediately, marks 0 analyzed.
        let host503 = "backfill-503-\(UUID().uuidString.lowercased()).example.invalid"
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func inc() { lock.withLock { count += 1 } }
        }
        let calls503 = Counter()

        ContextAnalyzeFixtureHTTP.register(host: host503) { _, _ in
            calls503.inc()
            return (503, makeFixtureJSON(["error": "context_llm_unconfigured"]))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host503) }

        let summary503 = await RecordingCoordinator.runAutomaticImbaBrainBackfill(
            sessions: [session1, session2],
            recordingsRoot: tempDir,
            target: .init(
                origin: URL(string: "https://\(host503)")!,
                bearerToken: "tok-503",
                session: ContextAnalyzeFixtureHTTP.makeSession()
            ),
            tracker: tracker,
            localProjects: [],
            syncLocalProjects: false,
            interRequestDelayNanoseconds: 0
        )

        #expect(summary503.analyzedCount == 0)
        #expect(summary503.stoppedEarlyDueToTransientError == true)
        #expect(calls503.count == 1)
        #expect(tracker.isAnalyzed(meetingId: session1.id.uuidString) == false)
        #expect(tracker.isAnalyzed(meetingId: session2.id.uuidString) == false)
        #expect(tracker.isInFlight(meetingId: session1.id.uuidString) == false)
        #expect(tracker.isInFlight(meetingId: session2.id.uuidString) == false)

        // 2. Offline network error -> stops batch immediately, marks 0 analyzed.
        let hostOffline = "backfill-offline-\(UUID().uuidString.lowercased()).example.invalid"
        let callsOffline = Counter()

        ContextAnalyzeFixtureHTTP.register(host: hostOffline) { _, _ in
            callsOffline.inc()
            throw URLError(.notConnectedToInternet)
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: hostOffline) }

        let summaryOffline = await RecordingCoordinator.runAutomaticImbaBrainBackfill(
            sessions: [session1, session2],
            recordingsRoot: tempDir,
            target: .init(
                origin: URL(string: "https://\(hostOffline)")!,
                bearerToken: "tok-offline",
                session: ContextAnalyzeFixtureHTTP.makeSession()
            ),
            tracker: tracker,
            localProjects: [],
            syncLocalProjects: false,
            interRequestDelayNanoseconds: 0
        )

        #expect(summaryOffline.analyzedCount == 0)
        #expect(summaryOffline.stoppedEarlyDueToTransientError == true)
        #expect(callsOffline.count == 1)
        #expect(tracker.isAnalyzed(meetingId: session1.id.uuidString) == false)
        #expect(tracker.isAnalyzed(meetingId: session2.id.uuidString) == false)
    }

    @Test func boundedAnalyzeBodySerializesStartedAtAndNearbyMeetingsAndPreservesThemWhenTruncatingTranscript() throws {
        let nearby = [
            NearbyScheduledMeeting(
                dedupKey: "account:part:mtg-100",
                title: "Reunión CIM UC",
                startTs: "2026-12-17T14:00:00Z",
                endTs: "2026-12-17T15:00:00Z",
                minutesDelta: -5,
                attendees: [.init(name: "Ana", email: "ana@uc.cl")],
                organizerEmail: "gabriel@imba.dev",
                recommendedProjectId: "proj-cim",
                recommendedProjectName: "CIM UC"
            )
        ]
        let oversizedTranscript = String(repeating: "Revisamos los pendientes del proyecto CIM UC con Ana. ", count: 14_000)
        let req = MeetingContextAnalysisRequest(
            transcriptText: oversizedTranscript,
            title: "Llamada ad-hoc",
            date: "2026-12-17",
            startedAt: "2026-12-17T14:05:00Z",
            currentProject: "Unclassified",
            nearbyMeetings: nearby
        )
        let body = try ProjectContextEngineClient.boundedAnalyzeBody(request: req)
        let serialized = try JSONSerialization.data(withJSONObject: body)
        #expect(serialized.count <= ProjectContextEngineClient.maxAnalyzePayloadBytes)
        #expect(body["startedAt"] as? String == "2026-12-17T14:05:00Z")
        let encodedNearby = try #require(body["nearbyMeetings"] as? [[String: Any]])
        #expect(encodedNearby.count == 1)
        #expect(encodedNearby[0]["dedupKey"] as? String == "account:part:mtg-100")
        #expect(encodedNearby[0]["recommendedProjectId"] as? String == "proj-cim")
        let encodedAttendees = try #require(encodedNearby[0]["attendees"] as? [[String: Any]])
        #expect(encodedAttendees.first?["email"] as? String == "ana@uc.cl")

        // Tight budget drops/compacts oversized nearbyMeetings without failing.
        let tightBody = try ProjectContextEngineClient.boundedAnalyzeBody(
            request: MeetingContextAnalysisRequest(
                transcriptText: "Hola equipo",
                title: "Sync",
                date: "2026-12-17",
                startedAt: "2026-12-17T14:05:00Z",
                nearbyMeetings: Array(repeating: nearby[0], count: 5)
            ),
            maxPayloadBytes: 240
        )
        let tightBytes = try JSONSerialization.data(withJSONObject: tightBody).count
        #expect(tightBytes <= 240)
        #expect((tightBody["transcriptText"] as? String)?.isEmpty == false)
    }

    @Test func analyzeMeetingUses120sTimeoutAndDecodesDecisionsPassAndPlanner() async throws {
        let host = "analyze-v2-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        final class Capture: @unchecked Sendable { var timeout: TimeInterval = 0 }
        let capture = Capture()

        ContextAnalyzeFixtureHTTP.register(host: host) { req, _ in
            capture.timeout = req.timeoutInterval
            return (200, Data("""
            {
              "meetingId": "mtg-v2",
              "analysis": { "assigned_projects": ["proj-1"], "needs_user_confirmation": true },
              "persisted": { "segments_saved": 1, "tasks_created": 0, "decisions_created": 0, "findings_saved": 1, "held_back": 1 },
              "decisions_pass": {
                "attempted": true,
                "resolved": 0,
                "remaining": 1,
                "suggestions": ["Confirmar fecha con Ana"],
                "contradictions": []
              },
              "planner": {
                "sessionId": "mtg-v2",
                "reviewState": "draft",
                "tasks": [
                  {
                    "id": "find_1",
                    "title": "Enviar informe",
                    "status": "conditional_unconfirmed",
                    "ownerDisplay": "Ana",
                    "ownerConfirmed": false,
                    "ambiguousDate": true,
                    "conditional": true,
                    "requiresHumanConfirmation": true,
                    "evidence": { "sourceRef": "text:0:14", "quote": "Enviar informe", "hasEvidence": true }
                  }
                ],
                "decisions": [],
                "geminiDecisions": { "enabled": true, "executed": true, "suggestions": ["Confirmar fecha con Ana"], "contradictions": [], "overwroteTranscript": false },
                "transcriptPreservedUntouched": true
              }
            }
            """.utf8))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }

        let response = try await ProjectContextEngineClient.analyzeMeeting(
            origin: origin,
            bearerToken: "tok",
            meetingId: "mtg-v2",
            request: MeetingContextAnalysisRequest(transcriptText: "Enviar informe si se aprueba"),
            session: ContextAnalyzeFixtureHTTP.makeSession()
        )
        #expect(capture.timeout == 120)
        #expect(response.decisionsPass?.attempted == true)
        #expect(response.decisionsPass?.suggestions == ["Confirmar fecha con Ana"])
        #expect(response.planner?.reviewState == "draft")
        #expect(response.planner?.tasks.first?.conditional == true)
        #expect(response.planner?.geminiDecisions?.executed == true)
    }

    @Test func projectLivingBundlePayloadDecodesGuestWithNilMarkdownAndV2Fields() throws {
        let json = """
        {
          "ok": true,
          "schema": "imba.project_context.v2",
          "projectId": "proj-guest",
          "projectName": "Guest Project",
          "role": "guest",
          "historicalScope": "from_join",
          "implementationVerified": true,
          "counts": { "blocked": 1, "openTasks": 2, "activeDecisions": 3, "unverifiedClaims": 0, "ideas": 1, "pendingReview": 0 },
          "entities": {
            "tasks": [{ "id": "tsk_1", "title": "Verify OAuth", "status": "blocked", "priority": "high", "source": { "type": "meeting", "id": "mtg_1", "occurredAt": "2026-12-17" } }],
            "decisions": [{ "id": "dec_1", "kind": "technical_decision", "claimStatus": "accepted", "title": "Stateless MCP" }],
            "meetings": [
              { "id": "mtg_1", "title": "Prod Readiness Sync", "date": "2026-12-17", "source": "owned", "initiatives": ["mcp-v2"] },
              { "id": "mtg_2", "title": "Shared Weekly", "date": "2026-12-16", "source": "publication", "initiatives": [] }
            ],
            "emails": [{ "id": "eml_1", "subject": "Re: OAuth", "summary": "Token refresh", "date": "2026-12-16", "untrusted": true }]
          },
          "truncated": { "tasks": 0, "decisions": 1 },
          "capabilities": { "read": true, "export": false, "write": false }
        }
        """
        let bundle = try JSONDecoder().decode(ProjectLivingBundlePayload.self, from: Data(json.utf8))
        #expect(bundle.effectiveSchema == "imba.project_context.v2")
        #expect(bundle.role == .guest)
        #expect(bundle.contextMarkdown == nil)
        #expect(bundle.tasksMarkdown == nil)
        #expect(bundle.decisionsMarkdown == nil)
        #expect(bundle.effectiveCounts?.blocked == 1)
        #expect(bundle.effectiveEntities?.tasks?.first?.id == "tsk_1")
        #expect(bundle.effectiveEntities?.meetings?.count == 2)
        #expect(bundle.effectiveEntities?.meetings?.first?.source == "owned")
        #expect(bundle.effectiveEntities?.meetings?.last?.source == "publication")
        #expect(bundle.effectiveEntities?.emails?.first?.subject == "Re: OAuth")
        #expect(bundle.effectiveTruncated?["decisions"] == 1)
        #expect(bundle.capabilities?.export == false)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bundle-guest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try ProjectContextEngineClient.writeLocalBundle(bundle, root: root)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("CONTEXT.md").path))
    }

    @Test func contextItemsUpdateAndRevokeSendPatchAndDelete() async throws {
        let host = "ctx-items-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        final class Capture: @unchecked Sendable { var methods: [String] = []; var paths: [String] = [] }
        let capture = Capture()

        ContextAnalyzeFixtureHTTP.register(host: host) { req, _ in
            capture.methods.append(req.httpMethod ?? "")
            capture.paths.append(req.url?.path ?? "")
            if req.httpMethod == "PATCH" {
                return (200, Data("""
                {"ok":true,"item":{"id":"ci_1","ownerUserId":"u1","projectId":"p1","artifactKind":"technical_decision","claimStatus":"accepted","title":"Updated","bodyMd":"","sourceType":"meeting","sourceId":"m1","sourceRef":"","repoFullName":"","excerptQuote":"Quoted","untrustedEvidence":false,"authorUserId":"u1","occurredAt":"2026-12-17","visibility":"project_shared","revision":2,"createdAt":"2026-12-17","updatedAt":"2026-12-17"}}
                """.utf8))
            }
            return (200, Data(#"{"ok":true,"id":"ci_1","projectId":"p1","revokedAt":"2026-12-17","revision":3}"#.utf8))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }
        let session = ContextAnalyzeFixtureHTTP.makeSession()

        let updated = try await ProjectContextEngineClient.updateContextItem(
            origin: origin, bearerToken: "tok", projectId: "p1", itemId: "ci_1",
            request: UpdateEpistemicContextItemRequest(claimStatus: .accepted, title: "Updated", expectedRevision: 1),
            session: session
        )
        #expect(updated.claimStatus == .accepted)
        #expect(updated.revision == 2)

        let revoked = try await ProjectContextEngineClient.revokeContextItem(
            origin: origin, bearerToken: "tok", projectId: "p1", itemId: "ci_1", session: session
        )
        #expect(revoked.ok && revoked.revision == 3)
        #expect(capture.methods == ["PATCH", "DELETE"])
        #expect(capture.paths == [
            "/account/v1/context/projects/p1/context-items/ci_1",
            "/account/v1/context/projects/p1/context-items/ci_1",
        ])
    }

    @Test @MainActor func imbaBrainTrackerReconcileAndUnclassifiedRefileConsistency() throws {
        let tracker = ImbaBrainAnalysisTracker(fileURL: nil)
        // Unanalyzed meeting with empty server results stays nil.
        tracker.reconcile(meetingId: "m-none", hasServerResults: false, pendingCount: 0, needsUserConfirmation: false)
        #expect(tracker.state(for: "m-none") == nil)

        // Failed meeting with actual server findings recovers to .review, then .ready when resolved.
        tracker.markFailed(meetingId: "m-fail")
        #expect(tracker.state(for: "m-fail") == .failed)
        tracker.reconcile(meetingId: "m-fail", hasServerResults: true, pendingCount: 1, needsUserConfirmation: true)
        #expect(tracker.state(for: "m-fail") == .review)
        tracker.reconcile(meetingId: "m-fail", hasServerResults: true, pendingCount: 0, needsUserConfirmation: false)
        #expect(tracker.state(for: "m-fail") == .ready)

        // Unclassified check treats nil, empty, and "Unclassified" identically.
        #expect(RecordingCoordinator.isUnassignedProjectReference(nil))
        #expect(RecordingCoordinator.isUnassignedProjectReference(""))
        #expect(RecordingCoordinator.isUnassignedProjectReference("Unclassified"))
        #expect(RecordingCoordinator.isUnassignedProjectReference("unclassified"))
        #expect(!RecordingCoordinator.isUnassignedProjectReference("CIM UC"))

        // Refile helper updates eventSnapshot?.projectId and moves folder out of Unclassified.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("refile-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let startedAt = Date(timeIntervalSince1970: 1_765_980_000)
        let ev = UnifiedEvent(
            dedupKey: "adhoc:1",
            title: "Llamada con Nico",
            startTs: startedAt,
            endTs: startedAt.addingTimeInterval(1800),
            isAllDay: false,
            status: "confirmed",
            winnerAccountEmail: "gabriel@imba.dev",
            projectId: "Unclassified",
            sourcesJSON: "[]"
        )
        var session = RecordingSession(event: ev, notePath: nil, startedAt: startedAt)
        session.folderPath = "Unclassified/2026-12-17-llamada"
        try FileManager.default.createDirectory(at: session.folderURL(in: root), withIntermediateDirectories: true)
        session.save(in: root)

        let refiled = RecordingCoordinator.refileSessionUpdatingProjectSnapshot(
            session: session,
            fallbackEvent: ev,
            projectName: "CIM UC",
            recordingsRoot: root
        )
        #expect(refiled.eventSnapshot?.projectId == "CIM UC")
        #expect(refiled.folderPath?.hasPrefix("CIM UC/") == true)
    }

    @Test @MainActor func trackerReconcileDoesNotRewriteUnchangedRecordOrTriggerReloadLoop() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("tracker-loop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("imba-brain-analyzed.json")
        let tracker = ImbaBrainAnalysisTracker(fileURL: fileURL)

        let meetingId = "mtg-unchanged-\(UUID().uuidString.lowercased())"
        tracker.markAnalyzed(
            meetingId: meetingId,
            assignedProjects: ["proj-1"],
            pendingCount: 0,
            needsUserConfirmation: false
        )
        // Drain the async main-queue notification posted by markAnalyzed before observing reconcile().
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let baselineData = try Data(contentsOf: fileURL)
        let baselineMtime = try FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date

        final class NotifyBox: @unchecked Sendable {
            var statuses: [String] = []
        }
        let box = NotifyBox()
        let observer = NotificationCenter.default.addObserver(
            forName: .imbaBrainAnalysisStateChanged,
            object: nil,
            queue: .main
        ) { note in
            guard (note.userInfo?["meetingId"] as? String) == meetingId,
                  let status = note.userInfo?["status"] as? String else { return }
            box.statuses.append(status)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let host = "reconcile-loop-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        final class FetchCounter: @unchecked Sendable { var count = 0 }
        let fetchCounter = FetchCounter()
        ContextAnalyzeFixtureHTTP.register(host: host) { _, _ in
            fetchCounter.count += 1
            return (200, Data(#"{"meetingId":"\#(meetingId)","findings":[],"segmentsNeedingReview":[],"pendingCount":0}"#.utf8))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }
        let session = ContextAnalyzeFixtureHTTP.makeSession()

        // Simulate loadFindings() fetching an unchanged empty response and calling reconcile().
        let response = try await ProjectContextEngineClient.fetchMeetingFindings(
            origin: origin, bearerToken: "tok", meetingId: meetingId, session: session
        )
        let didChange = tracker.reconcile(
            meetingId: meetingId,
            hasServerResults: !response.findings.isEmpty || !response.segmentsNeedingReview.isEmpty,
            pendingCount: response.pendingCount,
            needsUserConfirmation: response.pendingCount > 0
        )
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        #expect(didChange == false)
        #expect(fetchCounter.count == 1)
        #expect(box.statuses.isEmpty)
        #expect(try Data(contentsOf: fileURL) == baselineData)
        let afterMtime = try FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date
        #expect(afterMtime == baselineMtime)

        // When state genuinely changes (e.g. .failed -> .review after timeout recovery),
        // reconcile emits "reconciled" (never "analyzed"), which must not trigger loadFindings().
        tracker.markFailed(meetingId: meetingId)
        let recovered = tracker.reconcile(
            meetingId: meetingId,
            hasServerResults: true,
            pendingCount: 1,
            needsUserConfirmation: true
        )
        #expect(recovered == true)
        #expect(tracker.state(for: meetingId) == .review)
        #expect(!MeetingFindingsReviewCard.shouldReloadFindings(onStateChangeStatus: "reconciled", wasQueued: false, isQueued: false))
        #expect(!MeetingFindingsReviewCard.shouldReloadFindings(onStateChangeStatus: "reconciled", wasQueued: true, isQueued: false))
        #expect(MeetingFindingsReviewCard.shouldReloadFindings(onStateChangeStatus: "analyzed", wasQueued: false, isQueued: false))
    }

    @Test func ontologyPeopleAndProjectCardSyncRoundTrips() async throws {
        let host = "ontology-sync-\(UUID().uuidString.lowercased()).example.invalid"
        let origin = URL(string: "https://\(host)")!
        final class Capture: @unchecked Sendable { var calls: [(String, String)] = [] }
        let capture = Capture()

        ContextAnalyzeFixtureHTTP.register(host: host) { req, _ in
            let method = req.httpMethod ?? ""
            let path = req.url?.path ?? ""
            capture.calls.append((method, path))
            if path == "/account/v1/context/organizations", method == "POST" {
                return (201, Data(#"{"ok":true,"organization":{"id":"org_1","name":"Imba","kind":"client","notes":"","archived":false,"revision":1,"updatedAt":"2026-12-17T00:00:00Z"}}"#.utf8))
            }
            if path == "/account/v1/context/people/sync", method == "POST" {
                return (200, Data(#"{"ok":true,"syncedCount":1,"people":[{"id":"per_1","name":"Gabriel","aliases":["Gabo"],"emails":["gabriel@imba.dev"],"archived":false,"notes":"","revision":1,"projectRoles":[{"projectId":"proj_1","role":"owner","updatedAt":"2026-12-17T00:00:00Z"}],"updatedAt":"2026-12-17T00:00:00Z"}]}"#.utf8))
            }
            if path == "/account/v1/context/people/per_1/roles/proj_1", method == "PUT" {
                return (200, Data(#"{"ok":true,"role":{"projectId":"proj_1","role":"admin","updatedAt":"2026-12-17T00:00:00Z"}}"#.utf8))
            }
            if path == "/account/v1/context/projects/proj_1/card" {
                return (200, Data(#"{"ok":true,"projectId":"proj_1","ownerUserId":"u1","card":{"projectId":"proj_1","organizationId":"org_1","summary":"Context engine","activeGoals":["Ship v2"],"keyEntities":["ImbaBrain"],"domains":["imba.dev"],"aliases":["Imba"],"disambiguationHints":"Internal platform","antiSignals":[],"revision":2,"updatedAt":"2026-12-17T00:00:00Z"}}"#.utf8))
            }
            return (404, Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { ContextAnalyzeFixtureHTTP.unregister(host: host) }
        let session = ContextAnalyzeFixtureHTTP.makeSession()

        let org = try await ProjectContextEngineClient.upsertOrganization(
            origin: origin, bearerToken: "tok",
            organization: .init(id: "org_1", name: "Imba", kind: "client"),
            session: session
        )
        #expect(org.id == "org_1" && org.kind == "client" && org.revision == 1)

        let sync = try await ProjectContextEngineClient.syncPeople(
            origin: origin, bearerToken: "tok",
            people: [.init(id: "per_1", name: "Gabriel", aliases: ["Gabo"], emails: ["gabriel@imba.dev"], projectRoles: [.init(projectId: "proj_1", role: "owner")])],
            session: session
        )
        #expect(sync.ok && sync.syncedCount == 1 && sync.people.first?.projectRoles.first?.role == "owner")

        let role = try await ProjectContextEngineClient.upsertPersonProjectRole(
            origin: origin, bearerToken: "tok", personId: "per_1", projectId: "proj_1", role: "admin", session: session
        )
        #expect(role.role == "admin")

        let cardRes = try await ProjectContextEngineClient.upsertProjectCard(
            origin: origin, bearerToken: "tok", projectId: "proj_1",
            request: .init(organizationId: "org_1", summary: "Context engine", activeGoals: ["Ship v2"], domains: ["imba.dev"]),
            session: session
        )
        #expect(cardRes.card?.revision == 2 && cardRes.card?.activeGoals == ["Ship v2"])
        #expect(capture.calls.map { "\($0.0) \($0.1)" } == [
            "POST /account/v1/context/organizations",
            "POST /account/v1/context/people/sync",
            "PUT /account/v1/context/people/per_1/roles/proj_1",
            "PUT /account/v1/context/projects/proj_1/card",
        ])
    }
}
