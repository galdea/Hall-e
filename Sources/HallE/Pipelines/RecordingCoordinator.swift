import Foundation
import AppKit
import AVFoundation

/// End-to-end local recording pipeline. A completed audio file is never treated
/// as disposable merely because Speech, a vault, or one of two audio tracks
/// fails: the durable job can always be retried from its own folder.
@MainActor
enum RecordingCoordinator {
    private static var recovering = false
    private static var scheduledCloudRetries: [UUID: Task<Void, Never>] = [:]
    private static var activeSessions = Set<UUID>()
    private static var manualTranscriptionRequests = MeetingTranscriptionRequestGate()
    /// Captures whose *Guardar* / *Descartar* question is still open at Stop
    /// (ADR 0009 §9). Nothing may pick them up for transcription meanwhile, and
    /// the answer — not a background retry — decides what happens to them.
    ///
    /// Deliberately not part of `isProcessing`: a *Descartar* has to be able to
    /// reach `RecordingDeletionService`, whose guard reads that.
    private static var heldForStopAnswer = Set<UUID>()

    static func isProcessing(sessionID: UUID) -> Bool {
        activeSessions.contains(sessionID) || manualTranscriptionRequests.contains(sessionID)
    }

    static func holdForStopAnswer(sessionID: UUID) { heldForStopAnswer.insert(sessionID) }
    static func releaseStopAnswerHold(sessionID: UUID) { heldForStopAnswer.remove(sessionID) }
    static func isHeldForStopAnswer(sessionID: UUID) -> Bool { heldForStopAnswer.contains(sessionID) }

    /// The outermost `defer` of both pipelines, so it runs after their last
    /// save: a name typed during the Stop hand-off is applied to what is on
    /// disk now, instead of being overwritten by a copy fetched before it.
    private static func endHandoff(for incoming: RecordingSession) {
        let stillProcessing = isProcessing(sessionID: incoming.id)
        let dedupKey = incoming.eventDedupKey
        Task { @MainActor in
            await AdHocMeetingRenameService.finishedProcessing(dedupKey: dedupKey,
                                                               stillProcessing: stillProcessing)
        }
    }

    static func cancelScheduledRetry(sessionID: UUID) {
        scheduledCloudRetries.removeValue(forKey: sessionID)?.cancel()
    }

    static func startRecording(for event: UnifiedEvent) {
        guard RecordingService.shared.isRecording == false else { return }
        let consent = NSAlert()
        consent.messageText = PublicUICopy.text("Record this meeting?", "¿Grabar esta reunión?")
        consent.informativeText = PublicUICopy.text(
            "Hall-e records locally. Tell every participant before recording.",
            "Hall-e graba localmente. Avísale a cada participante antes de grabar.")
        consent.addButton(withTitle: PublicUICopy.text("Start Recording", "Iniciar grabación"))
        consent.addButton(withTitle: PublicUICopy.text("Cancel", "Cancelar"))
        guard consent.runModal() == .alertFirstButtonReturn else { return }
        startMeetingRecording(event, sourceKind: .calendarMeeting)
    }

    static func startAutomaticRecording(for event: UnifiedEvent) {
        guard AppPreferences.autoRecordCalendarMeetings,
              event.meetingURL != nil,
              RecordingService.shared.isRecording == false else { return }
        startMeetingRecording(event, sourceKind: .calendarMeeting)
    }

    /// Called after the explicit browser/call prompt. The prompt itself is the
    /// consent action, so do not show a second competing dialog here.
    static func startDetectedCall(for event: UnifiedEvent, identity: CallIdentity,
                                  localEvent: LocalCaptureEvent? = nil) {
        guard RecordingService.shared.isRecording == false else { return }
        let notePath = ensureNote(for: event, kind: localEvent == nil ? .meeting : .call)
        let source = identity.provider.recordingSource
        Task {
            let sessionID = await RecordingService.shared.startCall(for: event, notePath: notePath, sourceKind: source) { session in
                Task {
                    if let localID = session.localCaptureEventID {
                        await LocalCaptureEventStore.shared.finish(id: localID)
                    }
                    if localEvent == nil {
                        await transcribeAndMerge(session: session, event: event)
                    } else {
                        await finishCall(session: session, event: event)
                    }
                }
            }
            if let sessionID { RecordingService.shared.attachCall(sessionID: sessionID, identityKey: identity.key, localCaptureEventID: localEvent?.id) }
        }
    }

    private static func startMeetingRecording(_ event: UnifiedEvent, sourceKind: RecordingSourceKind) {
        let notePath = ensureNote(for: event, kind: .meeting)
        Task {
            await RecordingService.shared.start(for: event, notePath: notePath, sourceKind: sourceKind) { session in
                Task { await transcribeAndMerge(session: session, event: event) }
            }
        }
    }

    private static func ensureNote(for event: UnifiedEvent, kind: NoteKind) -> String? {
        guard let service = MeetingNoteService.make() else { return nil }
        do {
            return try service.createOrFindMeetingNote(for: event, projectName: event.projectId, kind: kind).vaultRelativePath
        } catch {
            Log.rec.error("note ensure failed: \(error, privacy: .public)")
            return nil
        }
    }

    // MARK: - Durable transcription

    /// Runs after a meeting recording stops, and also for a retry after relaunch.
    static func transcribeAndMerge(session incoming: RecordingSession, event: UnifiedEvent) async {
        defer { endHandoff(for: incoming) }
        // A deferred callback may arrive after explicit deletion. Never revive
        // it from an in-memory snapshot: checkpoint saves create directories.
        guard var session = RecordingStore.allSessions().first(where: { $0.id == incoming.id }) else { return }
        guard activeSessions.insert(incoming.id).inserted else { return }
        defer { activeSessions.remove(incoming.id) }
        session = await RecordingMixdownService.refreshPlaybackMix(for: session)
        guard let result = await transcribeTracks(session: session) else {
            let latest = RecordingStore.allSessions().first(where: { $0.id == session.id })
            updateVaultTranscriptStatus(session: latest ?? session,
                                        value: latest?.transcriptionJob?.status.rawValue ?? "retryable-failed")
            return
        }
        session = result.session
        let transcript = result.transcript

        let service = MeetingNoteService.make()
        var notePath = session.notePath
        if notePath == nil, let available = service {
            do {
                let descriptor = try available.createOrFindMeetingNote(for: event, projectName: event.projectId)
                notePath = descriptor.vaultRelativePath
                session.notePath = notePath
                session.save()
            } catch { Log.obsidian.error("late note creation failed: \(error, privacy: .public)") }
        }
        // Name and file the recording before the note is pointed at it: the
        // transcript is already durable on disk, and doing it here means
        // `recording_path` is written once, at the final location.
        session = await RecordingLibrary.fileByContent(session: session, event: event,
                                                       transcript: transcript.plainText)
        notifyRecordingChanged()

        if let service, let notePath {
            let pb = VaultPathBuilder(config: service.config)
            let writer = VaultWriter(vaultURL: service.vaultURL)
            attemptVaultUpdate("recording_path frontmatter") {
                try writer.updateFrontmatter(relativePath: notePath, key: "recording_path",
                                              value: session.folderURL.path, pathBuilder: pb)
            }
            attemptVaultUpdate("transcript merge") {
                try writer.mergeSection(relativePath: notePath, section: "transcript",
                                        newContent: transcriptBody(transcript),
                                        headingAnchor: "Transcript", mode: .replace, pathBuilder: pb)
            }
            attemptVaultUpdate("transcript_status frontmatter") {
                try writer.updateFrontmatter(relativePath: notePath, key: "transcript_status",
                                              value: "completed", pathBuilder: pb)
            }
            let context = MeetingContext(title: event.title, project: event.projectId,
                                         date: HalleDate.day(event.startTs),
                                         attendees: event.attendees.compactMap { $0.email })
            if session.transcriptionJob?.shouldProcessTranscriptTextWithAI != false {
                await TranscriptPostProcessor(service: service, notePath: notePath, context: context)
                    .enrich(transcript: transcript.plainText)
            }
        }
        await VaultIndex.shared.reindex()
    }

    /// Manual WhatsApp entry remains available; all provider calls now use the
    /// same persisted multi-track transcriber.
    static func startCallRecording() {
        guard RecordingService.shared.isRecording == false else { return }
        let consent = NSAlert()
        consent.messageText = PublicUICopy.text("Record this WhatsApp call?", "¿Grabar esta llamada de WhatsApp?")
        consent.informativeText = PublicUICopy.text(
            "Hall-e records locally. Tell the other participant before recording.",
            "Hall-e graba localmente. Avísale a la otra persona antes de grabar.")
        consent.addButton(withTitle: PublicUICopy.text("Record", "Grabar"))
        consent.addButton(withTitle: PublicUICopy.text("Cancel", "Cancelar"))
        guard consent.runModal() == .alertFirstButtonReturn else { return }
        let event = CallEvent.makeWhatsAppCall()
        Task {
            await RecordingService.shared.startCall(for: event, notePath: nil, sourceKind: .whatsAppCall) { session in
                Task { await finishCall(session: session, event: event) }
            }
        }
    }

    static func finishCall(session incoming: RecordingSession, event: UnifiedEvent) async {
        defer { endHandoff(for: incoming) }
        guard var session = RecordingStore.allSessions().first(where: { $0.id == incoming.id }) else { return }
        guard activeSessions.insert(incoming.id).inserted else { return }
        defer { activeSessions.remove(incoming.id) }
        session = await RecordingMixdownService.refreshPlaybackMix(for: session)
        guard let result = await transcribeTracks(session: session) else { return }
        session = result.session
        let transcript = result.transcript

        var classified = event
        classified.descriptionText = transcript.plainText
        let classifier = MeetingClassifier()
        var classification = classifier.classifyTranscript(text: transcript.plainText)
        let aiConfig = LLMProviderConfig.load()
        let transcriptAIConsent = aiConfig.useAI &&
            (aiConfig.kind == .ollama || aiConfig.kind == .lmStudio || aiConfig.allowCloudTranscriptProcessing)
        if session.transcriptionJob?.shouldProcessTranscriptTextWithAI != false && transcriptAIConsent {
            let provider = LLMProviderFactory.make(config: aiConfig)
            if !(provider is DisabledLLMProvider), !classifier.isConfident(classification),
               let ai = await classifier.aiClassify(classified, provider: provider) {
                classification = ai
            }
        }
        let projectName = classification.requires_user_confirmation ? nil : classification.project
        classified.projectId = projectName
        classified.projectConfidence = classification.confidence

        guard let service = MeetingNoteService.make() else { return }
        do {
            let descriptor = try service.createOrFindMeetingNote(for: classified, projectName: projectName, kind: .call)
            session.notePath = descriptor.vaultRelativePath
            session.save()
            if let localID = session.localCaptureEventID {
                await LocalCaptureEventStore.shared.updateNote(id: localID, notePath: descriptor.vaultRelativePath)
            }
            // File the call now that the transcript has told us which project it
            // belongs to — a call starts out unclassified by definition.
            session = await RecordingLibrary.fileByContent(session: session, event: classified,
                                                           transcript: transcript.plainText)
            notifyRecordingChanged()
            let pb = VaultPathBuilder(config: service.config)
            let writer = VaultWriter(vaultURL: service.vaultURL)
            attemptVaultUpdate("call recording_path frontmatter") {
                try writer.updateFrontmatter(relativePath: descriptor.vaultRelativePath, key: "recording_path",
                                              value: session.folderURL.path, pathBuilder: pb)
            }
            attemptVaultUpdate("call transcript merge") {
                try writer.mergeSection(relativePath: descriptor.vaultRelativePath, section: "transcript",
                                        newContent: transcriptBody(transcript), headingAnchor: "Transcript",
                                        mode: .replace, pathBuilder: pb)
            }
            attemptVaultUpdate("call transcript_status frontmatter") {
                try writer.updateFrontmatter(relativePath: descriptor.vaultRelativePath, key: "transcript_status",
                                              value: "completed", pathBuilder: pb)
            }
            let context = MeetingContext(title: classified.title, project: projectName,
                                         date: HalleDate.day(classified.startTs), attendees: [])
            if session.transcriptionJob?.shouldProcessTranscriptTextWithAI != false {
                await TranscriptPostProcessor(service: service, notePath: descriptor.vaultRelativePath, context: context)
                    .enrich(transcript: transcript.plainText)
            }
            await VaultIndex.shared.reindex()
        } catch { Log.rec.error("call note creation failed: \(error, privacy: .public)") }
    }

    static func retry(session: RecordingSession) {
        requestTranscription(sessionID: session.id)
    }

    static func retryAll() {
        let sessions = RecordingStore.allSessions().filter {
            !isProcessing(sessionID: $0.id)
                && ($0.transcriptionJob ?? .legacy(status: $0.transcriptStatus)).status == .retryableFailed
        }
        for session in sessions { _ = RecordingStore.queueRetry(slug: session.slug) }
        notifyRecordingChanged()
        Task { await resumeQueuedJobsWhenIdle() }
    }

    /// Re-runs a completed session after the existing confirmation. The active
    /// transcript remains on disk until a validated replacement is promoted.
    static func retranscribe(session: RecordingSession) {
        requestTranscription(sessionID: session.id, confirmedRetranscription: true)
    }

    /// Associates an already-created Speechmatics job only after its immutable
    /// tracking reference has been read back from the original region.
    static func recoverSpeechmaticsJob(sessionID: UUID, jobID: String) async throws -> String {
        guard let session = RecordingStore.allSessions().first(where: { $0.id == sessionID }),
              session.isFinished, session.hasPlayableAudio,
              !activeSessions.contains(sessionID),
              let job = session.transcriptionJob,
              let checkpoint = job.cloud,
              SpeechmaticsRecoveryAuthorization.canAssociateExistingJob(jobStatus: job.status,
                                                                         checkpoint: checkpoint),
              let fingerprint = speechmaticsFingerprint(checkpoint.requestFingerprint),
              let regionName = checkpoint.providerRegion,
              let region = SpeechmaticsRegion(rawValue: regionName) else {
            throw SpeechmaticsError.jobIdentityMismatch
        }
        guard activeSessions.insert(sessionID).inserted else {
            throw SpeechmaticsError.jobIdentityMismatch
        }
        defer { activeSessions.remove(sessionID) }
        let audioURL = session.playbackURL
        let duration = (try? await AVURLAsset(url: audioURL).load(.duration)).map(CMTimeGetSeconds) ?? 0
        let provider = SpeechmaticsTranscriptionProvider(configuration: .init(region: region),
            rawResponseDirectory: session.folderURL, duration: duration,
            responseCache: AppPaths.speechmaticsResponseCacheDir)
        let providerStatus = try await provider.verifyExistingJob(jobID: jobID, expectedFingerprint: fingerprint)
        guard var latest = RecordingStore.allSessions().first(where: { $0.id == sessionID }),
              var latestJob = latest.transcriptionJob,
              latestJob.status == .ambiguousBilling,
              latestJob.cloud?.requestFingerprint == checkpoint.requestFingerprint,
              latestJob.cloud?.providerJobID == nil else {
            throw SpeechmaticsError.jobIdentityMismatch
        }
        latestJob.status = .queued
        latestJob.lastError = nil
        latestJob.queuedAt = Date()
        latestJob.startedAt = nil
        latestJob.cloud?.state = .awaitingResponse
        latestJob.cloud?.phase = .polling
        latestJob.cloud?.provider = .speechmatics
        latestJob.cloud?.providerJobID = jobID
        latestJob.cloud?.requestID = jobID
        latestJob.cloud?.retryAfter = nil
        latestJob.cloud?.updatedAt = Date()
        latest.transcriptionJob = latestJob
        latest.transcriptStatus = .pending
        try latest.persist()
        notifyRecordingChanged()
        return providerStatus
    }

    /// Starts a new provider submission only after an explicit user decision
    /// made after checking the provider job list. The prior transcript remains
    /// untouched until a replacement validates and is promoted.
    static func authorizeNewSpeechmaticsAttempt(sessionID: UUID, userConfirmedPossibleDuplicateCharge: Bool) throws {
        guard var session = RecordingStore.allSessions().first(where: { $0.id == sessionID }),
              var job = session.transcriptionJob,
              let checkpoint = job.cloud,
              SpeechmaticsRecoveryAuthorization.canStartNewAttempt(
                confirmed: userConfirmedPossibleDuplicateCharge, finished: session.isFinished,
                hasAudio: session.hasPlayableAudio, isProcessing: isProcessing(sessionID: sessionID),
                jobStatus: job.status, checkpoint: checkpoint) else {
            throw SpeechmaticsError.jobIdentityMismatch
        }
        // A distinct fingerprint keeps a second confirmed upload visible as a
        // separate spend reservation and prevents ledger deduplication. A
        // checkpoint that proves nothing was ever sent has no earlier upload to
        // stay distinct from: it keeps its placeholder, so the provider derives
        // the recording's own fingerprint and reuses the unspent reservation.
        let freshFingerprint: String
        if SpeechmaticsRecoveryAuthorization.provesNoSubmission(checkpoint) {
            freshFingerprint = checkpoint.requestFingerprint
        } else if let distinct = SpeechmaticsManualRetryFingerprint.make(
            previous: checkpoint.requestFingerprint, attemptID: UUID()) {
            freshFingerprint = distinct
        } else {
            throw SpeechmaticsError.jobIdentityMismatch
        }
        job.status = .queued
        job.lastError = nil
        job.queuedAt = Date()
        job.startedAt = nil
        job.completedAt = nil
        job.cloud?.state = .queued
        job.cloud?.phase = .actionRequired
        job.cloud?.requestFingerprint = freshFingerprint
        job.cloud?.requestID = nil
        job.cloud?.providerJobID = nil
        job.cloud?.retryAfter = nil
        job.cloud?.updatedAt = Date()
        session.transcriptionJob = job
        session.transcriptStatus = .pending
        try session.persist()
        notifyRecordingChanged()
    }

    static func requestTranscription(sessionID: UUID, confirmedRetranscription: Bool = false) {
        // Reload instead of trusting a row or confirmation dialog's snapshot.
        guard let session = RecordingStore.allSessions().first(where: { $0.id == sessionID }) else { return }
        let action = MeetingTranscriptionAction.forSession(session, isProcessing: isProcessing(sessionID: sessionID))
        guard manualTranscriptionRequests.begin(sessionID, action: action,
                                                confirmedRetranscription: confirmedRetranscription) else { return }
        let job = session.transcriptionJob ?? .legacy(status: session.transcriptStatus)
        let queued: Bool
        if action == .retranscribe {
            queued = RecordingStore.queueRetranscription(slug: session.slug) != nil
        } else if job.status == .queued {
            // Wake the existing queue; do not reset accepted jobs or backoff.
            queued = true
        } else {
            queued = RecordingStore.queueRetry(slug: session.slug) != nil
        }
        guard queued else { manualTranscriptionRequests.finish(sessionID); return }
        notifyRecordingChanged()
        Task {
            // The existing serial worker/active-session guard owns the request
            // after this synchronous main-actor handoff. Do not keep this row
            // locked while unrelated recordings finish in the same queue.
            manualTranscriptionRequests.finish(sessionID)
            await resumeQueuedJobsWhenIdle()
            notifyRecordingChanged()
        }
    }

    static func resumeQueuedJobsWhenIdle() async {
        guard !recovering else {
            Log.rec.info("transcription recovery skipped: another recovery is active")
            return
        }
        guard RecordingService.shared.canProcessQueuedTranscriptions else {
            Log.rec.info("transcription recovery skipped: recorder is active")
            return
        }
        recovering = true
        defer { recovering = false }
        // Avoid a busy loop if metadata cannot be saved. A later persisted
        // attempt may still become due while another recording is processing.
        var attemptedCounts: [UUID: Int] = [:]
        while RecordingService.shared.canProcessQueuedTranscriptions {
            let sessions = RecordingStore.queuedSessions().filter {
                !activeSessions.contains($0.id) && !heldForStopAnswer.contains($0.id)
                    && attemptedCounts[$0.id] != ($0.transcriptionJob?.attemptCount ?? 0)
            }
            for session in sessions {
                if let date = session.transcriptionJob?.cloud?.retryAfter, date > Date(),
                   scheduledCloudRetries[session.id] == nil {
                    scheduleCloudRetry(sessionID: session.id, after: date.timeIntervalSinceNow)
                }
            }
            guard let session = sessions.first(where: {
                ($0.transcriptionJob ?? .legacy(status: $0.transcriptStatus)).isDueForAutomaticRetry()
            }) else { return }
            attemptedCounts[session.id] = session.transcriptionJob?.attemptCount ?? 0
            Log.rec.info("transcription recovery starting \(session.slug, privacy: .public)")
            await resume(session)
        }
    }

    private static func resume(_ session: RecordingSession) async {
        guard RecordingService.shared.canProcessQueuedTranscriptions,
              !activeSessions.contains(session.id), !heldForStopAnswer.contains(session.id),
              let session = RecordingStore.allSessions().first(where: { $0.id == session.id }),
              (session.transcriptionJob ?? .legacy(status: session.transcriptStatus)).isDueForAutomaticRetry() else { return }
        let event = session.eventSnapshot ?? recoveryEvent(for: session)
        if session.localCaptureEventID != nil || session.sourceKind == .whatsAppCall || session.eventDedupKey.hasPrefix("whatsapp:") {
            await finishCall(session: session, event: event)
        } else {
            await transcribeAndMerge(session: session, event: event)
        }
    }

    private static func recoveryEvent(for session: RecordingSession) -> UnifiedEvent {
        UnifiedEvent(dedupKey: session.eventDedupKey, title: session.eventTitle,
                     startTs: session.eventStartAt ?? session.startedAt,
                     endTs: session.endedAt ?? session.startedAt, isAllDay: false,
                     status: "confirmed", effectiveResponse: nil, meetingURL: nil, location: nil,
                     descriptionText: nil, htmlLink: nil, organizerEmail: nil, attendeesJSON: nil,
                     iCalUID: nil, winnerAccountEmail: AppPreferences.primaryAccountEmail ?? "",
                     projectId: nil, projectConfidence: nil, sourcesJSON: "[]")
    }

    private static func transcribeTracks(session initial: RecordingSession) async -> (session: RecordingSession, transcript: Transcript)? {
        var session = initial
        var job = session.transcriptionJob ?? .legacy(status: session.transcriptStatus)
        if job.status == .completed, let transcript = TranscriptStore.load(session) {
            return (session, transcript)
        }
        if CloudFallbackPolicy.requiresReview(job.cloud) {
            job.status = .ambiguousBilling
            job.lastError = "The prior cloud upload has no confirmed outcome. Review it before submitting audio again."
            session.transcriptionJob = job
            session.transcriptStatus = .failed
            session.save(); notifyRecordingChanged()
            return nil
        }
        job.beginAttempt()
        // A run resumes only the checkpoints it wrote itself, which live in a
        // staging file. The active transcript.json is never a run's baseline:
        // appending to it duplicated every sentence of a local re-transcription
        // and kept a previous provider's segments forever. Starting fresh also
        // drops the old chunk flags, so a later resume cannot skip chunks this
        // run never transcribed.
        let savedTranscript = TranscriptStaging.baseline(job: job, staged: TranscriptStaging.load(for: session))
        if savedTranscript == nil {
            TranscriptStaging.discard(for: session)
            job.tracks = []
        }
        session.transcriptionJob = job
        session.transcriptStatus = .inProgress
        session.save(); notifyRecordingChanged()

        let prior = savedTranscript ?? Transcript(sessionID: session.id, localeUsed: session.localeUsed ?? "en-US",
                                                                segments: [], status: .pending, source: "sfspeech-on-device")
        let tracks = availableTracks(for: session)
        guard !tracks.isEmpty else {
            return markJobFailed(session: session, message: "No recording audio is available.")
        }

        let languagePreference = AppPreferences.transcriptionLanguage
        let preference = AppPreferences.transcriptionEngine
        let resolved = TranscriptionEngineResolver.resolve(
            preference: preference,
            language: languagePreference,
            availability: cloudAvailability(),
            checkpoint: job.cloud
        )

        // A returned Speechmatics job ID is a durable remote checkpoint. Resume
        // it regardless of a later global engine change; creating a different
        // provider request here could double-charge the same recording.
        if job.cloud?.provider == .speechmatics, job.cloud?.providerJobID != nil {
            return await transcribeSpeechmatics(session: session, prior: prior)
        }

        if case .deepgram = resolved {
            return await transcribeDeepgram(session: session, prior: prior, preference: preference)
        }
        if case .speechmatics = resolved {
            return await transcribeSpeechmatics(session: session, prior: prior)
        }

        let persistence = TranscriptionCheckpointPersistence(session: session, transcript: prior)
        var successfulTrack = false
        var failedTrack = false
        var locale = prior.localeUsed

        for input in tracks {
            let current = await persistence.track(named: input.track)
            if current?.status == .completed, savedTranscript != nil {
                successfulTrack = true
                continue
            }
            await persistence.beginTrack(input.track, fileName: input.url.lastPathComponent)
            let existing = await persistence.segments(for: input.track)
            // If transcript.json was lost, recompute instead of trusting orphaned
            // checkpoint flags. Repeating a chunk is safer than silently omitting it.
            let completed = existing.isEmpty ? [] : (await persistence.completedChunks(for: input.track))
            do {
                let result: Transcript
                switch resolved {
                case .deepgram:
                    // The whole mixed file is uploaded once so speaker labels
                    // remain stable across the meeting. Handled above.
                    throw DeepgramError.invalidResponse("Deepgram track routing error.")
                case .speechmatics:
                    throw SpeechmaticsError.invalidResponse("Speechmatics track routing error.")
                case .sfSpeech(let language):
                    result = try await LocalTranscriptionProvider().transcribe(
                        fileURL: input.url, sessionID: session.id, track: input.track,
                        existingSegments: existing, completedChunkIndexes: completed,
                        language: language, timelineOffset: session.timelineOffset(for: input.track),
                        onPrepared: { chunks in
                            await persistence.configure(track: input.track, chunks: chunks)
                        },
                        onCheckpoint: { checkpoint in
                            await persistence.checkpoint(track: input.track, checkpoint: checkpoint)
                        })
                }
                locale = result.localeUsed
                successfulTrack = true
                await persistence.complete(track: input.track, locale: locale, source: result.source)
            } catch {
                failedTrack = true
                await persistence.fail(track: input.track, message: TranscriptionErrorSanitizer.message(error))
            }
        }

        // The model is deliberately held across mic + system tracks, then
        // released before the next queued recording starts.

        var snapshot = await persistence.snapshot()
        if successfulTrack && !failedTrack {
            snapshot.session.transcriptionJob?.status = .completed
            snapshot.session.transcriptionJob?.completedAt = Date()
            snapshot.session.transcriptionJob?.lastError = nil
            snapshot.session.transcriptStatus = .completed
            snapshot.session.localeUsed = locale
            snapshot.transcript.localeUsed = locale
            snapshot.transcript.status = .completed
            snapshot.transcript.segments.sort { $0.start < $1.start }
            // Promote last. A failure here leaves the previous transcript
            // active on disk, so the job must not be recorded as completed.
            do { try TranscriptStaging.promote(snapshot.transcript, for: snapshot.session) }
            catch {
                return markJobFailed(session: snapshot.session,
                                     message: TranscriptionErrorSanitizer.message(error))
            }
            snapshot.session.save(); notifyRecordingChanged()
            return (snapshot.session, snapshot.transcript)
        }
        let message = snapshot.session.transcriptionJob?.tracks.compactMap(\.lastError).first
            ?? "Hall-e could not transcribe the available audio."
        return markJobFailed(session: snapshot.session, message: message)
    }

    /// Refusing the upload is the safe half of the choice: a paid transcript
    /// covering one side of a call, merged into the note as if it covered the
    /// meeting, is worse than no transcript and a Retry that rebuilds the mix.
    /// The on-device engine is unaffected — it reads each track separately.
    static var incompleteMixMessage: String {
        PublicUICopy.text(
            "Hall-e could not combine the microphone and the other audio into one file, so a cloud transcript would cover your side of the call only. The recording is safe; retry to rebuild the mix.",
            "Hall-e no pudo combinar el micrófono y el otro audio en un solo archivo, así que una transcripción en la nube cubriría solo tu lado de la llamada. La grabación está a salvo; reintenta para rehacer la mezcla.")
    }

    /// Not private: the audio import resolves the same engine before queueing
    /// anything, so it can ask before a paid provider is used.
    static func cloudAvailability() -> CloudFallbackPolicy.Availability {
        .init(deepgramConfigured: !DeepgramTranscriptionProvider.credentials().isEmpty,
              deepgramConsented: AppPreferences.allowCloudAudioTranscription,
              speechmaticsConfigured: AppPreferences.speechmaticsRegion?.isSupported == true
                  && !(KeychainStore.get(account: KeychainStore.speechmaticsTranscriptionAccount) ?? "").isEmpty,
              speechmaticsConsented: AppPreferences.allowSpeechmaticsAudioTranscription)
    }

    private static func transcribeDeepgram(session initial: RecordingSession,
                                           prior: Transcript,
                                           preference: TranscriptionEnginePreference) async -> (session: RecordingSession, transcript: Transcript)? {
        var session = initial
        let audioURL = session.playbackURL
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            return markJobFailed(session: session, message: "No mixed recording audio is available for Deepgram.")
        }
        guard !session.mixedAudioIsIncomplete else {
            return markJobFailed(session: session, message: incompleteMixMessage)
        }
        let assetDuration = (try? await AVURLAsset(url: audioURL).load(.duration)).map(CMTimeGetSeconds) ?? 0
        let duration = assetDuration.isFinite && assetDuration > 0
            ? assetDuration : max(0, (session.endedAt ?? Date()).timeIntervalSince(session.startedAt))
        let estimate = DeepgramConfiguration.estimatedCostUSD(duration: duration)
        var job = session.transcriptionJob ?? .legacy(status: session.transcriptStatus)
        job.cloud = .init(state: AppPreferences.allowCloudAudioTranscription ? .uploading : .consentBlocked,
                          requestFingerprint: "pending-audio-hash", estimatedCostUSD: estimate,
                          requestID: nil, retryAfter: nil, lastHTTPStatus: nil, lastErrorCode: nil,
                          updatedAt: Date())
        session.transcriptionJob = job
        session.save(); notifyRecordingChanged()

        do {
            let provider = DeepgramTranscriptionProvider(configuration: .init(),
                                                         rawResponseDirectory: session.folderURL,
                                                         duration: duration,
                                                         responseCache: AppPaths.deepgramResponseCacheDir)
            var replacement = try await provider.transcribe(fileURL: audioURL, sessionID: session.id, track: "mixed")
            replacement.status = .completed
            job.status = .completed
            job.completedAt = Date()
            job.lastError = nil
            job.cloud = .init(state: .completed,
                              requestFingerprint: replacement.providerMetadata?.audioSHA256 ?? "unknown",
                              estimatedCostUSD: estimate,
                              requestID: replacement.providerMetadata?.requestID,
                              retryAfter: nil, lastHTTPStatus: 200, lastErrorCode: nil,
                              updatedAt: Date())
            session.transcriptionJob = job
            session.transcriptStatus = .completed
            session.localeUsed = replacement.localeUsed
            TranscriptStore.save(replacement, to: session)
            session.save(); notifyRecordingChanged()
            await DeepgramCreditMonitor.noteCredentialUsed(replacement.providerMetadata?.credential)
            return (session, replacement)
        } catch let error as DeepgramError {
            var state: CloudTranscriptionState = .retryableFailure
            var status: TranscriptionJobStatus = .retryableFailed
            var retryAfter: Date?
            var httpStatus: Int?
            var code: String?
            switch error {
            case .consentRequired:
                state = .consentBlocked; status = .consentBlocked
            case .missingAPIKey, .spendLimitExceeded, .actionRequired, .creditExhausted:
                state = .actionRequired; status = .actionRequired
                if case .actionRequired(let http, let providerCode) = error { httpStatus = http; code = providerCode }
                if case .creditExhausted = error { httpStatus = 402 }
                if case .missingAPIKey = error { code = "missing_api_key" }
                // Running out of money is the one failure Gabriel cannot discover
                // by waiting, so it raises an alert rather than only a job state.
                await DeepgramCreditMonitor.handle(error)
            case .ambiguousBilling:
                state = .ambiguousBilling; status = .ambiguousBilling
            case .retryable(let http, let date, _):
                retryAfter = date; httpStatus = http
            case .invalidResponse:
                state = .actionRequired; status = .actionRequired
            }
            let message = error.localizedDescription
            if state == .retryableFailure, job.attemptCount < 5 {
                status = .queued
                if retryAfter == nil {
                    let exponential = min(300.0, pow(2.0, Double(max(0, job.attemptCount - 1))) * 5.0)
                    retryAfter = Date().addingTimeInterval(exponential + Double.random(in: 0...2))
                }
            } else if state == .retryableFailure {
                state = .actionRequired; status = .actionRequired
            }
            job.status = status
            job.lastError = message
            job.cloud = .init(state: state, requestFingerprint: job.cloud?.requestFingerprint ?? "pending-audio-hash",
                              estimatedCostUSD: estimate, requestID: nil, retryAfter: retryAfter,
                              lastHTTPStatus: httpStatus, lastErrorCode: code, updatedAt: Date())
            session.transcriptionJob = job
            session.transcriptStatus = .failed
            session.save(); notifyRecordingChanged()
            // Persist the definite rejection before evaluating fallback. The
            // provider has already exhausted its configured Deepgram credentials.
            if CloudFallbackPolicy.fallback(preference: preference, failedEngine: .deepgram,
                                             error: error, availability: cloudAvailability(),
                                             checkpoint: job.cloud) == .speechmatics {
                job.status = .running
                job.lastError = nil
                session.transcriptionJob = job
                session.transcriptStatus = .inProgress
                return await transcribeSpeechmatics(session: session, prior: prior)
            }
            if status == .queued, let retryAfter {
                scheduleCloudRetry(sessionID: session.id, after: max(0, retryAfter.timeIntervalSinceNow))
            }
            // The prior transcript remains active on disk. Returning nil keeps
            // downstream notes/reports from being regenerated from a failure.
            _ = prior
            return nil
        } catch {
            return markJobFailed(session: session, message: TranscriptionErrorSanitizer.message(error))
        }
    }

    private static func transcribeSpeechmatics(
        session initial: RecordingSession,
        prior: Transcript
    ) async -> (session: RecordingSession, transcript: Transcript)? {
        var session = initial
        let audioURL = session.playbackURL
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            return markJobFailed(session: session, message: "No mixed recording audio is available for Speechmatics.")
        }
        var job = session.transcriptionJob ?? .legacy(status: session.transcriptStatus)
        let checkpointRegion = job.cloud?.providerRegion.flatMap(SpeechmaticsRegion.init(rawValue:))
        guard let region = checkpointRegion ?? AppPreferences.speechmaticsRegion else {
            return markJobFailed(session: session, message: SpeechmaticsError.regionRequired.localizedDescription)
        }
        let assetDuration = (try? await AVURLAsset(url: audioURL).load(.duration)).map(CMTimeGetSeconds) ?? 0
        let duration = assetDuration.isFinite && assetDuration > 0
            ? assetDuration : max(0, (session.endedAt ?? Date()).timeIntervalSince(session.startedAt))
        let estimate = SpeechmaticsConfiguration.estimatedCostUSD(duration: duration)
        let existingJobID = job.cloud?.provider == .speechmatics ? job.cloud?.providerJobID : nil
        // Only a new submission uploads audio. Resuming an existing job sends
        // nothing, so blocking it would strand a transcript already paid for.
        guard existingJobID != nil || !session.mixedAudioIsIncomplete else {
            return markJobFailed(session: session, message: incompleteMixMessage)
        }
        job.cloud = .init(state: existingJobID == nil ? .uploading : .awaitingResponse,
                          requestFingerprint: job.cloud?.requestFingerprint ?? "pending-audio-hash",
                          estimatedCostUSD: estimate, requestID: existingJobID,
                          retryAfter: nil, lastHTTPStatus: nil, lastErrorCode: nil,
                          updatedAt: Date(), provider: .speechmatics,
                          phase: existingJobID == nil ? .submitting : .polling,
                          providerJobID: existingJobID, providerRegion: region.rawValue,
                          submissionFingerprintPersisted: existingJobID != nil)
        session.transcriptionJob = job

        do {
            // Submission uncertainty must survive a crash before any paid upload.
            try session.persist()
            notifyRecordingChanged()
            let provider = SpeechmaticsTranscriptionProvider(
                configuration: .init(region: region), rawResponseDirectory: session.folderURL,
                duration: duration, responseCache: AppPaths.speechmaticsResponseCacheDir)
            var replacement = try await provider.transcribe(
                fileURL: audioURL, sessionID: session.id, track: "mixed",
                existingJobID: existingJobID,
                submissionFingerprint: job.cloud?.provider == .speechmatics
                    ? speechmaticsFingerprint(job.cloud?.requestFingerprint ?? "") : nil,
                onFingerprintPrepared: { fingerprint in
                    try persistSpeechmaticsFingerprint(sessionID: session.id, fingerprint: fingerprint)
                },
                onJobCreated: { jobID in try persistSpeechmaticsJobID(sessionID: session.id, jobID: jobID) })

            // Pull the job-ID checkpoint written by the callback into the final
            // atomic completion update.
            if let persisted = RecordingStore.allSessions().first(where: { $0.id == session.id }) {
                session = persisted
                job = persisted.transcriptionJob ?? job
            }
            replacement.status = .completed
            job.status = .completed
            job.completedAt = Date()
            job.lastError = nil
            let jobID = replacement.providerMetadata?.requestID ?? job.cloud?.providerJobID
            job.cloud = .init(state: .completed,
                              requestFingerprint: replacement.providerMetadata?.audioSHA256 ?? "unknown",
                              estimatedCostUSD: estimate, requestID: jobID, retryAfter: nil,
                              lastHTTPStatus: 200, lastErrorCode: nil, updatedAt: Date(),
                              provider: .speechmatics, phase: .completed, providerJobID: jobID)
            job.cloud?.providerRegion = region.rawValue
            session.transcriptionJob = job
            session.transcriptStatus = .completed
            session.localeUsed = replacement.localeUsed
            TranscriptStore.save(replacement, to: session)
            session.save(); notifyRecordingChanged()
            return (session, replacement)
        } catch let error as SpeechmaticsError {
            if let persisted = RecordingStore.allSessions().first(where: { $0.id == session.id }) {
                session = persisted
                job = persisted.transcriptionJob ?? job
            }
            var state: CloudTranscriptionState = .actionRequired
            var status: TranscriptionJobStatus = .actionRequired
            var phase: CloudTranscriptionPhase = .actionRequired
            var retryAfter: Date?
            var httpStatus: Int?
            switch error {
            case .consentRequired:
                state = .consentBlocked; status = .consentBlocked
            case .ambiguousSubmission:
                state = .ambiguousBilling; status = .ambiguousBilling; phase = .ambiguousSubmission
            case .retryable(let http, let date, _):
                state = .retryableFailure; status = .retryableFailed
                retryAfter = date; httpStatus = http
                phase = job.cloud?.providerJobID == nil ? .actionRequired : .polling
            case .actionRequired(let http, _):
                httpStatus = http
            case .missingAPIKey, .regionRequired, .modelTrainingConfirmationRequired,
                 .spendLimitExceeded, .rejected, .invalidResponse, .jobIdentityMismatch:
                break
            }
            if state == .retryableFailure, job.attemptCount < 5 {
                status = .queued
                if retryAfter == nil {
                    let exponential = min(300.0, pow(2.0, Double(max(0, job.attemptCount - 1))) * 5.0)
                    retryAfter = Date().addingTimeInterval(exponential + Double.random(in: 0...2))
                }
            } else if state == .retryableFailure {
                state = .actionRequired; status = .actionRequired; phase = .actionRequired
            }
            job.status = status
            job.lastError = error.localizedDescription
            // A rejected, deleted or expired job can never be polled again, and
            // keeping its ID forces every later attempt — including an
            // on-device one — back into Speechmatics to re-poll the dead job.
            // `requestID` keeps the reference, so a job that may have been paid
            // for stays visible after its ID stops being a route.
            let releasesJobID = SpeechmaticsTerminalJobRelease.releasesJobID(
                error, hasJobID: job.cloud?.providerJobID != nil)
            job.cloud = .init(state: state,
                              requestFingerprint: SpeechmaticsTerminalJobRelease.nextFingerprint(
                                job.cloud?.requestFingerprint ?? "pending-audio-hash",
                                releasingJobID: releasesJobID),
                              estimatedCostUSD: estimate, requestID: job.cloud?.providerJobID,
                              retryAfter: retryAfter, lastHTTPStatus: httpStatus,
                              lastErrorCode: nil, updatedAt: Date(), provider: .speechmatics,
                              phase: phase, providerJobID: releasesJobID ? nil : job.cloud?.providerJobID)
            job.cloud?.providerRegion = region.rawValue
            session.transcriptionJob = job
            session.transcriptStatus = .failed
            session.save(); notifyRecordingChanged()
            if status == .queued, let retryAfter {
                scheduleCloudRetry(sessionID: session.id, after: max(0, retryAfter.timeIntervalSinceNow))
            }
            _ = prior
            return nil
        } catch {
            return markJobFailed(session: session, message: TranscriptionErrorSanitizer.message(error))
        }
    }

    private static func persistSpeechmaticsJobID(sessionID: UUID, jobID: String) throws {
        guard var session = RecordingStore.allSessions().first(where: { $0.id == sessionID }),
              var job = session.transcriptionJob else {
            throw CocoaError(.fileNoSuchFile)
        }
        job.cloud?.provider = .speechmatics
        job.cloud?.providerJobID = jobID
        job.cloud?.requestID = jobID
        job.cloud?.state = .awaitingResponse
        job.cloud?.phase = .polling
        job.cloud?.updatedAt = Date()
        session.transcriptionJob = job
        try session.persist()
        notifyRecordingChanged()
    }

    private static func persistSpeechmaticsFingerprint(sessionID: UUID, fingerprint: String) throws {
        guard var session = RecordingStore.allSessions().first(where: { $0.id == sessionID }),
              var job = session.transcriptionJob, let checkpoint = job.cloud,
              checkpoint.provider == .speechmatics, checkpoint.providerJobID == nil else {
            throw CocoaError(.fileNoSuchFile)
        }
        job.cloud?.requestFingerprint = fingerprint
        job.cloud?.submissionFingerprintPersisted = true
        job.cloud?.updatedAt = Date()
        session.transcriptionJob = job
        try session.persist()
        notifyRecordingChanged()
    }

    private static func speechmaticsFingerprint(_ value: String) -> String? {
        value.hasPrefix("speechmatics|") ? value : nil
    }

    private static func scheduleCloudRetry(sessionID: UUID, after delay: TimeInterval) {
        scheduledCloudRetries[sessionID]?.cancel()
        scheduledCloudRetries[sessionID] = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(max(0, delay))) }
            catch { return }
            guard !Task.isCancelled else { return }
            scheduledCloudRetries[sessionID] = nil
            // An active recording defers this durable queue; the transition
            // back to idle wakes it again. Use the same serialized drain as launch.
            await resumeQueuedJobsWhenIdle()
        }
    }

    private static func availableTracks(for session: RecordingSession) -> [(track: String, url: URL)] {
        var tracks: [(String, URL)] = []
        if FileManager.default.fileExists(atPath: session.micURL.path) { tracks.append(("mic", session.micURL)) }
        if session.systemAudioFileName != nil, FileManager.default.fileExists(atPath: session.systemAudioURL.path) {
            tracks.append(("system", session.systemAudioURL))
        }
        return tracks
    }

    private static func markJobFailed(session initial: RecordingSession, message: String) -> (session: RecordingSession, transcript: Transcript)? {
        // The provider may already have saved a remote job ID while awaiting
        // network or disk I/O. Never overwrite it with the pre-upload snapshot.
        var session = RecordingStore.allSessions().first(where: { $0.id == initial.id }) ?? initial
        var job = session.transcriptionJob ?? .legacy(status: .failed)
        job.recordUnexpectedFailure(message)
        session.transcriptionJob = job
        session.transcriptStatus = .failed
        session.save(); notifyRecordingChanged()
        return nil
    }

    private static func updateVaultTranscriptStatus(session: RecordingSession, value: String) {
        guard let service = MeetingNoteService.make(), let notePath = session.notePath else { return }
        let pb = VaultPathBuilder(config: service.config)
        attemptVaultUpdate("transcript_status frontmatter") {
            try VaultWriter(vaultURL: service.vaultURL).updateFrontmatter(relativePath: notePath,
                key: "transcript_status", value: value, pathBuilder: pb)
        }
    }

    /// Preserve diarized turns from either cloud provider in Obsidian notes.
    /// Anonymous speaker IDs remain zero-based in storage and display from one.
    private static func transcriptBody(_ transcript: Transcript) -> String {
        if transcript.segments.contains(where: { $0.speaker != nil }) {
            return transcript.segments.map { segment in
                let label = segment.speaker.map { "**Speaker \($0 + 1):**" } ?? "**Speaker:**"
                return "\(label) \(segment.text)"
            }.joined(separator: "\n\n")
        }
        let hasSystem = transcript.segments.contains { $0.track == "system" }
        guard hasSystem else { return transcript.plainText.isEmpty ? "_(no speech recognized)_" : transcript.plainText }
        return transcript.segments.map { "\($0.track == "mic" ? "**You:**" : "**Other audio:**") \($0.text)" }
            .joined(separator: "\n\n")
    }

    private static func notifyRecordingChanged() {
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
    }

    private static func attemptVaultUpdate(_ label: String, _ body: () throws -> Void) {
        do { try body() } catch { Log.obsidian.error("\(label, privacy: .public) failed: \(error, privacy: .public)") }
    }
}

/// Serializes job + transcript checkpoints. Every completed chunk first lands in
/// transcript.json and session.json before recognition proceeds to the next one.
private actor TranscriptionCheckpointPersistence {
    private var session: RecordingSession
    private var transcript: Transcript

    init(session: RecordingSession, transcript: Transcript) {
        self.session = session
        self.transcript = transcript
    }

    func track(named name: String) -> TranscriptionTrackProgress? {
        session.transcriptionJob?.tracks.first { $0.track == name }
    }

    func segments(for track: String) -> [TranscriptSegment] { transcript.segments.filter { $0.track == track } }
    func completedChunks(for track: String) -> Set<Int> {
        session.transcriptionJob?.tracks.first { $0.track == track }?.completedChunkIndexes ?? []
    }

    func beginTrack(_ track: String, fileName: String) {
        mutateTrack(track, fileName: fileName) { value in
            value.status = .running
            value.lastError = nil
        }
        persist()
    }

    func configure(track: String, chunks: [(index: Int, offset: TimeInterval)]) {
        mutateTrack(track, fileName: "") { $0.configureChunks(chunks) }
        persist()
    }

    func checkpoint(track: String, checkpoint: LocalTranscriptionProvider.Checkpoint) {
        mutateTrack(track, fileName: "") { $0.markCompleted(checkpoint.chunkIndex) }
        transcript.segments.removeAll { $0.track == track }
        transcript.segments.append(contentsOf: checkpoint.segments)
        transcript.segments.sort { $0.start < $1.start }
        TranscriptStaging.save(transcript, for: session)
        persist()
    }

    func checkpoint(track: String, segments: [TranscriptSegment]) {
        mutateTrack(track, fileName: "") { value in
            value.chunks = [TranscriptionChunkProgress(index: 0, offset: 0, completed: true)]
        }
        transcript.segments.removeAll { $0.track == track }
        transcript.segments.append(contentsOf: segments)
        transcript.segments.sort { $0.start < $1.start }
        TranscriptStaging.save(transcript, for: session)
        persist()
    }

    func complete(track: String, locale: String, source: String) {
        mutateTrack(track, fileName: "") { $0.status = .completed }
        transcript.localeUsed = locale
        transcript.source = source
        persist()
    }

    func fail(track: String, message: String) {
        mutateTrack(track, fileName: "") {
            $0.status = .failed
            $0.lastError = message
        }
        persist()
    }

    func snapshot() -> (session: RecordingSession, transcript: Transcript) { (session, transcript) }

    private func mutateTrack(_ name: String, fileName: String, _ body: (inout TranscriptionTrackProgress) -> Void) {
        guard var job = session.transcriptionJob else { return }
        let index: Int
        if let existing = job.tracks.firstIndex(where: { $0.track == name }) { index = existing }
        else {
            job.tracks.append(TranscriptionTrackProgress(track: name, fileName: fileName, status: .queued,
                                                         chunks: [], lastError: nil))
            index = job.tracks.count - 1
        }
        body(&job.tracks[index])
        session.transcriptionJob = job
    }

    private func persist() {
        session.save()
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
    }
}
