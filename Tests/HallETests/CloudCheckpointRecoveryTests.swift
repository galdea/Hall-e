import Testing
import Foundation
@testable import HallE

/// The audit of 2026-12-02, findings B2, M3 and M4: a cloud checkpoint left
/// behind by a quit, a crash or a provider rejection must not become a state
/// the app can never leave, with the audio still on disk and every button off.
///
/// Reconciliation runs against a temporary recordings root. Nothing here reads
/// or writes the real library, the spend ledger or any provider.
@Suite("Cloud checkpoint recovery")
struct CloudCheckpointRecoveryTests {
    // MARK: - B2 · the interruption reconcile already proved safe

    /// The bug: `reconcileStaleTranscripts` recognised the pre-upload
    /// interruption and requeued the job, but left `cloud` at
    /// `.uploading`/`.submitting`. `AppDelegate` resumes the queue in the same
    /// launch, `transcribeTracks` reads the untouched checkpoint as an upload
    /// with an unknown outcome, and the recording lands in `ambiguousBilling` —
    /// where Transcribe is disabled and both recovery buttons refuse a
    /// fingerprint that was never persisted.
    @Test func aProvenPreUploadInterruptionCanBeTranscribedAgain() throws {
        let library = try Library()
        defer { library.cleanUp() }
        try library.write(library.interrupted(cloud: .init(
            state: .uploading, requestFingerprint: "pending-audio-hash", estimatedCostUSD: 0.1,
            requestID: nil, retryAfter: nil, lastHTTPStatus: nil, lastErrorCode: nil,
            updatedAt: Date(), provider: .speechmatics, phase: .submitting,
            providerJobID: nil, providerRegion: "us1", submissionFingerprintPersisted: false)))

        RecordingStore.reconcileStaleTranscripts(in: library.url)

        let job = try #require(library.reloadedJob())
        #expect(job.status == .queued)
        #expect(job.cloud?.state == .queued)
        #expect(job.cloud?.phase == nil)
        // Routing survives; only the evidence of an upload is cleared.
        #expect(job.cloud?.provider == .speechmatics)
        #expect(job.cloud?.providerRegion == "us1")
        #expect(job.cloud?.providerJobID == nil)

        // The gate `transcribeTracks` applies before anything else, and the one
        // the Transcribe button applies: both now let the recording through.
        #expect(!CloudFallbackPolicy.requiresReview(job.cloud))
        #expect(MeetingTranscriptionAction.evaluate(isFinished: true, hasAudio: true,
                                                    job: job, isProcessing: false) == .transcribe)
        #expect(TranscriptionEngineResolver.resolve(preference: .auto, language: .auto,
            availability: .init(speechmaticsConfigured: true, speechmaticsConsented: true),
            checkpoint: job.cloud) == .speechmatics)
    }

    /// The other half of the same branch must not move: once the exact
    /// submission fingerprint is on disk, the audio may already have reached
    /// Speechmatics, and that is reviewed by hand rather than uploaded again.
    @Test func aSubmissionThatMayHaveBeenSentIsStillHeldForReview() throws {
        let library = try Library()
        defer { library.cleanUp() }
        try library.write(library.interrupted(cloud: .init(
            state: .uploading, requestFingerprint: "speechmatics|session|digest",
            estimatedCostUSD: 0.1, requestID: nil, retryAfter: nil, lastHTTPStatus: nil,
            lastErrorCode: nil, updatedAt: Date(), provider: .speechmatics, phase: .submitting,
            providerJobID: nil, providerRegion: "us1", submissionFingerprintPersisted: true)))

        RecordingStore.reconcileStaleTranscripts(in: library.url)

        let job = try #require(library.reloadedJob())
        #expect(job.status == .ambiguousBilling)
        #expect(job.cloud?.state == .ambiguousBilling)
        #expect(job.cloud?.phase == .ambiguousSubmission)
        #expect(CloudFallbackPolicy.requiresReview(job.cloud))
    }

    /// The recordings already stranded by this bug never reach reconcile again
    /// — their job is `ambiguousBilling`, not `running` — so the recovery panel
    /// is their only exit. It refused them because it demanded a
    /// `speechmatics|…` fingerprint that, by construction, was never written.
    @Test func aNewAttemptIsAuthorizedWhenNoFingerprintWasEverPersisted() {
        let stranded = CloudTranscriptionJob(
            state: .uploading, requestFingerprint: "pending-audio-hash", estimatedCostUSD: 0.1,
            requestID: nil, retryAfter: nil, lastHTTPStatus: nil, lastErrorCode: nil,
            updatedAt: Date(), provider: .speechmatics, phase: .submitting,
            providerJobID: nil, providerRegion: "us1", submissionFingerprintPersisted: false)
        #expect(SpeechmaticsRecoveryAuthorization.provesNoSubmission(stranded))
        #expect(SpeechmaticsRecoveryAuthorization.canStartNewAttempt(
            confirmed: true, finished: true, hasAudio: true, isProcessing: false,
            jobStatus: .ambiguousBilling, checkpoint: stranded))

        // Legacy checkpoints predate the marker and may stand for a real
        // upload, so a missing marker keeps the conservative refusal.
        var legacy = stranded
        legacy.submissionFingerprintPersisted = nil
        #expect(!SpeechmaticsRecoveryAuthorization.provesNoSubmission(legacy))
        #expect(!SpeechmaticsRecoveryAuthorization.canStartNewAttempt(
            confirmed: true, finished: true, hasAudio: true, isProcessing: false,
            jobStatus: .ambiguousBilling, checkpoint: legacy))

        // An associated job is a submission, whatever the marker says.
        var associated = stranded
        associated.providerJobID = "job-1"
        #expect(!SpeechmaticsRecoveryAuthorization.provesNoSubmission(associated))
        #expect(!SpeechmaticsRecoveryAuthorization.canStartNewAttempt(
            confirmed: true, finished: true, hasAudio: true, isProcessing: false,
            jobStatus: .ambiguousBilling, checkpoint: associated))

        // Associating an existing job stays refused: verification compares the
        // provider's tracking reference against the persisted fingerprint, and
        // a checkpoint that never persisted one has nothing to compare.
        #expect(!SpeechmaticsRecoveryAuthorization.canAssociateExistingJob(
            jobStatus: .ambiguousBilling, checkpoint: stranded))
        // The explicit confirmation is still required for the new attempt.
        #expect(!SpeechmaticsRecoveryAuthorization.canStartNewAttempt(
            confirmed: false, finished: true, hasAudio: true, isProcessing: false,
            jobStatus: .ambiguousBilling, checkpoint: stranded))
    }

    // MARK: - M3 · distinguish hashing from a possibly billed request

    @MainActor @Test func onlyThePartBeforeDeepgramSubmissionCanResumeAutomatically() throws {
        let library = try Library()
        defer { library.cleanUp() }
        let session = library.interrupted(cloud: .init(
            state: .queued, requestFingerprint: "pending-audio-hash", estimatedCostUSD: 0.1,
            requestID: nil, retryAfter: nil, lastHTTPStatus: nil, lastErrorCode: nil,
            updatedAt: Date(), provider: .deepgram))
        try library.write(session)
        RecordingStore.reconcileStaleTranscripts(in: library.url)
        var job = try #require(library.reloadedJob())
        #expect(job.isDueForAutomaticRetry())
        #expect(!CloudFallbackPolicy.requiresReview(job.cloud))

        // Restore a running job and cross the same durable boundary the provider awaits before sending.
        try library.write(session)
        try RecordingCoordinator.persistDeepgramSubmission(sessionID: session.id, fingerprint: "deepgram|audio", in: library.url)
        job = try #require(library.reloadedJob())
        #expect(job.cloud?.requestFingerprint == "deepgram|audio")
        #expect(job.cloud?.state == .uploading)
        RecordingStore.reconcileStaleTranscripts(in: library.url)
        job = try #require(library.reloadedJob())
        #expect(job.status == .ambiguousBilling)
        #expect(!job.isDueForAutomaticRetry())
        job.queueForRetry()
        #expect(job.status == .ambiguousBilling)
        #expect(CloudTranscriptionSpendLedger.chargeableFingerprints(in: RecordingStore.sessions(in: library.url)) == ["deepgram|audio"])
    }

    @Test func legacyDeepgramUploadsStayHeldUntilAnExplicitLocalRecovery() throws {
        let library = try Library()
        defer { library.cleanUp() }
        // Older versions used the same nil-ID placeholder while hashing AND while awaiting the response.
        let legacy = CloudTranscriptionJob(state: .uploading, requestFingerprint: "pending-audio-hash",
            estimatedCostUSD: 0.1, requestID: nil, retryAfter: nil, lastHTTPStatus: nil,
            lastErrorCode: nil, updatedAt: Date())
        var lostResponse = legacy
        lostResponse.state = .ambiguousBilling
        for checkpoint in [legacy, lostResponse] {
            var session = library.interrupted(cloud: checkpoint)
            try library.write(session)
            RecordingStore.reconcileStaleTranscripts(in: library.url)
            var job = try #require(library.reloadedJob())
            #expect(job.status == .ambiguousBilling)
            #expect(!job.isDueForAutomaticRetry())
            let started = job.startLocalRecovery()
            let repeated = job.startLocalRecovery()
            #expect(started)
            #expect(!repeated)
            session.transcriptionJob = job
            try library.write(session)
            let restored = try #require(library.reloadedJob())
            #expect(restored.interruptedDeepgramUpload == checkpoint)
            #expect(restored.cloud == nil)
            #expect(!restored.shouldProcessTranscriptTextWithAI)
            #expect(restored.status == .queued)
        }
    }

    // MARK: - M4 · a job Speechmatics will never answer for again

    @Test func anExpiredSpeechmaticsJobIsTerminal() {
        #expect(SpeechmaticsJobLifecycle.isTerminalFailure("expired"))
        #expect(SpeechmaticsJobLifecycle.isTerminalFailure("rejected"))
        #expect(SpeechmaticsJobLifecycle.isTerminalFailure("deleted"))
        #expect(!SpeechmaticsJobLifecycle.isTerminalFailure("running"))
        #expect(!SpeechmaticsJobLifecycle.isTerminalFailure("done"))
    }

    /// The bug: the `.rejected` and 404/410 arms fell into a no-op `break` and
    /// re-persisted the same dead job ID, so every later attempt re-polled a
    /// job the provider no longer has.
    @Test func onlyATerminalRejectionReleasesTheProviderJobID() {
        #expect(SpeechmaticsTerminalJobRelease.releasesJobID(.rejected("content policy"), hasJobID: true))
        #expect(SpeechmaticsTerminalJobRelease.releasesJobID(
            .actionRequired(status: 404, message: "Not found"), hasJobID: true))
        #expect(SpeechmaticsTerminalJobRelease.releasesJobID(
            .actionRequired(status: 410, message: "Gone"), hasJobID: true))

        // A live job keeps its ID: these are the failures a retry can resume.
        #expect(!SpeechmaticsTerminalJobRelease.releasesJobID(
            .actionRequired(status: 401, message: "Unauthorized"), hasJobID: true))
        #expect(!SpeechmaticsTerminalJobRelease.releasesJobID(
            .retryable(status: 503, retryAfter: nil, message: "busy"), hasJobID: true))
        #expect(!SpeechmaticsTerminalJobRelease.releasesJobID(
            .invalidResponse("unreadable"), hasJobID: true))
        #expect(!SpeechmaticsTerminalJobRelease.releasesJobID(.rejected("rejected"), hasJobID: false))
    }

    /// The released job was accepted once, so its fingerprint is already
    /// `completed` in the spend ledger and `authorize` would return early for
    /// it. The next attempt is a second paid job and needs its own entry.
    @Test func aReleasedJobLeavesItsSpendFingerprintBehind() {
        let settled = "speechmatics|session|digest|bytes|duration|options"
        let next = SpeechmaticsTerminalJobRelease.nextFingerprint(settled, releasingJobID: true)
        #expect(next != settled)
        #expect(next.hasPrefix(settled))
        #expect(SpeechmaticsTerminalJobRelease.nextFingerprint(settled, releasingJobID: false) == settled)
        // Nothing to derive from: keep what is there rather than invent one.
        #expect(SpeechmaticsTerminalJobRelease.nextFingerprint("pending-audio-hash",
                                                               releasingJobID: true) == "pending-audio-hash")
    }

    /// Why the dead ID had to go: an accepted job ID outranks the engine
    /// preference everywhere it is read, so a recording holding one could not
    /// be transcribed on this Mac either.
    @Test func releasingTheDeadJobLetsAnotherEngineTranscribeTheRecording() {
        var checkpoint = CloudTranscriptionJob(
            state: .actionRequired, requestFingerprint: "speechmatics|session|digest",
            estimatedCostUSD: 0.1, requestID: "dead-job", retryAfter: nil, lastHTTPStatus: 404,
            lastErrorCode: nil, updatedAt: Date(), provider: .speechmatics,
            phase: .actionRequired, providerJobID: "dead-job", providerRegion: "us1")
        #expect(TranscriptionEngineResolver.resolve(preference: .sfSpeech, language: .english,
            checkpoint: checkpoint) == .speechmatics)

        checkpoint.providerJobID = nil
        #expect(TranscriptionEngineResolver.resolve(preference: .sfSpeech, language: .english,
            checkpoint: checkpoint) == .sfSpeech(language: "en"))
        // The recording is routable again, and nothing is held for review.
        #expect(!CloudFallbackPolicy.requiresReview(checkpoint))
        var job = TranscriptionJob(status: .actionRequired, cloud: checkpoint)
        job.queueForRetry()
        #expect(job.status == .queued)
        #expect(MeetingTranscriptionAction.evaluate(isFinished: true, hasAudio: true,
                                                    job: job, isProcessing: false) == .transcribe)
    }
}

/// A recordings root of its own, holding one finished capture whose
/// transcription was interrupted mid-run.
private struct Library {
    let url: URL
    private let start = Date(timeIntervalSince1970: 1_796_100_000)

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-cloud-checkpoint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: url) }

    func interrupted(cloud: CloudTranscriptionJob) -> RecordingSession {
        var session = RecordingSession(event: event(), notePath: nil, sourceKind: .manual, startedAt: start)
        session.folderPath = "Unclassified/capture"
        session.endedAt = start.addingTimeInterval(600)
        session.state = .completed
        session.transcriptStatus = .inProgress
        session.transcriptionJob = TranscriptionJob(status: .running, attemptCount: 1,
                                                    startedAt: start, cloud: cloud)
        return session
    }

    func write(_ session: RecordingSession) throws { try session.persist(in: url) }

    func reloadedJob() -> TranscriptionJob? {
        RecordingStore.sessions(in: url).first?.transcriptionJob
    }

    private func event() -> UnifiedEvent {
        UnifiedEvent(dedupKey: "local:cloud-checkpoint", title: "Capture", startTs: start,
                     endTs: start.addingTimeInterval(3600), isAllDay: false, status: "confirmed",
                     effectiveResponse: nil, meetingURL: nil, location: nil, descriptionText: nil,
                     htmlLink: nil, organizerEmail: nil, attendeesJSON: nil, iCalUID: nil,
                     winnerAccountEmail: "owner@example.com", projectId: nil,
                     projectConfidence: nil, sourcesJSON: "[]")
    }
}
