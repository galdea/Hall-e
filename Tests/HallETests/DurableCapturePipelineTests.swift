import Foundation
import Testing
@testable import HallE

@Suite("HAL-13 Durable Capture Pipeline")
struct DurableCapturePipelineTests {
    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-durable-pipeline-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("Failed screen clip does not invalidate audio and stages resume idempotently")
    func separateMediaAndIdempotentResume() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionId = UUID()
        let coordinator = DurablePipelineCoordinator(rootDirectory: root, scopeId: "scope-test")
        let capture = CaptureFinalized(
            sessionId: sessionId,
            deviceId: "mac-1",
            audioTracks: [MediaTrackRef(trackId: "mic", kind: "microphone", relativePath: "mic.m4a", startOffsetSeconds: 0, durationSeconds: 42, sha256: "abc")],
            screenClips: [
                ScreenClipRef(clipId: "clip-1", relativePath: "screen-01-light.mp4", startOffsetSeconds: 1.5, durationSeconds: 10, status: "finalized"),
                ScreenClipRef(clipId: "clip-2", relativePath: nil, startOffsetSeconds: 20, durationSeconds: nil, status: "failed"),
            ]
        )

        _ = try await coordinator.recordCaptureFinalized(capture, inputRevision: 1)

        var transcribeCalls = 0
        var synthesizeCalls = 0

        // First attempt: transcription succeeds, synthesis fails -> transcript preserved & MD marked pending.
        do {
            _ = try await coordinator.runUntilReview(
                sessionId: sessionId,
                transcribe: { cap in
                    transcribeCalls += 1
                    #expect(cap.hasUsableAudio)
                    #expect(cap.screenClips.count == 2)
                    return "Vale: confirmamos el entregable para el viernes."
                },
                synthesize: { _ in
                    synthesizeCalls += 1
                    throw NSError(domain: "AI", code: 503, userInfo: [NSLocalizedDescriptionKey: "upstream unavailable"])
                }
            )
            Issue.record("Expected synthesis failure")
        } catch let error as DurablePipelineError {
            guard case .synthesisFailedPreservedTranscript = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }

        let afterFailure = await coordinator.loadCheckpoint(sessionId: sessionId)
        #expect(afterFailure?.stage == .mdPending)
        #expect(afterFailure?.transcriptText == "Vale: confirmamos el entregable para el viernes.")
        #expect(afterFailure?.finalMarkdownPath == nil)

        // Simulate restart with new coordinator instance on the same checkpoint directory.
        let restarted = DurablePipelineCoordinator(rootDirectory: root, scopeId: "scope-test")
        let drafted = try await restarted.runUntilReview(
            sessionId: sessionId,
            transcribe: { _ in
                transcribeCalls += 1
                return "SHOULD NOT RE-TRANSCRIBE"
            },
            synthesize: { transcript in
                synthesizeCalls += 1
                return "# Summary\n- \(transcript)"
            }
        )
        #expect(transcribeCalls == 1)
        #expect(synthesizeCalls == 2)
        #expect(drafted.stage == .draft)

        // Review gate blocks final MD until explicitly approved.
        do {
            _ = try await restarted.finalizeMarkdownAndIndex(
                sessionId: sessionId,
                writeMarkdown: { _, _ in root.appendingPathComponent("should-not-exist.md") },
                updateIndex: { _, _ in }
            )
            Issue.record("Expected reviewRequiredBeforeFinalMarkdown")
        } catch let error as DurablePipelineError {
            #expect(error == .reviewRequiredBeforeFinalMarkdown)
        }

        let reviewed = try await restarted.approveReview(sessionId: sessionId)
        #expect(reviewed.stage == .reviewed)

        var mdWrites = 0
        var indexUpdates = 0
        let final = try await restarted.finalizeMarkdownAndIndex(
            sessionId: sessionId,
            writeMarkdown: { id, md in
                mdWrites += 1
                let out = root.appendingPathComponent("\(id.uuidString).md")
                try Data(md.utf8).write(to: out)
                return out
            },
            updateIndex: { _, _ in indexUpdates += 1 }
        )
        #expect(final.stage == .indexed)
        #expect(mdWrites == 1)
        #expect(indexUpdates == 1)

        // Idempotent retry does not duplicate MD writes or index updates.
        _ = try await restarted.finalizeMarkdownAndIndex(
            sessionId: sessionId,
            writeMarkdown: { id, _ in
                mdWrites += 1
                return root.appendingPathComponent("\(id.uuidString).md")
            },
            updateIndex: { _, _ in indexUpdates += 1 }
        )
        #expect(mdWrites == 1)
        #expect(indexUpdates == 1)
    }

    @Test("Mac English target policy selects Speechmatics or Dictation and pipeline flag defaults ON safely")
    func targetEngineAndFlagDefaults() {
        let suiteName = "imba-flag-default-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(ImbaDurablePipelineFlag.isEnabled(defaults: defaults, environment: [:]) == true)
        #expect(ImbaDurablePipelineFlag.isEnabled(defaults: defaults, environment: ["IMBA_DURABLE_PIPELINE_ENABLED": "off"]) == false)
        #expect(ImbaDurablePipelineFlag.isEnabled(defaults: defaults, environment: ["IMBA_DURABLE_PIPELINE_ENABLED": "0"]) == false)
        #expect(ImbaDurablePipelineFlag.isEnabled(defaults: defaults, environment: ["IMBA_DURABLE_PIPELINE_ENABLED": "false"]) == false)
        #expect(ImbaDurablePipelineFlag.isEnabled(defaults: defaults, environment: ["IMBA_DURABLE_PIPELINE_ENABLED": "on"]) == true)

        defaults.set(false, forKey: ImbaDurablePipelineFlag.defaultsKey)
        #expect(ImbaDurablePipelineFlag.isEnabled(defaults: defaults, environment: [:]) == false)
        #expect(ImbaDurablePipelineFlag.isEnabled(defaults: defaults, environment: ["IMBA_DURABLE_PIPELINE_ENABLED": "on"]) == true)

        #expect(DurablePipelineTranscriptionPolicy.targetEnglishEngine(preferCloud: true, speechmaticsReady: true) == .speechmatics)
        #expect(DurablePipelineTranscriptionPolicy.targetEnglishEngine(preferCloud: false, speechmaticsReady: true) == .appleDictation)
    }

    @MainActor
    @Test("RecordingCoordinator preserves transcript + MD_PENDING on AI failure and requires explicit review before final MD")
    func coordinatorPreservesTranscriptAndRequiresReview() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recordingsRoot = root.appendingPathComponent("Recordings", isDirectory: true)
        let transcriptsRoot = root.appendingPathComponent("Transcripts", isDirectory: true)
        let pipelineRoot = root.appendingPathComponent("DurablePipelines", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)

        let event = UnifiedEvent(
            dedupKey: "durable-coordinator-test",
            title: "Sprint Review",
            startTs: Date(timeIntervalSince1970: 1_800_000_000),
            endTs: Date(timeIntervalSince1970: 1_800_001_800),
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
        var session = RecordingSession(event: event, notePath: nil)
        session.folderPath = "Atlas/sprint-review"
        session.state = .completed
        session.transcriptStatus = .completed
        let folder = session.folderURL(in: recordingsRoot)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("mic-bytes".utf8).write(to: session.micURL(in: recordingsRoot))
        try session.persist(in: recordingsRoot)

        let transcript = Transcript(
            sessionID: session.id,
            localeUsed: "es-ES",
            segments: [TranscriptSegment(start: 0, duration: 4, text: "Aprobamos lanzar el viernes.", track: "mic")],
            status: .completed,
            source: "speechmatics"
        )
        try TranscriptStaging.promote(transcript, for: session, in: recordingsRoot)

        let pipeline = DurablePipelineCoordinator(rootDirectory: pipelineRoot, scopeId: "test-scope")
        let context = MeetingContext(title: event.title, project: event.projectId, date: "2026-07-13", attendees: [])

        // 1. AI failure preserves transcript and marks md_pending without writing final .md.
        let failedCheckpoint = await RecordingCoordinator.runDurablePostTranscription(
            session: session,
            transcriptText: transcript.plainText,
            context: context,
            pipeline: pipeline,
            recordingsRoot: recordingsRoot,
            synthesizeInsights: { _ in
                throw NSError(domain: "TestAI", code: 503, userInfo: [NSLocalizedDescriptionKey: "upstream timeout"])
            }
        )
        #expect(failedCheckpoint?.stage == .mdPending)
        #expect(failedCheckpoint?.transcriptText == "Aprobamos lanzar el viernes.")
        #expect(TranscriptMarkdownMaterializer.existingURL(for: session, transcriptsRoot: transcriptsRoot) == nil)
        #expect(TranscriptStore.load(session, in: recordingsRoot)?.plainText == "Aprobamos lanzar el viernes.")

        // 2. Retry succeeds into .draft, still waiting for explicit review before writing final .md.
        let draftCheckpoint = try await RecordingCoordinator.retryDurablePipelineSynthesis(
            sessionID: session.id,
            pipeline: pipeline,
            recordingsRoot: recordingsRoot,
            synthesizeInsights: { _ in }
        )
        #expect(draftCheckpoint.stage == .draft)
        #expect(TranscriptMarkdownMaterializer.existingURL(for: session, transcriptsRoot: transcriptsRoot) == nil)

        // 3. Explicit review writes and indexes final .md.
        final class Counter: @unchecked Sendable { var value = 0 }
        let counter = Counter()
        let finalCheckpoint = try await RecordingCoordinator.approveAndFinalizeDurablePipeline(
            sessionID: session.id,
            editedMarkdown: "# Sprint Review\n\n- Reviewed final summary\n",
            pipeline: pipeline,
            recordingsRoot: recordingsRoot,
            transcriptsRoot: transcriptsRoot,
            vaultMirror: .none,
            reindexVault: { counter.value += 1 }
        )
        #expect(finalCheckpoint.stage == .indexed)
        #expect(counter.value == 1)
        let mdURL = try #require(TranscriptMarkdownMaterializer.existingURL(for: session, transcriptsRoot: transcriptsRoot))
        #expect(try String(contentsOf: mdURL, encoding: .utf8).contains("Reviewed final summary"))
    }

    @Test("Production transcription provider resolution remains unchanged")
    func productionTranscriptionProvidersUnchanged() {
        #expect(TranscriptionEngineResolver.resolve(preference: .auto, language: .spanish, availability: .init()) == .sfSpeech(language: "es"))
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto,
            language: .english,
            availability: .init(accountCloudAvailable: true)
        ) == .accountCloud)
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto,
            language: .english,
            availability: .init(deepgramConfigured: true, deepgramConsented: true)
        ) == .deepgram)
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto,
            language: .english,
            availability: .init(speechmaticsConfigured: true, speechmaticsConsented: true)
        ) == .speechmatics)
    }

    @MainActor
    @Test("When ImbaDurablePipelineFlag is active and useAI is false, finalizePostTranscription materializes .md without blocking in .draft")
    func finalizePostTranscriptionMaterializesImmediatelyWhenAIDisabled() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recordingsRoot = root.appendingPathComponent("Recordings", isDirectory: true)
        let transcriptsRoot = root.appendingPathComponent("Transcripts", isDirectory: true)
        let vaultRoot = root.appendingPathComponent("VaultTranscripts", isDirectory: true)
        let pipelineRoot = root.appendingPathComponent("DurablePipelines", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)

        let event = UnifiedEvent(
            dedupKey: "durable-no-ai-test",
            title: "Llamada sin IA",
            startTs: Date(timeIntervalSince1970: 1_800_000_000),
            endTs: Date(timeIntervalSince1970: 1_800_000_900),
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
        var session = RecordingSession(event: event, notePath: nil)
        session.folderPath = "Atlas/llamada-sin-ia"
        session.state = .completed
        session.transcriptStatus = .completed
        try FileManager.default.createDirectory(at: session.folderURL(in: recordingsRoot), withIntermediateDirectories: true)
        try Data("mic-bytes".utf8).write(to: session.micURL(in: recordingsRoot))
        try session.persist(in: recordingsRoot)

        let transcript = Transcript(
            sessionID: session.id,
            localeUsed: "es-CL",
            segments: [TranscriptSegment(start: 0, duration: 3, text: "Ya po, nos vemos mañana.", track: "mic", speaker: 0)],
            status: .completed,
            source: "elevenlabs:scribe_v2"
        )
        try TranscriptStaging.promote(transcript, for: session, in: recordingsRoot)

        let pipeline = DurablePipelineCoordinator(rootDirectory: pipelineRoot, scopeId: "test-no-ai")
        var noAIConfig = LLMProviderConfig()
        noAIConfig.useAI = false

        final class Counter: @unchecked Sendable { var value = 0 }
        let reindexCounter = Counter()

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
            vaultMirror: .custom(vaultRoot),
            aiConfig: noAIConfig,
            reindexVault: { reindexCounter.value += 1 }
        )

        let checkpoint = try #require(await pipeline.loadCheckpoint(sessionId: session.id))
        #expect(checkpoint.stage == .indexed)
        #expect(checkpoint.reviewApproved == true)
        #expect(checkpoint.finalMarkdownPath != nil)
        #expect(reindexCounter.value == 1)

        let mdURL = try #require(TranscriptMarkdownMaterializer.existingURL(for: session, transcriptsRoot: transcriptsRoot))
        let mdContent = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(mdContent.contains("Ya po, nos vemos mañana."))
        let vaultMD = try #require(TranscriptMarkdownMaterializer.existingURL(for: session, transcriptsRoot: vaultRoot))
        #expect(try String(contentsOf: vaultMD, encoding: .utf8) == mdContent)
    }
}
