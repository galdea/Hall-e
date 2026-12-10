import Foundation
import Testing
@testable import HallE

/// Regressions for the 2026-12 app audit: every test here fails on the code as
/// it stood before the audit fixes and passes after them.
@Suite("Audit findings regressions", .serialized)
struct AuditFindingsRegressionTests {
    private let origin = URL(string: "https://account.example.test")!

    private func tempRoot(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeEvent(title: String) -> UnifiedEvent {
        UnifiedEvent(
            dedupKey: "local:audit-\(UUID().uuidString)",
            title: title,
            startTs: Date(timeIntervalSince1970: 1_796_000_000),
            endTs: Date(timeIntervalSince1970: 1_796_001_800),
            isAllDay: false,
            status: "confirmed",
            effectiveResponse: nil,
            meetingURL: nil,
            location: nil,
            descriptionText: nil,
            htmlLink: nil,
            organizerEmail: nil,
            attendeesJSON: nil,
            iCalUID: nil,
            winnerAccountEmail: "owner@example.com",
            projectId: "Atlas",
            projectConfidence: 1.0,
            sourcesJSON: "[]"
        )
    }

    private func account() -> AccountConnection {
        AccountConnection(
            origin: origin,
            credentials: AccountCredentials(userId: "user-audit", token: "tok-audit", expiresAt: 9_999_999_999_999)
        )
    }

    private func api() -> AccountAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuditFixtureHTTP.self]
        return AccountAPI(origin: origin, session: URLSession(configuration: config))
    }

    private func context(features: AccountFeatures) -> RecordingCoordinator.AccountCloudExecutionContext {
        let connection = account()
        return RecordingCoordinator.AccountCloudExecutionContext(
            account: connection,
            partition: AccountCalendarCache.partition(origin, connection.credentials.userId),
            api: api(),
            features: features,
            existingMeetings: [],
            project: nil,
            language: .spanish,
            enqueuePendingDelivery: { _ in },
            triggerBackgroundSync: {}
        )
    }

    private let byoAvailable = CloudFallbackPolicy.Availability(
        accountCloudAvailable: true,
        elevenLabsConfigured: true, elevenLabsConsented: true
    )

    private func storedSession(title: String, in root: URL) throws -> RecordingSession {
        var session = RecordingSession(event: makeEvent(title: title), notePath: nil)
        session.folderPath = "Atlas/\(UUID().uuidString)"
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session.state = .completed
        try FileManager.default.createDirectory(at: session.folderURL(in: root), withIntermediateDirectories: true)
        try Data("audit-audio".utf8).write(to: session.micURL(in: root))
        try session.persist(in: root)
        return session
    }

    private func pendingTranscript(_ session: RecordingSession) -> Transcript {
        Transcript(sessionID: session.id, localeUsed: "es", segments: [],
                   status: .pending, source: "sfspeech-on-device")
    }

    // MARK: - Finding 2: manifest conflict must never re-upload to a BYO provider

    @Test @MainActor func manifestConflictOnEveryCandidateNeverFallsBackToABYOProvider() async throws {
        let root = try tempRoot("manifest-conflict")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try storedSession(title: "Manifest Conflict", in: root)

        let meetingID = AccountCloudTranscriptionService.meetingID(for: session, account: account())
        let recordingID = AccountCloudTranscriptionService.recordingID(for: session)
        AuditFixtureHTTP.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/meetings/\(meetingID)"), request.httpMethod == "PUT" {
                return (200, Data(#"{"ok":true}"#.utf8))
            }
            if path.hasSuffix("/recordings/\(recordingID)"), request.httpMethod == "PUT" {
                // The server already holds this recording under another provider.
                return (409, Data(#"{"error":"manifest_conflict"}"#.utf8))
            }
            return (404, Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        var fallbackEngines: [SolvedTranscriptionEngine] = []
        let result = await RecordingCoordinator.transcribeAccountCloudWithFallback(
            session: session,
            prior: pendingTranscript(session),
            preference: .auto,
            languagePreference: .spanish,
            availability: byoAvailable,
            recordingsRoot: root,
            accountContext: context(features: AccountFeatures(audioStorage: true)),
            runFallback: { engine, latest, _ in
                fallbackEngines.append(engine)
                return (latest, Transcript(sessionID: latest.id, localeUsed: "es", segments: [],
                                           status: .completed, source: "elevenlabs:scribe_v2"))
            }
        )

        #expect(fallbackEngines.isEmpty)
        #expect(result == nil)
    }

    // MARK: - Finding 3: a user-initiated import never silently switches to a paid provider

    @Test @MainActor func userInitiatedImportDoesNotFallBackToAPaidProviderWithoutReconfirmation() async throws {
        let root = try tempRoot("import-fallback")
        defer { try? FileManager.default.removeItem(at: root) }
        var session = try storedSession(title: "Imported Batch", in: root)
        session.importedAudio = ImportedAudioSource(
            originalFileName: "entrevista.m4a",
            sha256: String(repeating: "a", count: 64),
            importedAt: Date(timeIntervalSince1970: 1_796_000_000)
        )
        try session.persist(in: root)

        let meetingID = AccountCloudTranscriptionService.meetingID(for: session, account: account())
        let recordingID = AccountCloudTranscriptionService.recordingID(for: session)
        AuditFixtureHTTP.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/meetings/\(meetingID)"), request.httpMethod == "PUT" {
                return (200, Data(#"{"ok":true}"#.utf8))
            }
            if path.hasSuffix("/recordings/\(recordingID)"), request.httpMethod == "PUT" {
                return (400, Data(#"{"error":"provider_not_allowed"}"#.utf8))
            }
            return (404, Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        var fallbackEngines: [SolvedTranscriptionEngine] = []
        _ = await RecordingCoordinator.transcribeAccountCloudWithFallback(
            session: session,
            prior: pendingTranscript(session),
            preference: .auto,
            languagePreference: .spanish,
            availability: byoAvailable,
            recordingsRoot: root,
            accountContext: context(features: AccountFeatures(audioStorage: true)),
            runFallback: { engine, latest, _ in
                fallbackEngines.append(engine)
                return (latest, Transcript(sessionID: latest.id, localeUsed: "es", segments: [],
                                           status: .completed, source: "elevenlabs:scribe_v2"))
            }
        )

        // The import cost sheet quoted US$0.00 for the account cloud. Surface the
        // failure instead of billing a BYO provider the user never confirmed.
        #expect(fallbackEngines.isEmpty)
        let persisted = try #require(RecordingStore.sessions(in: root).first(where: { $0.id == session.id }))
        #expect(persisted.transcriptStatus == .failed)
    }

    // MARK: - Finding 4: the rejection code is persisted before the fallback runs

    @Test @MainActor func preTranscriptionRejectionIsPersistedBeforeTheFallbackRuns() async throws {
        let root = try tempRoot("persist-error-code")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try storedSession(title: "Provider Not Allowed", in: root)

        let meetingID = AccountCloudTranscriptionService.meetingID(for: session, account: account())
        let recordingID = AccountCloudTranscriptionService.recordingID(for: session)
        AuditFixtureHTTP.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/meetings/\(meetingID)"), request.httpMethod == "PUT" {
                return (200, Data(#"{"ok":true}"#.utf8))
            }
            if path.hasSuffix("/recordings/\(recordingID)"), request.httpMethod == "PUT" {
                return (400, Data(#"{"error":"provider_not_allowed"}"#.utf8))
            }
            return (404, Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        final class Handoff: @unchecked Sendable { var session: RecordingSession? }
        let handoff = Handoff()
        var fallbackEngines: [SolvedTranscriptionEngine] = []
        _ = await RecordingCoordinator.transcribeAccountCloudWithFallback(
            session: session,
            prior: pendingTranscript(session),
            preference: .auto,
            languagePreference: .spanish,
            availability: byoAvailable,
            recordingsRoot: root,
            accountContext: context(features: AccountFeatures(audioStorage: true)),
            runFallback: { engine, latest, _ in
                fallbackEngines.append(engine)
                handoff.session = latest
                return (latest, Transcript(sessionID: latest.id, localeUsed: "es", segments: [],
                                           status: .completed, source: "elevenlabs:scribe_v2"))
            }
        )

        #expect(fallbackEngines == [.elevenlabs])
        let checkpoint = try #require(handoff.session?.transcriptionJob?.cloud)
        // Every candidate provider was refused, so the upload reports
        // `.noAllowedProvider` rather than the raw per-candidate rejection.
        #expect(checkpoint.lastErrorCode == "no_allowed_provider")
        #expect(checkpoint.provider == .halleAccount)
        #expect(checkpoint.providerJobID == nil)
        #expect(CloudFallbackPolicy.isPreTranscriptionErrorCode(checkpoint.lastErrorCode))
        // A later resume must remember the rejection instead of routing back.
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto, language: .spanish,
            availability: byoAvailable, checkpoint: checkpoint) == .elevenlabs)

        // And through the real retry mutation, not just the stored checkpoint:
        // the handed-off job must not read as an account-cloud job in flight.
        var retried = try #require(handoff.session?.transcriptionJob)
        retried.queueForRetry()
        #expect(retried.status == .queued)
        #expect(CloudFallbackPolicy.hasStartedAccountCloudJob(retried.cloud) == false)
        #expect(CloudFallbackPolicy.requiresReview(retried.cloud) == false)
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto, language: .spanish,
            availability: byoAvailable, checkpoint: retried.cloud) != .accountCloud)
    }

    @Test @MainActor func aConflictSeenOnAnEarlierCandidateStillBlocksTheFallback() async throws {
        let root = try tempRoot("manifest-conflict-mixed")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try storedSession(title: "Conflict Then Forbidden", in: root)

        let meetingID = AccountCloudTranscriptionService.meetingID(for: session, account: account())
        let recordingID = AccountCloudTranscriptionService.recordingID(for: session)
        let attempts = NSLock()
        var manifestAttempts = 0
        AuditFixtureHTTP.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/meetings/\(meetingID)"), request.httpMethod == "PUT" {
                return (200, Data(#"{"ok":true}"#.utf8))
            }
            if path.hasSuffix("/recordings/\(recordingID)"), request.httpMethod == "PUT" {
                let index = attempts.withLock { () -> Int in
                    manifestAttempts += 1
                    return manifestAttempts
                }
                // First candidate conflicts; the next is refused outright.
                return index == 1
                    ? (409, Data(#"{"error":"manifest_conflict"}"#.utf8))
                    : (403, Data(#"{"error":"forbidden"}"#.utf8))
            }
            return (404, Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        var fallbackEngines: [SolvedTranscriptionEngine] = []
        _ = await RecordingCoordinator.transcribeAccountCloudWithFallback(
            session: session,
            prior: pendingTranscript(session),
            preference: .auto,
            languagePreference: .spanish,
            availability: byoAvailable,
            recordingsRoot: root,
            accountContext: context(features: AccountFeatures(audioStorage: true)),
            runFallback: { engine, latest, _ in
                fallbackEngines.append(engine)
                return (latest, Transcript(sessionID: latest.id, localeUsed: "es", segments: [],
                                           status: .completed, source: "elevenlabs:scribe_v2"))
            }
        )

        #expect(fallbackEngines.isEmpty)
    }

    // MARK: - Finding 7: attempt cap and non-retryable beta quota

    @Test @MainActor func accountCloudRetryableFailureStopsAtTheSharedAttemptCap() async throws {
        let root = try tempRoot("attempt-cap")
        defer { try? FileManager.default.removeItem(at: root) }
        var session = try storedSession(title: "Server Error Loop", in: root)
        var job = TranscriptionJob(status: .queued, attemptCount: 5)
        job.lastError = nil
        session.transcriptionJob = job
        try session.persist(in: root)

        let meetingID = AccountCloudTranscriptionService.meetingID(for: session, account: account())
        AuditFixtureHTTP.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/meetings/\(meetingID)"), request.httpMethod == "PUT" {
                return (200, Data(#"{"ok":true}"#.utf8))
            }
            return (503, Data(#"{"error":"upstream_error"}"#.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        _ = await RecordingCoordinator.transcribeAccountCloudWithFallback(
            session: session,
            prior: pendingTranscript(session),
            preference: .auto,
            languagePreference: .spanish,
            availability: CloudFallbackPolicy.Availability(accountCloudAvailable: true),
            recordingsRoot: root,
            accountContext: context(features: AccountFeatures(audioStorage: true)),
            runFallback: { _, latest, _ in (latest, self.pendingTranscript(latest)) }
        )

        let persisted = try #require(RecordingStore.sessions(in: root).first(where: { $0.id == session.id }))
        #expect(persisted.transcriptionJob?.status != .queued)
        #expect(persisted.transcriptStatus == .failed)
    }

    @Test @MainActor func betaMonthlyQuotaIsNotQueuedForAMinuteScaleRetry() async throws {
        let root = try tempRoot("beta-quota")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try storedSession(title: "Beta Quota", in: root)

        AuditFixtureHTTP.handler = { _ in
            (429, Data(#"{"error":"beta_monthly_quota_exceeded","limit":50,"used":50}"#.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        var fallbackEngines: [SolvedTranscriptionEngine] = []
        _ = await RecordingCoordinator.transcribeAccountCloudWithFallback(
            session: session,
            prior: pendingTranscript(session),
            preference: .auto,
            languagePreference: .spanish,
            availability: byoAvailable,
            recordingsRoot: root,
            accountContext: context(features: AccountFeatures(audioStorage: false, directCloudTranscription: true)),
            runFallback: { engine, latest, _ in
                fallbackEngines.append(engine)
                return (latest, Transcript(sessionID: latest.id, localeUsed: "es", segments: [],
                                           status: .completed, source: "elevenlabs:scribe_v2"))
            }
        )

        // The quota resets next month, so a ≤120 s backoff can never clear it.
        // The Coordinator refuses before writing a row or calling a provider,
        // so routing to a configured BYO provider is safe here.
        #expect(fallbackEngines == [.elevenlabs])
        let persisted = try #require(RecordingStore.sessions(in: root).first(where: { $0.id == session.id }))
        let checkpoint = try #require(persisted.transcriptionJob?.cloud)
        #expect(checkpoint.state != .retryableFailure)
        #expect(checkpoint.retryAfter == nil)
        #expect(checkpoint.lastErrorCode == "beta_monthly_quota_exceeded")
    }

    @Test @MainActor func quotaExhaustedImportFailsWithAClearMessageInsteadOfRetryingOrBilling() async throws {
        let root = try tempRoot("beta-quota-import")
        defer { try? FileManager.default.removeItem(at: root) }
        var session = try storedSession(title: "Importación con cupo agotado", in: root)
        session.importedAudio = ImportedAudioSource(
            originalFileName: "entrevista-larga.m4a",
            sha256: String(repeating: "b", count: 64),
            importedAt: Date(timeIntervalSince1970: 1_796_000_000)
        )
        try session.persist(in: root)

        AuditFixtureHTTP.handler = { _ in
            (429, Data(#"{"error":"beta_monthly_quota_exceeded","limit":50,"used":50}"#.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        var fallbackEngines: [SolvedTranscriptionEngine] = []
        _ = await RecordingCoordinator.transcribeAccountCloudWithFallback(
            session: session,
            prior: pendingTranscript(session),
            preference: .auto,
            languagePreference: .spanish,
            availability: byoAvailable,
            recordingsRoot: root,
            accountContext: context(features: AccountFeatures(audioStorage: false, directCloudTranscription: true)),
            runFallback: { engine, latest, _ in
                fallbackEngines.append(engine)
                return (latest, Transcript(sessionID: latest.id, localeUsed: "es", segments: [],
                                           status: .completed, source: "elevenlabs:scribe_v2"))
            }
        )

        // An import is excluded from the fallback, so the quota failure stops
        // here with a message rather than an unbounded retry or a surprise bill.
        #expect(fallbackEngines.isEmpty)
        let persisted = try #require(RecordingStore.sessions(in: root).first(where: { $0.id == session.id }))
        #expect(persisted.transcriptStatus == .failed)
        #expect(persisted.transcriptionJob?.status != .queued)
        let message = try #require(persisted.transcriptionJob?.lastError)
        #expect(!message.isEmpty)
    }

    // MARK: - Finding 1: a review approved but never written stays recoverable

    @Test @MainActor func reviewedCheckpointWithoutFinalMarkdownOffersAnotherSaveAndRecovers() async throws {
        let root = try tempRoot("finalize-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let recordingsRoot = root.appendingPathComponent("Recordings", isDirectory: true)
        let pipelineRoot = root.appendingPathComponent("DurablePipelines", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)

        let event = makeEvent(title: "Nota sin guardar")
        var session = RecordingSession(event: event, notePath: nil)
        session.folderPath = "Atlas/nota-sin-guardar"
        session.state = .completed
        session.transcriptStatus = .completed
        try FileManager.default.createDirectory(at: session.folderURL(in: recordingsRoot), withIntermediateDirectories: true)
        try Data("mic-bytes".utf8).write(to: session.micURL(in: recordingsRoot))
        try session.persist(in: recordingsRoot)

        let transcript = Transcript(
            sessionID: session.id,
            localeUsed: "es-CL",
            segments: [TranscriptSegment(start: 0, duration: 3, text: "Cerramos el trato.", track: "mic", speaker: 0)],
            status: .completed,
            source: "elevenlabs:scribe_v2"
        )
        try TranscriptStaging.promote(transcript, for: session, in: recordingsRoot)

        let pipeline = DurablePipelineCoordinator(rootDirectory: pipelineRoot, scopeId: "audit-finalize")
        _ = try await pipeline.recordCaptureFinalized(RecordingCoordinator.captureFinalized(for: session, in: recordingsRoot))
        _ = try await pipeline.runUntilReview(
            sessionId: session.id,
            transcribe: { _ in transcript.plainText },
            synthesize: { text in "# Nota sin guardar\n\n\(text)" }
        )

        // A primary-root write failure: the transcripts root is an existing file,
        // so no directory can be created under it.
        let blockedRoot = root.appendingPathComponent("BlockedTranscripts", isDirectory: false)
        try Data("not a directory".utf8).write(to: blockedRoot)

        await #expect(throws: (any Error).self) {
            _ = try await RecordingCoordinator.approveAndFinalizeDurablePipeline(
                sessionID: session.id,
                pipeline: pipeline,
                recordingsRoot: recordingsRoot,
                transcriptsRoot: blockedRoot,
                vaultMirror: .none,
                reindexVault: {}
            )
        }

        let stuck = try #require(await pipeline.loadCheckpoint(sessionId: session.id))
        #expect(stuck.stage == .reviewed)
        #expect(stuck.finalMarkdownPath == nil)
        // The review card must keep offering the save; otherwise the note is
        // lost with no `.md` on disk and nothing to retry it.
        #expect(stuck.needsFinalizationRetry)

        // And the offered retry actually completes the note.
        let goodRoot = root.appendingPathComponent("Transcripts", isDirectory: true)
        let recovered = try await RecordingCoordinator.approveAndFinalizeDurablePipeline(
            sessionID: session.id,
            pipeline: pipeline,
            recordingsRoot: recordingsRoot,
            transcriptsRoot: goodRoot,
            vaultMirror: .none,
            reindexVault: {}
        )
        #expect(recovered.stage == .indexed)
        #expect(recovered.finalMarkdownPath != nil)
        #expect(recovered.needsFinalizationRetry == false)
    }

    // MARK: - Finding 6: auto-approve is for genuinely AI-off sessions only

    @Test @MainActor func aiOnButTranscriptProcessingNotConsentedKeepsTheReviewCard() async throws {
        let root = try tempRoot("ai-consent-review")
        defer { try? FileManager.default.removeItem(at: root) }
        let recordingsRoot = root.appendingPathComponent("Recordings", isDirectory: true)
        let transcriptsRoot = root.appendingPathComponent("Transcripts", isDirectory: true)
        let pipelineRoot = root.appendingPathComponent("DurablePipelines", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)

        let event = makeEvent(title: "Reunión con IA sin consentimiento")
        var session = RecordingSession(event: event, notePath: nil)
        session.folderPath = "Atlas/ia-sin-consentimiento"
        session.state = .completed
        session.transcriptStatus = .completed
        try FileManager.default.createDirectory(at: session.folderURL(in: recordingsRoot), withIntermediateDirectories: true)
        try Data("mic-bytes".utf8).write(to: session.micURL(in: recordingsRoot))
        try session.persist(in: recordingsRoot)

        let transcript = Transcript(
            sessionID: session.id,
            localeUsed: "es-CL",
            segments: [TranscriptSegment(start: 0, duration: 3, text: "Quedamos en revisar el lunes.", track: "mic", speaker: 0)],
            status: .completed,
            source: "elevenlabs:scribe_v2"
        )
        try TranscriptStaging.promote(transcript, for: session, in: recordingsRoot)

        // AI is on, but raw transcripts may not reach the remote provider, so
        // `extractAndSaveInsights` returns nil without the user opting out of AI.
        var config = LLMProviderConfig()
        config.useAI = true
        config.kind = .openAI
        config.baseURL = "https://api.openai.com/v1"
        config.allowCloudTranscriptProcessing = false
        #expect(config.allowsSensitiveTranscriptContent == false)

        let pipeline = DurablePipelineCoordinator(rootDirectory: pipelineRoot, scopeId: "audit-ai-consent")
        await RecordingCoordinator.finalizePostTranscription(
            session: session,
            event: event,
            transcript: transcript,
            service: nil,
            notePath: nil,
            attendees: [],
            pipeline: pipeline,
            recordingsRoot: recordingsRoot,
            transcriptsRoot: transcriptsRoot,
            vaultMirror: .none,
            aiConfig: config,
            reindexVault: {}
        )

        let checkpoint = try #require(await pipeline.loadCheckpoint(sessionId: session.id))
        #expect(checkpoint.stage == .draft)
        #expect(checkpoint.reviewApproved == false)
        #expect(checkpoint.finalMarkdownPath == nil)
    }

    // MARK: - Finding 5: purge only what the request asked for

    @Test func membershipRevokedPurgesOnlyTheProjectTheRequestAskedFor() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuditFixtureHTTP.self]
        let session = URLSession(configuration: config)
        AuditFixtureHTTP.handler = { _ in
            (403, Data(#"{"error":"membership_revoked","purgeCaches":true,"projectId":"proj-unrelated"}"#.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        actor Recorder {
            var calls: [String] = []
            func record(_ projectId: String) { calls.append(projectId) }
        }
        let recorder = Recorder()
        var thrownProjectId: String?
        var thrownPurge: Bool?
        do {
            _ = try await ProjectContextEngineClient.fetchProjectBundle(
                origin: origin,
                bearerToken: "tok",
                projectId: "proj-requested",
                session: session,
                onMembershipRevoked: { projectId, _ in await recorder.record(projectId) }
            )
        } catch let error as ProjectContextClientError {
            if case .membershipRevoked(let pid, let purge) = error {
                thrownProjectId = pid
                thrownPurge = purge
            }
        }

        // A response naming another project must not delete that project's cache.
        #expect(await recorder.calls.isEmpty)
        #expect(thrownProjectId == "proj-requested")
        #expect(thrownPurge == false)
    }

    @Test func outboxRevocationWithoutAMemberIdDoesNotPurge() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuditFixtureHTTP.self]
        let session = URLSession(configuration: config)
        AuditFixtureHTTP.handler = { _ in
            let json = #"""
            {
              "ok": true,
              "scopeId": "proj-77",
              "ownerUserId": "owner-1",
              "historicalScope": "from_join",
              "sinceRevision": 0,
              "latestRevision": 2,
              "events": [
                {
                  "id": "ev-1",
                  "event_type": "membership_revoked",
                  "payload": { "projectId": "proj-77", "purgeCaches": true },
                  "revision": 2,
                  "created_at": "2026-12-10T10:00:00Z"
                }
              ],
              "tombstones": []
            }
            """#
            return (200, Data(json.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        actor Recorder {
            var calls: [String] = []
            func record(_ projectId: String) { calls.append(projectId) }
        }
        let recorder = Recorder()
        _ = try await ProjectContextEngineClient.pullOutbox(
            origin: origin,
            bearerToken: "tok",
            scopeId: "proj-77",
            sinceRevision: 0,
            currentUserId: "user-2",
            session: session
        ) { projectId, _ in await recorder.record(projectId) }

        // An event that does not say whose membership was revoked is not this
        // user's revocation and must not delete this Mac's caches.
        #expect(await recorder.calls.isEmpty)
    }

    @Test func outboxRevocationForAnotherProjectDoesNotPurgeTheRequestedScope() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuditFixtureHTTP.self]
        let session = URLSession(configuration: config)
        AuditFixtureHTTP.handler = { _ in
            let json = #"""
            {
              "ok": true,
              "scopeId": "proj-77",
              "ownerUserId": "owner-1",
              "historicalScope": "from_join",
              "sinceRevision": 0,
              "latestRevision": 3,
              "events": [
                {
                  "id": "ev-2",
                  "event_type": "membership_revoked",
                  "payload": {
                    "revokedProjectId": "proj-other",
                    "memberUserId": "user-2",
                    "purgeCaches": true
                  },
                  "revision": 3,
                  "created_at": "2026-12-10T10:00:00Z"
                }
              ],
              "tombstones": []
            }
            """#
            return (200, Data(json.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        actor Recorder {
            var calls: [String] = []
            func record(_ projectId: String) { calls.append(projectId) }
        }
        let recorder = Recorder()
        _ = try await ProjectContextEngineClient.pullOutbox(
            origin: origin,
            bearerToken: "tok",
            scopeId: "proj-77",
            sinceRevision: 0,
            currentUserId: "user-2",
            session: session
        ) { projectId, _ in await recorder.record(projectId) }

        #expect(await recorder.calls.isEmpty)
    }

    // MARK: - Finding 8: a name hint alone never deletes a project folder

    @Test func nameHintFolderIsDeletedOnlyWhenItCarriesTheProjectIdMarker() throws {
        let root = try tempRoot("name-hint-purge")
        defer { try? FileManager.default.removeItem(at: root) }
        let cacheRoot = root.appendingPathComponent("PrivateAgenda", isDirectory: true)
        let projectsDir = root.appendingPathComponent("Projects", isDirectory: true)

        // A personal project that happens to carry the same name as the revoked
        // shared project. It belongs to this Mac and must survive.
        let personal = try ProjectContextEngineClient.writeLocalBundle(
            ProjectLivingBundlePayload(
                projectId: "proj-personal-local",
                projectName: "Cliente Alfa",
                contextMarkdown: "# Cliente Alfa\n\n> Proyecto ID: `proj-personal-local`\n",
                tasksMarkdown: "",
                decisionsMarkdown: ""
            ),
            root: projectsDir
        )

        var calendarCache = AccountCalendarCache()
        let result = SharedProjectCachePurger.purge(
            projectId: "proj-shared-revoked",
            projectNameHint: "Cliente Alfa",
            cacheRoot: cacheRoot,
            projectsDirectory: projectsDir,
            origin: origin,
            userId: "user-audit",
            calendarCache: &calendarCache
        )

        #expect(result.removedProjectFolderPaths.isEmpty)
        #expect(FileManager.default.fileExists(atPath: personal.path))
    }

    @Test func projectIdMarkerIsFoundEvenWhenTheReadBoundarySplitsAMultibyteCharacter() throws {
        let root = try tempRoot("marker-utf8")
        defer { try? FileManager.default.removeItem(at: root) }
        let cacheRoot = root.appendingPathComponent("PrivateAgenda", isDirectory: true)
        let projectsDir = root.appendingPathComponent("Projects", isDirectory: true)

        // Spanish context long enough that a fixed byte-count read lands inside
        // a two-byte character; the marker itself sits in the header. The odd
        // prefix length guarantees the boundary splits one of the `á` bytes.
        var markdown = "# Cliente Beta\n\n> Proyecto ID: `proj-shared-utf8`\n\n"
        while markdown.utf8.count % 2 == 0 { markdown += "x" }
        markdown += String(repeating: "á", count: 4096)
        let folder = try ProjectContextEngineClient.writeLocalBundle(
            ProjectLivingBundlePayload(
                projectId: "proj-shared-utf8",
                projectName: "Cliente Beta",
                contextMarkdown: markdown,
                tasksMarkdown: "",
                decisionsMarkdown: ""
            ),
            root: projectsDir
        )

        // No name hint: only the marker scan can match this folder, so the test
        // measures the decode and nothing else.
        var calendarCache = AccountCalendarCache()
        let result = SharedProjectCachePurger.purge(
            projectId: "proj-shared-utf8",
            cacheRoot: cacheRoot,
            projectsDirectory: projectsDir,
            origin: origin,
            userId: "user-audit",
            calendarCache: &calendarCache
        )

        #expect(result.removedProjectFolderPaths.count == 1)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    // MARK: - Commit 1662b11: a refused account-cloud checkpoint must not outlive a local transcript

    /// A job whose mic track is already `.completed` with a staged transcript:
    /// `transcribeLocally` takes its resume path and never touches Speech, so
    /// the test exercises the finalization, the checkpoint handling, and the
    /// real pruner instead of the recognizer.
    private func resumableLocalJob(cloud: CloudTranscriptionJob?) -> TranscriptionJob {
        TranscriptionJob(
            status: .running,
            attemptCount: 1,
            tracks: [TranscriptionTrackProgress(
                track: "mic", fileName: "mic.m4a", status: .completed,
                chunks: [TranscriptionChunkProgress(index: 0, offset: 0, completed: true)],
                lastError: nil
            )],
            startedAt: Date(timeIntervalSince1970: 1_796_000_000),
            cloud: cloud
        )
    }

    private func stagedTranscript(_ session: RecordingSession) -> Transcript {
        Transcript(
            sessionID: session.id,
            localeUsed: "es",
            segments: [TranscriptSegment(start: 0, duration: 3, text: "Transcrito en este Mac.", track: "mic")],
            status: .pending,
            source: "sfspeech-on-device"
        )
    }

    private func accountCloudCheckpoint(
        session: RecordingSession,
        providerJobID: String?,
        errorCode: String
    ) -> CloudTranscriptionJob {
        CloudTranscriptionJob(
            state: .actionRequired,
            requestFingerprint: "halle-account|\(session.id.uuidString.lowercased())",
            estimatedCostUSD: 0,
            requestID: nil,
            retryAfter: nil,
            lastHTTPStatus: providerJobID == nil ? 400 : nil,
            lastErrorCode: errorCode,
            updatedAt: Date(timeIntervalSince1970: 1_796_000_000),
            provider: .halleAccount,
            phase: providerJobID == nil ? nil : .polling,
            providerJobID: providerJobID
        )
    }

    /// (1) The account cloud refuses the upload *before* transcribing, the real
    /// `persistAccountCloudRejection` writes that checkpoint, and the on-device
    /// engine then finishes the transcript. The refused checkpoint describes
    /// work that never started, so it must not survive as an outstanding cloud
    /// job — otherwise `RecordingAudioPruner` reads `cloud.state != .completed`
    /// and keeps the audio on disk forever.
    @Test @MainActor func localSuccessClearsARefusedAccountCloudCheckpointSoTheAudioIsPruned() async throws {
        let root = try tempRoot("local-clears-refused-cloud")
        defer { try? FileManager.default.removeItem(at: root) }

        var session = try storedSession(title: "Refused Then Local", in: root)
        session.transcriptionJob = resumableLocalJob(cloud: nil)
        session.transcriptStatus = .inProgress
        try session.persist(in: root)

        let staged = stagedTranscript(session)
        let micURL = session.micURL(in: root)
        let meetingID = AccountCloudTranscriptionService.meetingID(for: session, account: account())
        let recordingID = AccountCloudTranscriptionService.recordingID(for: session)
        AuditFixtureHTTP.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/meetings/\(meetingID)"), request.httpMethod == "PUT" {
                return (200, Data(#"{"ok":true}"#.utf8))
            }
            if path.hasSuffix("/recordings/\(recordingID)"), request.httpMethod == "PUT" {
                return (400, Data(#"{"error":"provider_not_allowed"}"#.utf8))
            }
            return (404, Data(#"{"error":"not_found"}"#.utf8))
        }
        defer { AuditFixtureHTTP.handler = nil }

        var handoffCheckpoint: CloudTranscriptionJob?
        let outcome = await RecordingCoordinator.transcribeAccountCloudWithFallback(
            session: session,
            prior: staged,
            preference: .auto,
            languagePreference: .spanish,
            // No BYO provider is configured, so the only fallback is this Mac.
            availability: CloudFallbackPolicy.Availability(accountCloudAvailable: true),
            recordingsRoot: root,
            accountContext: context(features: AccountFeatures(audioStorage: true)),
            runFallback: { engine, handoff, prior in
                #expect(engine == .sfSpeech(language: TranscriptionLanguagePreference.spanish.sfSpeechCode))
                // The rejection the production code persisted before handing over.
                handoffCheckpoint = handoff.transcriptionJob?.cloud
                return await RecordingCoordinator.transcribeLocally(
                    session: handoff,
                    prior: prior,
                    tracks: [(track: "mic", url: micURL)],
                    savedTranscript: prior,
                    language: "es",
                    recordingsRoot: root
                )
            }
        )

        // The handoff really did carry a pre-transcription account-cloud refusal.
        let refused = try #require(handoffCheckpoint)
        #expect(refused.provider == .halleAccount)
        #expect(refused.providerJobID == nil)
        #expect(CloudFallbackPolicy.isPreTranscriptionErrorCode(refused.lastErrorCode))
        #expect(refused.state != .completed)

        let finished = try #require(outcome)
        #expect(finished.transcript.status == .completed)

        let persisted = try #require(RecordingStore.sessions(in: root).first(where: { $0.id == session.id }))
        #expect(persisted.transcriptStatus == .completed)
        // Nothing reads this session as an outstanding account-cloud job any more.
        #expect(persisted.transcriptionJob?.cloud == nil)
        #expect(!CloudFallbackPolicy.hasStartedAccountCloudJob(persisted.transcriptionJob?.cloud))

        // And the pruner's normal rules therefore apply: the audio is gone, the
        // transcript and metadata stay.
        #expect(!FileManager.default.fileExists(atPath: micURL.path))
        #expect(persisted.audioAvailable == false)
        #expect(persisted.wasAudioPruned)
        #expect(FileManager.default.fileExists(atPath: persisted.transcriptFileURL(in: root).path))
        #expect(FileManager.default.fileExists(
            atPath: persisted.folderURL(in: root).appendingPathComponent("session.json").path))

        let (_, rerun) = RecordingAudioPruner.pruneIfEligible(
            session: persisted, in: root, syncConfirmed: true)
        #expect(rerun == .alreadyPruned)
    }

    /// (2) A checkpoint that carries a `providerJobID` is a *started* server-side
    /// job, whatever error code sits beside it. A local transcript finishing
    /// first must not clear it: the pruner would then delete the audio while the
    /// cloud job may still be running, leaving nothing to re-deliver or audit.
    ///
    /// Unlike the rest of this suite, this one guards behavior 1662b11 already
    /// had rather than behavior it introduced: it passes before and after that
    /// commit, and fails only if the `providerJobID == nil` condition is dropped.
    @Test @MainActor func localSuccessKeepsAStartedAccountCloudJobAndItsAudio() async throws {
        let root = try tempRoot("local-keeps-started-cloud")
        defer { try? FileManager.default.removeItem(at: root) }

        var session = try storedSession(title: "Started Cloud Job", in: root)
        session.transcriptionJob = resumableLocalJob(
            cloud: accountCloudCheckpoint(session: session, providerJobID: "halle-job-9f3",
                                          errorCode: "provider_not_allowed"))
        session.transcriptStatus = .inProgress
        try session.persist(in: root)

        let micURL = session.micURL(in: root)
        let outcome = await RecordingCoordinator.transcribeLocally(
            session: session,
            prior: stagedTranscript(session),
            tracks: [(track: "mic", url: micURL)],
            savedTranscript: stagedTranscript(session),
            language: "es",
            recordingsRoot: root
        )

        let finished = try #require(outcome)
        #expect(finished.transcript.status == .completed)

        let persisted = try #require(RecordingStore.sessions(in: root).first(where: { $0.id == session.id }))
        #expect(persisted.transcriptStatus == .completed)

        // The started job survives the local success untouched.
        let kept = try #require(persisted.transcriptionJob?.cloud)
        #expect(kept.providerJobID == "halle-job-9f3")
        #expect(kept.provider == .halleAccount)
        #expect(CloudFallbackPolicy.hasStartedAccountCloudJob(kept))

        // So the audio is still on disk and still playable.
        #expect(FileManager.default.fileExists(atPath: micURL.path))
        #expect(persisted.audioAvailable != false)
        #expect(!persisted.wasAudioPruned)

        // The pruner refuses it for the right reason, even when sync is confirmed.
        let (_, verdict) = RecordingAudioPruner.pruneIfEligible(
            session: persisted, in: root, syncConfirmed: true)
        #expect(verdict == .skipped(.jobNotCompleted))
        #expect(FileManager.default.fileExists(atPath: micURL.path))
    }
}

// MARK: - Isolated URLProtocol fixture

private final class AuditFixtureHTTP: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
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
