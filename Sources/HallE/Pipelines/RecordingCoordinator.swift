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
    private static let durablePipeline = DurablePipelineCoordinator(rootDirectory: AppPaths.durablePipelineDir)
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

    /// One click records. Owner decision (2026-12-11): the "Record this
    /// meeting?" alert that asked for the audio source is gone; the default
    /// source is used and the reminder to tell everyone is shown beside the
    /// running recording. Microphone only is a separate, explicit menu item.
    static func startRecording(for event: UnifiedEvent, microphoneOnly: Bool = false) {
        guard !RecordingService.shared.isRecording else { return }
        startMeetingRecording(event, sourceKind: .calendarMeeting,
                              audioSource: microphoneOnly ? .microphoneOnly : MeetingAudioPresentation.defaultSource)
    }

    static func startAutomaticRecording(for event: UnifiedEvent) {
        guard AppPreferences.autoRecordCalendarMeetings,
              event.meetingURL != nil,
              RecordingService.shared.isRecording == false else { return }
        let captureMac = MeetingAudioPresentation.offersMacAudio && AppPreferences.includeMacAudioOnCalendarAutoRecord
        startMeetingRecording(event, sourceKind: .calendarMeeting, audioSource: captureMac ? .computer : nil)
    }

    /// Called after the explicit browser/call prompt. The prompt itself is the
    /// consent action, so do not show a second competing dialog here.
    static func startDetectedCall(for event: UnifiedEvent, identity: CallIdentity,
                                  localEvent: LocalCaptureEvent? = nil) {
        guard RecordingService.shared.isRecording == false else { return }
        let source = identity.provider.recordingSource
        let appAudio: MeetingAudioSource = MeetingAudioPresentation.offersMacAudio
            ? .application(identity.captureAppBundleID) : .microphoneOnly
        Task {
            await startCapturingThenAttachNote {
                let sessionID = await RecordingService.shared.startCall(for: event, notePath: nil, sourceKind: source, audioSource: appAudio) { session in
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
                if sessionID == nil { MeetingAudioPresentation.presentFailureIfNeeded(for: appAudio) }
                if let sessionID { RecordingService.shared.attachCall(sessionID: sessionID, identityKey: identity.key, localCaptureEventID: localEvent?.id) }
            } attachNote: {
                await attachNote(for: event, kind: localEvent == nil ? .meeting : .call)
            }
        }
    }

    private static func startMeetingRecording(_ event: UnifiedEvent, sourceKind: RecordingSourceKind,
                                              audioSource: MeetingAudioSource?) {
        Task {
            await startCapturingThenAttachNote {
                await RecordingService.shared.start(for: event, notePath: nil, sourceKind: sourceKind, audioSource: audioSource) { session in
                    Task { await transcribeAndMerge(session: session, event: event) }
                }
                MeetingAudioPresentation.presentFailureIfNeeded(for: audioSource)
            } attachNote: {
                await attachNote(for: event, kind: .meeting)
            }
        }
    }

    /// Record opens the microphone first and finds or creates the meeting note
    /// behind it. Note I/O reads a GRDB index, a candidate note and — on an
    /// index miss — walks the whole vault folder; on an iCloud-evicted vault
    /// that takes seconds, and the opening seconds of a meeting must not be
    /// spent waiting for it (M10).
    static func startCapturingThenAttachNote(startCapture: () async -> Void,
                                             attachNote: () async -> Void) async {
        await startCapture()
        await attachNote()
    }

    /// Finds or creates the meeting note for a capture that is already running
    /// and links it to the session. A capture that never started has no session
    /// to link, and both finish pipelines create the note themselves when the
    /// session reaches them without one, so losing this race costs nothing.
    private static func attachNote(for event: UnifiedEvent, kind: NoteKind) async {
        guard RecordingService.shared.isRecording,
              let sessionID = RecordingService.shared.currentSession?.id,
              let service = MeetingNoteService.make() else { return }
        // Off the main actor: the recording timer, the shared-lease watchdog
        // and the UI all run there, and this reads the vault index and walks
        // the vault folder on an index miss.
        let path = await Task.detached(priority: .userInitiated) { () -> String? in
            do {
                return try service.createOrFindMeetingNote(for: event, projectName: event.projectId,
                                                           kind: kind).vaultRelativePath
            } catch {
                Log.rec.error("note ensure failed: \(error, privacy: .public)")
                return nil
            }
        }.value
        if let path { RecordingService.shared.attachNote(sessionID: sessionID, notePath: path) }
    }

    // MARK: - Durable transcription

    /// Runs after a meeting recording stops, and also for a retry after relaunch.
    static func transcribeAndMerge(session incoming: RecordingSession, event: UnifiedEvent) async {
        defer { endHandoff(for: incoming) }
        // A deferred callback may arrive after explicit deletion. Never revive
        // it from an in-memory snapshot: checkpoint saves create directories.
        guard var session = RecordingStore.allSessions().first(where: { $0.id == incoming.id }) else { return }
        guard activeSessions.insert(incoming.id).inserted else { return }
        defer {
            activeSessions.remove(incoming.id)
            Task { await TranscriptionRetryNotification.postIfEligible(sessionID: incoming.id) }
        }
        session = await RecordingMixdownService.refreshPlaybackMix(for: session)
        ScreenRecordingArtifacts.refreshFolderArtifacts(session: session)
        // And the note, before the transcription rather than only after it: a
        // meeting whose transcription fails or is never requested keeps the
        // template's `"0"` and an empty block otherwise, which tells the
        // context pack and the assistant there is no video when there is.
        updateNoteScreenRecordings(session: session)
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
        // The folder has just been renamed around the clips. Their names did
        // not change, so the notice is still true — this re-renders it in the
        // new folder and keeps `screen-recordings.md` beside them (ADR 0011
        // D6). It runs with no vault configured, which is the point.
        ScreenRecordingArtifacts.refreshFolderArtifacts(session: session)

        if let service, let notePath {
            writeBaseTranscriptToVault(service: service, notePath: notePath, session: session, transcript: transcript)
        }
        await finalizePostTranscription(session: session, event: event, transcript: transcript,
                                          service: service, notePath: notePath,
                                          attendees: event.attendees.compactMap { $0.email })
    }

    /// Manual WhatsApp entry remains available; all provider calls now use the
    /// same persisted multi-track transcriber.
    static func startCallRecording() {
        guard RecordingService.shared.isRecording == false else { return }
        let consent = NSAlert()
        consent.messageText = PublicUICopy.text("Record this WhatsApp call?", "¿Grabar esta llamada de WhatsApp?")
        let audioSource: MeetingAudioSource = MeetingAudioPresentation.offersMacAudio
            ? .application("net.whatsapp.WhatsApp") : .microphoneOnly
        consent.informativeText = MeetingAudioPresentation.explanation(for: audioSource) + " "
            + PublicUICopy.text("Tell everyone before recording.", "Avisa a todos antes de grabar.")
        consent.addButton(withTitle: PublicUICopy.text("Record", "Grabar"))
        consent.addButton(withTitle: PublicUICopy.text("Cancel", "Cancelar"))
        guard consent.runModal() == .alertFirstButtonReturn else { return }
        let event = CallEvent.makeWhatsAppCall()
        Task {
            await RecordingService.shared.startCall(for: event, notePath: nil, sourceKind: .whatsAppCall, audioSource: audioSource) { session in
                Task { await finishCall(session: session, event: event) }
            }
            MeetingAudioPresentation.presentFailureIfNeeded(for: audioSource)
        }
    }

    static func finishCall(session incoming: RecordingSession, event: UnifiedEvent) async {
        defer { endHandoff(for: incoming) }
        guard var session = RecordingStore.allSessions().first(where: { $0.id == incoming.id }) else { return }
        guard activeSessions.insert(incoming.id).inserted else { return }
        defer {
            activeSessions.remove(incoming.id)
            Task { await TranscriptionRetryNotification.postIfEligible(sessionID: incoming.id) }
        }
        session = await RecordingMixdownService.refreshPlaybackMix(for: session)
        ScreenRecordingArtifacts.refreshFolderArtifacts(session: session)
        // A call's note is created after the transcript classifies it, so this
        // is usually a no-op — but a call that already has one must not keep a
        // `"0"` count through a failed transcription either (ADR 0011 D6).
        updateNoteScreenRecordings(session: session)
        guard let result = await transcribeTracks(session: session) else { return }
        session = result.session
        let transcript = result.transcript

        var classified = event
        classified.descriptionText = transcript.plainText
        let classifier = MeetingClassifier()
        var classification = classifier.classifyTranscript(text: transcript.plainText)
        let aiConfig = LLMProviderConfig.load()
        let transcriptAIConsent = aiConfig.useAI && aiConfig.allowsSensitiveTranscriptContent
        if session.transcriptionJob?.shouldProcessTranscriptTextWithAI != false && transcriptAIConsent {
            let provider = await LLMProviderFactory.makeAsync(config: aiConfig)
            if !(provider is DisabledLLMProvider), !classifier.isConfident(classification),
               let ai = await classifier.aiClassify(classified, provider: provider) {
                classification = ai
            }
        }
        let projectName = classification.requires_user_confirmation ? nil : classification.project
        classified.projectId = projectName
        classified.projectConfidence = classification.confidence

        guard let service = MeetingNoteService.make() else {
            session = await RecordingLibrary.fileByContent(session: session, event: classified,
                                                           transcript: transcript.plainText)
            notifyRecordingChanged()
            await finalizePostTranscription(session: session, event: classified, transcript: transcript,
                                              service: nil, notePath: nil, attendees: [])
            return
        }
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
            ScreenRecordingArtifacts.refreshFolderArtifacts(session: session)
            writeBaseTranscriptToVault(service: service, notePath: descriptor.vaultRelativePath,
                                       session: session, transcript: transcript,
                                       recordingPathLabel: "call recording_path frontmatter",
                                       transcriptLabel: "call transcript merge",
                                       statusLabel: "call transcript_status frontmatter",
                                       screenLabel: "call screen recordings block")
            await finalizePostTranscription(session: session, event: classified, transcript: transcript,
                                              service: service, notePath: descriptor.vaultRelativePath, attendees: [])
        } catch { Log.rec.error("call note creation failed: \(error, privacy: .public)") }
    }

    static func retry(session: RecordingSession) {
        requestTranscription(sessionID: session.id)
    }

    /// Re-renders every notice for one meeting after its clip set changed — a
    /// clip recorded, a clip deleted (ADR 0011 D6/D7). Reads the session back
    /// from the library so it works from a stale caller, and reconciles the
    /// clips against the folder, so a clip deleted by hand disappears from the
    /// artifacts too.
    ///
    /// Safe with no vault configured: the folder artifacts are written either
    /// way and only the note is skipped.
    static func screenClipsChanged(sessionID: UUID) {
        guard let session = RecordingStore.activeAccountSessions().first(where: { $0.id == sessionID }) else { return }
        ScreenRecordingArtifacts.refreshFolderArtifacts(session: session)
        if updateNoteScreenRecordings(session: session) { reindexVault() }
        notifyRecordingChanged()
    }

    /// The context pack and the assistant read `VaultDocument` rows, not the
    /// note file, and nothing reindexes on its own — so a note whose block
    /// changed is only half-written until this runs.
    private static func reindexVault() {
        Task { await VaultIndex.shared.reindex() }
    }

    /// The meeting note's block and front-matter count, for a session whose
    /// note already exists. Silent with no vault configured and before a note
    /// has been created, which are both normal (ADR 0011 D6).
    /// Returns whether a note was written to, so the caller can reindex.
    @discardableResult
    private static func updateNoteScreenRecordings(
        session: RecordingSession, in recordingsRoot: URL = AppPaths.recordingsDir) -> Bool {
        guard let service = MeetingNoteService.make(), let notePath = session.notePath else { return false }
        attemptVaultUpdate("screen recordings block") {
            try service.updateScreenRecordings(
                notePath: notePath,
                clips: ScreenRecordingArtifacts.clips(for: session, in: recordingsRoot))
        }
        return true
    }

    // MARK: - Keeping the notice true between pipeline runs (ADR 0011 D6)

    private static var screenClipObservers: [NSObjectProtocol] = []
    private static var screenClipReconcilePending = false

    /// The live caller `screenClipsChanged` was written for. A clip is started,
    /// finished or deleted in files this slice does not own — the capture
    /// centre and the per-clip delete button — and both already announce
    /// themselves on these two notifications. Listening is what makes the
    /// notice true for a clip added or removed outside a transcription run,
    /// without another slice's file having to call in.
    ///
    /// Install once, at launch; idempotent, so a second call does nothing.
    static func observeScreenClipChanges() {
        guard screenClipObservers.isEmpty else { return }
        let names: [Notification.Name] = [.halleRecordingChanged, .halleScreenRecordingChanged]
        screenClipObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { scheduleScreenClipReconcile() }
            }
        }
        scheduleScreenClipReconcile()
    }

    /// Both notifications arrive in bursts, and a pass that writes something
    /// posts one itself, so the work is coalesced into a single late pass. The
    /// pass is a no-op when nothing is stale, which is what stops it recurring.
    private static func scheduleScreenClipReconcile() {
        guard !screenClipReconcilePending else { return }
        screenClipReconcilePending = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            screenClipReconcilePending = false
            reconcileScreenRecordingArtifacts(
                excluding: RecordingService.shared.currentSession?.id, sessions: RecordingStore.activeAccountSessions())
        }
    }

    /// Re-renders the notice for every meeting whose folder no longer agrees
    /// with it. Writes nothing when nothing changed, so it is safe to run on
    /// any notification.
    ///
    /// It deliberately posts **no** `.halleRecordingChanged` of its own. It
    /// observes that notification, and it renders a clip's *size* — which grows
    /// while a clip is being written — so a post here would be a feedback edge
    /// that re-ran the pass for as long as a file kept growing. Nothing it
    /// writes is on screen: the sidecar, `transcript.json`'s notice key and the
    /// note's block are all read by an AI, not by the library view.
    ///
    /// `live` is the meeting being recorded right now. It is skipped: it owns
    /// its own `session.json`, and a clip of it is still being written, so its
    /// size — and with it the notice — is not final. The pipeline renders it at
    /// Stop. It is a parameter rather than a read of `RecordingService.shared`
    /// so that a test never has to build the recorder.
    @discardableResult
    static func reconcileScreenRecordingArtifacts(
        in recordingsRoot: URL = AppPaths.recordingsDir,
        excluding live: UUID? = nil, sessions: [RecordingSession]? = nil) -> [UUID] {
        var changed: [UUID] = []
        var touchedNote = false
        for session in sessions ?? RecordingStore.sessions(in: recordingsRoot) {
            guard session.id != live else { continue }
            // A session mid-pipeline is being written by that pipeline, which
            // renders the notice itself. Reloading and re-saving its
            // `transcript.json` from here could put back a checkpoint older
            // than the one it is writing.
            guard !isProcessing(sessionID: session.id) else { continue }
            guard screenRecordingArtifactsAreStale(session: session, in: recordingsRoot) else { continue }
            ScreenRecordingArtifacts.refreshFolderArtifacts(session: session, in: recordingsRoot)
            if updateNoteScreenRecordings(session: session, in: recordingsRoot) { touchedNote = true }
            changed.append(session.id)
        }
        if touchedNote { reindexVault() }
        return changed
    }

    /// Whether `screen-recordings.md` still says what the folder's clips say.
    ///
    /// The sidecar is the cheap oracle: it is rewritten whenever the clip set
    /// changes, it lives beside the clips, and a meeting that has neither a
    /// recorded clip nor a sidecar — nearly every meeting in a library — costs
    /// one already-decoded field and one failed file open to rule out.
    static func screenRecordingArtifactsAreStale(
        session: RecordingSession, in recordingsRoot: URL = AppPaths.recordingsDir) -> Bool {
        let folder = session.folderURL(in: recordingsRoot)
        let sidecar = folder.appendingPathComponent(ScreenRecordingArtifacts.sidecarFileName)
        let existing = try? String(contentsOf: sidecar, encoding: .utf8)
        if (session.screenClips ?? []).isEmpty, existing == nil { return false }
        let clips = ScreenRecordingArtifacts.clips(for: session, in: recordingsRoot)
        let desired = ScreenRecordingNotice.block(for: clips).map { $0 + "\n" }
        return existing != desired
    }

    /// Linking an old library only grants local access. An explicit transcription action
    /// can later resume the selected recording through the ordinary provider and spend checks.
    private static func approveTranscription(_ session: RecordingSession) -> Bool {
        guard let owner = AccountAgendaModel.shared.partition else { return DebugFixtures.bypassSignIn }
        if session.captureOwnerPartition == owner { return true }
        do {
            try LegacyLibraryAdoption.allowTranscription(session, database: .shared, partition: owner)
            return true
        } catch { return false }
    }

    static func retryAll() {
        let sessions = RecordingStore.activeAccountSessions().filter {
            !isProcessing(sessionID: $0.id)
                && ($0.transcriptionJob ?? .legacy(status: $0.transcriptStatus)).status == .retryableFailed
        }
        for session in sessions where approveTranscription(session) { _ = RecordingStore.queueRetry(slug: session.slug) }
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
        guard let session = RecordingStore.activeAccountSessions().first(where: { $0.id == sessionID }),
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
        guard var latest = RecordingStore.activeAccountSessions().first(where: { $0.id == sessionID }),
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
        guard approveTranscription(latest) else { throw AccountAgendaError.session }
        try latest.persist()
        notifyRecordingChanged()
        return providerStatus
    }

    /// Starts a new provider submission only after an explicit user decision
    /// made after checking the provider job list. The prior transcript remains
    /// untouched until a replacement validates and is promoted.
    static func authorizeNewSpeechmaticsAttempt(sessionID: UUID, userConfirmedPossibleDuplicateCharge: Bool) throws {
        guard var session = RecordingStore.activeAccountSessions().first(where: { $0.id == sessionID }),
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
        guard approveTranscription(session) else { throw AccountAgendaError.session }
        try session.persist()
        notifyRecordingChanged()
    }

    static func recoverDeepgramOnDevice(sessionID: UUID) throws {
        guard !isProcessing(sessionID: sessionID),
              var session = RecordingStore.activeAccountSessions().first(where: { $0.id == sessionID }),
              session.isFinished, session.hasPlayableAudio, var job = session.transcriptionJob,
              job.startLocalRecovery() else { return }
        session.transcriptionJob = job
        session.transcriptStatus = .pending
        guard approveTranscription(session) else { throw AccountAgendaError.session }
        try session.persist()
        notifyRecordingChanged()
        Task { await resumeQueuedJobsWhenIdle() }
    }

    static func requestTranscription(sessionID: UUID, confirmedRetranscription: Bool = false,
                                     notificationLocalLanguage: String? = nil) {
        // Reload instead of trusting a row or confirmation dialog's snapshot.
        guard var session = RecordingStore.activeAccountSessions().first(where: { $0.id == sessionID }) else { return }
        let action = MeetingTranscriptionAction.forSession(session, isProcessing: isProcessing(sessionID: sessionID))
        guard manualTranscriptionRequests.begin(sessionID, action: action,
                                                confirmedRetranscription: confirmedRetranscription) else { return }
        let job = session.transcriptionJob ?? .legacy(status: session.transcriptStatus)
        guard approveTranscription(session) else { manualTranscriptionRequests.finish(sessionID); return }
        if session.transcriptionJob != nil {
            session.transcriptionJob?.notificationLocalRetryLanguage = notificationLocalLanguage
            do { try session.persist() }
            catch { manualTranscriptionRequests.finish(sessionID); return }
        }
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

    /// Expedites any offline-paused cloud upload jobs whose `retryAfter` backoff
    /// is still in the future so recordings captured while offline upload as soon
    /// as connectivity returns (GAP-M3).
    static func resumeAfterNetworkRestored(in root: URL = AppPaths.recordingsDir) async {
        var expedited = false
        for var session in RecordingStore.activeAccountSessions(forTranscription: true) {
            guard !session.isTextOnly, var job = session.transcriptionJob,
                  shouldExpediteAfterNetworkRestored(job) else { continue }
            job.cloud?.retryAfter = nil
            job.cloud?.updatedAt = Date()
            session.transcriptionJob = job
            session.save(in: root)
            expedited = true
        }
        if expedited { notifyRecordingChanged() }
        await resumeQueuedJobsWhenIdle()
    }

    /// A connectivity change can expedite offline work, but never a provider's
    /// rate limit or other server backoff.
    static func shouldExpediteAfterNetworkRestored(_ job: TranscriptionJob, now: Date = Date()) -> Bool {
        job.status == .queued && job.cloud?.provider == .halleAccount &&
            job.cloud?.state == .retryableFailure && job.cloud?.lastErrorCode == "network_offline" &&
            (job.cloud?.retryAfter.map { $0 > now } ?? false)
    }

    static func resumeQueuedJobsWhenIdle() async {
        // The one entry of this pipeline that the launch path reaches and that
        // no slice but this one owns, so the screen-recording observer is
        // installed from here. It is idempotent and returns immediately once
        // installed; the guards below must not stand in front of it.
        observeScreenClipChanges()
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
            let sessions = RecordingStore.queuedSessions(from: RecordingStore.activeAccountSessions(forTranscription: true)).filter {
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
            Log.rec.info("transcription recovery starting \(session.id.uuidString, privacy: .public)")
            await resume(session)
        }
    }

    private static func resume(_ session: RecordingSession) async {
        guard RecordingService.shared.canProcessQueuedTranscriptions,
              !activeSessions.contains(session.id), !heldForStopAnswer.contains(session.id),
              let session = RecordingStore.activeAccountSessions(forTranscription: true).first(where: { $0.id == session.id }),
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
        let preference: TranscriptionEnginePreference = job.notificationLocalRetryLanguage == nil ? AppPreferences.transcriptionEngine : .sfSpeech
        let availability = await cloudAvailability()
        let resolved: SolvedTranscriptionEngine
        if let language = job.notificationLocalRetryLanguage {
            resolved = .sfSpeech(language: language)
        } else if job.interruptedDeepgramUpload != nil {
            resolved = .sfSpeech(language: languagePreference.sfSpeechCode)
        } else {
            resolved = TranscriptionEngineResolver.resolve(preference: preference, language: languagePreference,
                availability: availability, checkpoint: job.cloud)
        }

        // A returned Speechmatics job ID is a durable remote checkpoint. Resume
        // it regardless of a later global engine change; creating a different
        // provider request here could double-charge the same recording.
        if job.cloud?.provider == .speechmatics, job.cloud?.providerJobID != nil {
            return await transcribeSpeechmatics(session: session, prior: prior)
        }

        return await runResolvedEngine(
            resolved,
            session: session,
            prior: prior,
            tracks: tracks,
            savedTranscript: savedTranscript,
            preference: preference,
            languagePreference: languagePreference,
            availability: availability
        )
    }

    private static func runResolvedEngine(
        _ resolved: SolvedTranscriptionEngine,
        session: RecordingSession,
        prior: Transcript,
        tracks: [(track: String, url: URL)],
        savedTranscript: Transcript?,
        preference: TranscriptionEnginePreference,
        languagePreference: TranscriptionLanguagePreference,
        availability: CloudFallbackPolicy.Availability
    ) async -> (session: RecordingSession, transcript: Transcript)? {
        switch resolved {
        case .accountCloud:
            return await transcribeWithAccountCloud(
                session: session,
                prior: prior,
                tracks: tracks,
                savedTranscript: savedTranscript,
                preference: preference,
                languagePreference: languagePreference,
                availability: availability
            )
        case .elevenlabs:
            return await transcribeElevenLabs(session: session, prior: prior, language: languagePreference)
        case .deepgram:
            return await transcribeDeepgram(session: session, prior: prior, preference: preference)
        case .speechmatics:
            return await transcribeSpeechmatics(session: session, prior: prior)
        case .sfSpeech(let language):
            return await transcribeLocally(
                session: session,
                prior: prior,
                tracks: tracks,
                savedTranscript: savedTranscript,
                language: language
            )
        }
    }

    /// `recordingsRoot` is a seam only: production always passes the real
    /// library, and tests point the whole run at a temporary root.
    static func transcribeLocally(
        session initial: RecordingSession,
        prior: Transcript,
        tracks: [(track: String, url: URL)],
        savedTranscript: Transcript?,
        language: String,
        recordingsRoot: URL = AppPaths.recordingsDir
    ) async -> (session: RecordingSession, transcript: Transcript)? {
        var session = initial
        session.transcriptionJob?.lastLocalLanguage = language
        // Notification eligibility requires evidence of the route actually used.
        try? session.persist(in: recordingsRoot)
        let persistence = TranscriptionCheckpointPersistence(
            session: session, transcript: prior, recordingsRoot: recordingsRoot)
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
                let result = try await LocalTranscriptionProvider().transcribe(
                    fileURL: input.url, sessionID: session.id, track: input.track,
                    existingSegments: existing, completedChunkIndexes: completed,
                    language: language, timelineOffset: session.timelineOffset(for: input.track),
                    onPrepared: { chunks in
                        await persistence.configure(track: input.track, chunks: chunks)
                    },
                    onCheckpoint: { checkpoint in
                        await persistence.checkpoint(track: input.track, checkpoint: checkpoint)
                    })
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
            // A cloud checkpoint that was refused before any transcription began
            // describes work that never started, and the transcript now comes
            // from this Mac. Leaving it behind would read as an outstanding
            // account-cloud job and hold the audio back from pruning.
            if let cloud = snapshot.session.transcriptionJob?.cloud,
               cloud.provider == .halleAccount, cloud.providerJobID == nil,
               CloudFallbackPolicy.isPreTranscriptionErrorCode(cloud.lastErrorCode) {
                snapshot.session.transcriptionJob?.cloud = nil
            }
            snapshot.session.transcriptStatus = .completed
            snapshot.session.localeUsed = locale
            snapshot.transcript.localeUsed = locale
            snapshot.transcript.status = .completed
            snapshot.transcript.segments.sort { $0.start < $1.start }
            // Promote last. A failure here leaves the previous transcript
            // active on disk, so the job must not be recorded as completed.
            do { try TranscriptStaging.promote(snapshot.transcript, for: snapshot.session, in: recordingsRoot) }
            catch {
                return markJobFailed(session: snapshot.session,
                                     message: TranscriptionErrorSanitizer.message(error),
                                     in: recordingsRoot)
            }
            snapshot.session.save(in: recordingsRoot)
            // Standalone local transcription: prune audio only after transcript.json
            // is durably written, validated non-empty, and fsynced.
            snapshot.session = RecordingAudioPruner.pruneAfterConfirmedTranscription(
                session: snapshot.session, syncConfirmed: true, recordingsRoot: recordingsRoot)
            notifyRecordingChanged()
            NotificationCenter.default.post(name: .halleTranscriptFinalized, object: nil)
            return (snapshot.session, snapshot.transcript)
        }
        let message = snapshot.session.transcriptionJob?.tracks.compactMap(\.lastError).first
            ?? "Imba-Context could not transcribe the available audio."
        return markJobFailed(session: snapshot.session, message: message, in: recordingsRoot)
    }

    /// Refusing the upload is the safe half of the choice: a paid transcript
    /// covering one side of a call, merged into the note as if it covered the
    /// meeting, is worse than no transcript and a Retry that rebuilds the mix.
    /// The on-device engine is unaffected — it reads each track separately.
    nonisolated static var incompleteMixMessage: String {
        PublicUICopy.text(
            "Imba-Context could not combine the microphone and the other audio into one file, so a cloud transcript would cover your side of the call only. The recording is safe; retry to rebuild the mix.",
            "Imba-Context no pudo combinar el micrófono y el otro audio en un solo archivo, así que una transcripción en la nube cubriría solo tu lado de la llamada. La grabación está a salvo; reintenta para rehacer la mezcla.")
    }

    /// Not private: the audio import resolves the same engine before queueing
    /// anything, so it can ask before a paid provider is used.
    ///
    /// Async because it asks the Keychain which providers are configured. The
    /// questions are presence-only and run on the Keychain queue, so neither a
    /// macOS authorization dialog nor a slow keychain can stall the main actor
    /// — a freeze here used to stop the app answering even a Quit event.
    static func cloudAvailability() async -> CloudFallbackPolicy.Availability {
        let accountModel = AccountAgendaModel.shared
        let accountCloudAvailable: Bool = {
            guard let account = accountModel.account, !account.expired else { return false }
            let serverSupportsCloud = accountModel.features.audioStorage || accountModel.features.directCloudTranscription
            return serverSupportsCloud && AppPreferences.allowAccountCloudTranscription
        }()
        let elevenLabsConfigured = await KeychainStore.existsAsync(
            account: KeychainStore.elevenLabsTranscriptionAccount, cached: false)
        let deepgramConfigured = await DeepgramTranscriptionProvider.hasCredentials()
        // Keep the region short-circuit: without a supported region the
        // Speechmatics account is not consulted at all, exactly as before.
        var speechmaticsConfigured = false
        if AppPreferences.speechmaticsRegion?.isSupported == true {
            speechmaticsConfigured = await KeychainStore.existsAsync(
                account: KeychainStore.speechmaticsTranscriptionAccount, cached: false)
        }
        return .init(accountCloudAvailable: accountCloudAvailable,
                     elevenLabsConfigured: elevenLabsConfigured,
                     elevenLabsConsented: AppPreferences.allowElevenLabsAudioTranscription,
                     deepgramConfigured: deepgramConfigured,
                     deepgramConsented: AppPreferences.allowCloudAudioTranscription,
                     speechmaticsConfigured: speechmaticsConfigured,
                     speechmaticsConsented: AppPreferences.allowSpeechmaticsAudioTranscription)
    }

    struct AccountCloudExecutionContext {
        let account: AccountConnection
        let partition: String
        let api: AccountAPI
        let features: AccountFeatures
        let existingMeetings: [AccountMeeting]
        let project: AccountProject?
        let language: TranscriptionLanguagePreference
        let enqueuePendingDelivery: (TranscriptDeliveryKey) -> Void
        let triggerBackgroundSync: () -> Void
    }

    private enum AccountCloudAttemptOutcome {
        case completed(session: RecordingSession, transcript: Transcript)
        case deferred
    }

    /// Uploads a finished Mac recording to the signed-in Imba-Context account service
    /// for zero-click automatic cloud transcription, polls until ready, promotes
    /// `transcript.json` durably into the Mac library, and confirms delivery
    /// (`POST .../delivered`) when `features.audioDelivery` is advertised (M22).
    private static func transcribeWithAccountCloud(
        session initial: RecordingSession,
        prior: Transcript,
        tracks: [(track: String, url: URL)],
        savedTranscript: Transcript?,
        preference: TranscriptionEnginePreference,
        languagePreference: TranscriptionLanguagePreference,
        availability: CloudFallbackPolicy.Availability
    ) async -> (session: RecordingSession, transcript: Transcript)? {
        await transcribeAccountCloudWithFallback(
            session: initial,
            prior: prior,
            preference: preference,
            languagePreference: languagePreference,
            availability: availability,
            recordingsRoot: AppPaths.recordingsDir,
            accountContext: liveAccountCloudContext(for: initial, language: languagePreference),
            runFallback: { nextEngine, latestSession, priorTranscript in
                await runResolvedEngine(
                    nextEngine,
                    session: latestSession,
                    prior: priorTranscript,
                    tracks: tracks,
                    savedTranscript: savedTranscript,
                    preference: preference,
                    languagePreference: languagePreference,
                    availability: availability
                )
            }
        )
    }

    private static func liveAccountCloudContext(
        for session: RecordingSession,
        language: TranscriptionLanguagePreference
    ) -> AccountCloudExecutionContext? {
        let model = AccountAgendaModel.shared
        guard let account = model.account, !account.expired,
              let partition = model.partition else {
            return nil
        }
        let api = model.api(account.origin)
        let project: AccountProject? = {
            guard let event = session.eventSnapshot else { return nil }
            let projects = AliasStore.shared.projects
            return AccountProject.confirmedCopy(
                for: event,
                decisions: AppState.shared.projectDecisions,
                projects: projects,
                account: account,
                existing: model.cache.visible.compactMap(\.project),
                map: model.projectSyncState.pairs
            )
        }()
        return AccountCloudExecutionContext(
            account: account,
            partition: partition,
            api: api,
            features: model.features,
            existingMeetings: model.cache.meetings,
            project: project,
            language: language,
            enqueuePendingDelivery: { model.enqueuePendingDelivery($0) },
            triggerBackgroundSync: {
                Task { await model.run(background: true) { try await model.synchronize() } }
            }
        )
    }

    static func transcribeAccountCloudWithFallback(
        session initial: RecordingSession,
        prior: Transcript,
        preference: TranscriptionEnginePreference,
        languagePreference: TranscriptionLanguagePreference,
        availability: CloudFallbackPolicy.Availability,
        recordingsRoot: URL = AppPaths.recordingsDir,
        accountContext: AccountCloudExecutionContext?,
        pollMaxAttempts: Int = 12,
        runFallback: (SolvedTranscriptionEngine, RecordingSession, Transcript) async -> (session: RecordingSession, transcript: Transcript)?
    ) async -> (session: RecordingSession, transcript: Transcript)? {
        var session = initial
        var job = session.transcriptionJob ?? .legacy(status: session.transcriptStatus)

        do {
            guard let context = accountContext else {
                throw AccountCloudTranscriptionError.sessionUnavailable
            }
            guard !session.mixedAudioIsIncomplete(in: recordingsRoot) else {
                throw AccountCloudTranscriptionError.incompleteMix
            }
            let outcome = try await performAccountCloudAttempt(
                session: &session,
                job: &job,
                context: context,
                recordingsRoot: recordingsRoot,
                pollMaxAttempts: pollMaxAttempts
            )
            switch outcome {
            case .completed(let updated, let transcript):
                return (updated, transcript)
            case .deferred:
                return nil
            }
        } catch {
            let latestSession = RecordingStore.sessions(in: recordingsRoot).first(where: { $0.id == session.id }) ?? session
            let latestCheckpoint = latestSession.transcriptionJob?.cloud ?? job.cloud
            if let nextEngine = CloudFallbackPolicy.fallback(
                preference: preference,
                failedEngine: .accountCloud,
                error: error,
                availability: availability,
                checkpoint: latestCheckpoint,
                language: languagePreference,
                isUserInitiatedImport: latestSession.importedAudio != nil
            ) {
                // Persist the definite rejection before handing the recording
                // over, so a later resume remembers that the account cloud
                // refused this audio instead of routing straight back to it.
                let handoff = persistAccountCloudRejection(
                    error, session: latestSession, job: job,
                    checkpoint: latestCheckpoint, in: recordingsRoot
                )
                return await runFallback(nextEngine, handoff, prior)
            }
            if let accountError = error as? AccountCloudTranscriptionError {
                return markJobFailed(session: latestSession, message: accountError.localizedDescription, in: recordingsRoot)
            }
            if let agendaError = error as? AccountAgendaError {
                if case .response(let http, let code) = agendaError, http == 429 || http >= 500 {
                    // The monthly beta cap cannot clear inside a ≤120 s backoff,
                    // and an uncapped ladder never gives up. Both stop here, on
                    // the same attempt cap the BYO providers use.
                    guard code != "beta_monthly_quota_exceeded", job.attemptCount < 5 else {
                        let message = code == "beta_monthly_quota_exceeded"
                            ? PublicUICopy.text(
                                "Your Imba-Context account has used this month’s included cloud transcription. Transcribe on this Mac in Settings → Transcription, or try again next month.",
                                "Tu cuenta de Imba-Context ya usó la transcripción en la nube incluida de este mes. Transcribe en este Mac en Ajustes → Transcripción, o inténtalo el mes que viene.")
                            : agendaError.localizedDescription
                        return markJobFailed(session: latestSession, message: message, in: recordingsRoot)
                    }
                    let delay: TimeInterval = min(120, pow(2.0, Double(max(0, job.attemptCount - 1))) * 10)
                    let retryAt = Date().addingTimeInterval(delay)
                    job.status = .queued
                    job.lastError = agendaError.localizedDescription
                    job.cloud = CloudTranscriptionJob(
                        state: .retryableFailure,
                        requestFingerprint: latestCheckpoint?.requestFingerprint ?? "halle-account|\(session.id.uuidString.lowercased())",
                        estimatedCostUSD: 0,
                        requestID: latestCheckpoint?.requestID,
                        retryAfter: retryAt,
                        lastHTTPStatus: http,
                        lastErrorCode: nil,
                        updatedAt: Date(),
                        provider: .halleAccount,
                        phase: .actionRequired,
                        providerJobID: latestCheckpoint?.providerJobID
                    )
                    var updated = latestSession
                    updated.transcriptionJob = job
                    updated.transcriptStatus = .pending
                    updated.save(in: recordingsRoot)
                    notifyRecordingChanged()
                    scheduleCloudRetry(sessionID: updated.id, after: delay)
                    _ = prior
                    return nil
                }
                return markJobFailed(session: latestSession, message: agendaError.localizedDescription, in: recordingsRoot)
            }
            if AccountCloudTranscriptionService.isTransientNetworkError(error) {
                // GAP-M3: Offline / transient network failure — keep audio untouched
                // and stay `.queued` with backoff so connectivity return uploads it.
                let delay: TimeInterval = min(120, pow(2.0, Double(max(0, job.attemptCount - 1))) * 10)
                let retryAt = Date().addingTimeInterval(delay)
                job.status = .queued
                job.lastError = PublicUICopy.text(
                    "Offline — your recording is saved safely and will upload automatically when connected.",
                    "Sin conexión — tu grabación está a salvo y se subirá automáticamente cuando vuelvas a conectarte.")
                job.cloud = CloudTranscriptionJob(
                    state: .retryableFailure,
                    requestFingerprint: latestCheckpoint?.requestFingerprint ?? "halle-account|\(session.id.uuidString.lowercased())",
                    estimatedCostUSD: 0,
                    requestID: latestCheckpoint?.requestID,
                    retryAfter: retryAt,
                    lastHTTPStatus: nil,
                    lastErrorCode: "network_offline",
                    updatedAt: Date(),
                    provider: .halleAccount,
                    phase: .actionRequired,
                    providerJobID: latestCheckpoint?.providerJobID
                )
                var updated = latestSession
                updated.transcriptionJob = job
                updated.transcriptStatus = .pending
                updated.save(in: recordingsRoot)
                notifyRecordingChanged()
                scheduleCloudRetry(sessionID: updated.id, after: delay)
                _ = prior
                return nil
            }
            return markJobFailed(session: latestSession, message: TranscriptionErrorSanitizer.message(error), in: recordingsRoot)
        }
    }

    /// The code a later resume must remember so `TranscriptionEngineResolver`
    /// does not route a recording back to the account cloud that has already
    /// refused it. Only definite rejections stick; a transient failure (a lapsed
    /// session, missing audio) must not be written as a permanent diversion.
    private static func accountCloudRejectionCode(for error: Error) -> String? {
        if let accountError = error as? AccountCloudTranscriptionError {
            switch accountError {
            case .noAllowedProvider: return "no_allowed_provider"
            case .accountTranscriptionUnavailable: return "account_transcription_unavailable"
            case .directAudioTooLarge: return "direct_audio_too_large"
            case .audioTooLarge: return "audio_too_large"
            case .sessionUnavailable, .missingAudio, .incompleteMix, .manifestConflict: return nil
            }
        }
        if case AccountAgendaError.response(let status, let code) = error {
            if status == 400 || status == 403, code == "provider_not_allowed" { return "provider_not_allowed" }
            if status == 429, code == "beta_monthly_quota_exceeded" { return code }
        }
        return nil
    }

    /// Writes that rejection onto the session before the fallback engine runs.
    /// The checkpoint stays `provider: .halleAccount` with no provider job ID,
    /// so `hasStartedAccountCloudJob` remains false and nothing reads it as an
    /// upload that may already be in flight.
    private static func persistAccountCloudRejection(
        _ error: Error,
        session: RecordingSession,
        job: TranscriptionJob,
        checkpoint: CloudTranscriptionJob?,
        in recordingsRoot: URL
    ) -> RecordingSession {
        guard let code = accountCloudRejectionCode(for: error) else { return session }
        var updated = session
        var handoffJob = updated.transcriptionJob ?? job
        handoffJob.cloud = CloudTranscriptionJob(
            state: .actionRequired,
            requestFingerprint: checkpoint?.requestFingerprint ?? "halle-account|\(session.id.uuidString.lowercased())",
            estimatedCostUSD: 0,
            requestID: checkpoint?.requestID,
            retryAfter: nil,
            lastHTTPStatus: checkpoint?.lastHTTPStatus,
            lastErrorCode: code,
            updatedAt: Date(),
            provider: .halleAccount,
            phase: nil,
            providerJobID: nil
        )
        updated.transcriptionJob = handoffJob
        updated.save(in: recordingsRoot)
        return updated
    }

    private static func performAccountCloudAttempt(
        session: inout RecordingSession,
        job: inout TranscriptionJob,
        context: AccountCloudExecutionContext,
        recordingsRoot: URL,
        pollMaxAttempts: Int
    ) async throws -> AccountCloudAttemptOutcome {
        if !context.features.audioStorage && context.features.directCloudTranscription {
            let replacement = try await AccountCloudTranscriptionService.transcribeDirect(
                session: session,
                account: context.account,
                api: context.api,
                language: context.language,
                recordingsRoot: recordingsRoot
            )
            try TranscriptStaging.promote(replacement, for: session, in: recordingsRoot)
            job.status = .completed
            job.completedAt = Date()
            job.lastError = nil
            job.cloud = CloudTranscriptionJob(
                state: .completed,
                requestFingerprint: replacement.providerMetadata?.audioSHA256 ?? "direct",
                estimatedCostUSD: 0,
                requestID: replacement.providerMetadata?.requestID,
                retryAfter: nil,
                lastHTTPStatus: 200,
                lastErrorCode: nil,
                updatedAt: Date(),
                provider: .halleAccount,
                phase: .completed
            )
            session.transcriptionJob = job
            session.transcriptStatus = .completed
            session.localeUsed = replacement.localeUsed
            try session.persist(in: recordingsRoot)
            try AccountCloudTranscriptionService.fsyncDurableLibrary(session: session, in: recordingsRoot)
            notifyRecordingChanged()
            NotificationCenter.default.post(name: .halleTranscriptFinalized, object: nil)
            context.triggerBackgroundSync()
            return .completed(session: session, transcript: replacement)
        }

        let uploaded = try await AccountCloudTranscriptionService.uploadAndStart(
            session: session,
            account: context.account,
            api: context.api,
            existingMeetings: context.existingMeetings,
            project: context.project,
            recordingsRoot: recordingsRoot,
            requeueEnabled: context.features.recordingRequeue
        )

        // Persist the account link and idempotent checkpoint immediately so
        // relaunch or background sync can deliver the transcript even if the
        // Mac sleeps before cloud transcription finishes.
        session.accountImport = AccountImportSource(
            accountPartition: context.partition,
            meetingID: uploaded.meetingId,
            recordingID: uploaded.recordingId,
            provider: uploaded.provider,
            audioSHA256: uploaded.audioSha256,
            importedAt: session.accountImport?.importedAt ?? Date()
        )
        job.cloud = CloudTranscriptionJob(
            state: .awaitingResponse,
            requestFingerprint: "halle-account|\(uploaded.meetingId)|\(uploaded.recordingId)",
            estimatedCostUSD: 0,
            requestID: uploaded.meetingId,
            retryAfter: nil,
            lastHTTPStatus: 200,
            lastErrorCode: nil,
            updatedAt: Date(),
            provider: .halleAccount,
            phase: .polling,
            providerJobID: uploaded.recordingId,
            providerRegion: uploaded.region
        )
        session.transcriptionJob = job
        try session.persist(in: recordingsRoot)
        notifyRecordingChanged()

        let outcome: AccountCloudPollOutcome
        if uploaded.status == "completed",
           let inline = uploaded.inlineTranscript,
           !inline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            outcome = .completed(text: inline, provider: uploaded.provider, transcriptBytes: inline.utf8.count)
        } else {
            outcome = try await AccountCloudTranscriptionService.pollUntilCompleted(
                meetingId: uploaded.meetingId,
                recordingId: uploaded.recordingId,
                account: context.account,
                api: context.api,
                maxAttempts: pollMaxAttempts
            )
        }

        switch outcome {
        case .completed(let text, let providerName, _):
            let resolvedProvider = providerName ?? uploaded.provider
            let segments = AccountTranscriptLibrary.segments(text, provider: resolvedProvider)
            let replacement = Transcript(
                sessionID: session.id,
                localeUsed: session.localeUsed ?? "und",
                segments: segments,
                status: .completed,
                source: "account-service/\(resolvedProvider)"
            )
            try TranscriptStaging.promote(replacement, for: session, in: recordingsRoot)
            job.status = .completed
            job.completedAt = Date()
            job.lastError = nil
            job.cloud?.state = .completed
            job.cloud?.phase = .completed
            job.cloud?.updatedAt = Date()
            session.transcriptionJob = job
            session.transcriptStatus = .completed
            session.accountImport?.provider = resolvedProvider
            try session.persist(in: recordingsRoot)
            try AccountCloudTranscriptionService.fsyncDurableLibrary(session: session, in: recordingsRoot)
            // M22: confirm durable local library delivery when the server advertises audioDelivery.
            let deliveredAt = await AccountCloudTranscriptionService.confirmDeliveryIfSupported(
                meetingId: uploaded.meetingId,
                recordingId: uploaded.recordingId,
                account: context.account,
                api: context.api,
                audioDeliveryEnabled: context.features.audioDelivery
            )
            let syncConfirmed = !context.features.audioDelivery || deliveredAt != nil
            if syncConfirmed {
                session = RecordingAudioPruner.pruneAfterConfirmedTranscription(
                    session: session, syncConfirmed: true, recordingsRoot: recordingsRoot)
            } else {
                // Defer audio cleanup until POST .../delivered succeeds on next sync.
                context.enqueuePendingDelivery(
                    TranscriptDeliveryKey(meetingId: uploaded.meetingId, recordingId: uploaded.recordingId)
                )
            }
            notifyRecordingChanged()
            NotificationCenter.default.post(name: .halleTranscriptFinalized, object: nil)
            context.triggerBackgroundSync()
            return .completed(session: session, transcript: replacement)

        case .inProgress:
            let retryAt = Date().addingTimeInterval(15)
            job.status = .queued
            job.lastError = nil
            job.cloud?.state = .awaitingResponse
            job.cloud?.phase = .polling
            job.cloud?.retryAfter = retryAt
            job.cloud?.updatedAt = Date()
            session.transcriptionJob = job
            session.transcriptStatus = .inProgress
            session.save(in: recordingsRoot)
            notifyRecordingChanged()
            scheduleCloudRetry(sessionID: session.id, after: 15)
            return .deferred

        case .needsAttention(let status, let detail):
            job.status = .actionRequired
            job.lastError = AccountCloudTranscriptionService.attentionMessage(status: status, detail: detail)
            job.cloud?.state = .actionRequired
            job.cloud?.phase = .actionRequired
            job.cloud?.lastErrorCode = detail
            job.cloud?.updatedAt = Date()
            session.transcriptionJob = job
            session.transcriptStatus = .failed
            session.save(in: recordingsRoot)
            notifyRecordingChanged()
            return .deferred
        }
    }

    private static func transcribeElevenLabs(session initial: RecordingSession,
                                             prior: Transcript,
                                             language: TranscriptionLanguagePreference) async -> (session: RecordingSession, transcript: Transcript)? {
        var session = initial
        let audioURL = session.playbackURL
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            return markJobFailed(session: session, message: "No mixed recording audio is available for ElevenLabs.")
        }
        guard !session.mixedAudioIsIncomplete else {
            return markJobFailed(session: session, message: incompleteMixMessage)
        }
        let assetDuration = (try? await AVURLAsset(url: audioURL).load(.duration)).map(CMTimeGetSeconds) ?? 0
        let duration = assetDuration.isFinite && assetDuration > 0
            ? assetDuration : max(0, (session.endedAt ?? Date()).timeIntervalSince(session.startedAt))
        let estimate = ElevenLabsConfiguration.estimatedCostUSD(duration: duration)
        var job = session.transcriptionJob ?? .legacy(status: session.transcriptStatus)
        let legacyCacheLanguage = job.cloud?.provider == .elevenlabs
            ? ElevenLabsConfiguration.legacyCacheLanguage(from: job.cloud?.requestFingerprint) : nil
        job.cloud = .init(state: AppPreferences.allowElevenLabsAudioTranscription ? .queued : .consentBlocked,
                          requestFingerprint: "pending-audio-hash", estimatedCostUSD: estimate,
                          requestID: nil, retryAfter: nil, lastHTTPStatus: nil, lastErrorCode: nil,
                          updatedAt: Date(), provider: .elevenlabs)
        session.transcriptionJob = job
        do {
            try session.persist()
            notifyRecordingChanged()
            let config = ElevenLabsConfiguration(languageCode: ElevenLabsConfiguration.languageCode(for: language))
            let provider = ElevenLabsTranscriptionProvider(
                configuration: config,
                rawResponseDirectory: session.folderURL,
                duration: duration,
                responseCache: AppPaths.elevenLabsResponseCacheDir,
                legacyCacheLanguageCode: legacyCacheLanguage,
                beforeUpload: { [id = session.id] fingerprint in
                    try await persistElevenLabsSubmission(sessionID: id, fingerprint: fingerprint)
                }
            )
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
                              updatedAt: Date(), provider: .elevenlabs)
            session.transcriptionJob = job
            session.transcriptStatus = .completed
            session.localeUsed = replacement.localeUsed
            try TranscriptStaging.promote(replacement, for: session)
            try session.persist()
            session = RecordingAudioPruner.pruneAfterConfirmedTranscription(
                session: session, syncConfirmed: true)
            notifyRecordingChanged()
            NotificationCenter.default.post(name: .halleTranscriptFinalized, object: nil)
            return (session, replacement)
        } catch let error as ElevenLabsError {
            if let checkpoint = RecordingStore.allSessions().first(where: { $0.id == session.id })?.transcriptionJob?.cloud {
                job.cloud = checkpoint
            }
            var state: CloudTranscriptionState = .retryableFailure
            var status: TranscriptionJobStatus = .retryableFailed
            var retryAfter: Date?
            var httpStatus: Int?
            var code: String?
            switch error {
            case .consentRequired:
                state = .consentBlocked; status = .consentBlocked
            case .missingAPIKey:
                state = .actionRequired; status = .actionRequired; code = "missing_api_key"
            case .spendLimitExceeded:
                state = .actionRequired; status = .actionRequired
            case .actionRequired(let http, let providerCode):
                state = .actionRequired; status = .actionRequired; httpStatus = http; code = providerCode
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
                job.automaticRetriesExhausted = true
            }
            job.status = status
            job.lastError = message
            job.cloud = .init(state: state, requestFingerprint: job.cloud?.requestFingerprint ?? "pending-audio-hash",
                              estimatedCostUSD: estimate, requestID: nil, retryAfter: retryAfter,
                              lastHTTPStatus: httpStatus, lastErrorCode: code, updatedAt: Date(), provider: .elevenlabs)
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
        job.cloud = .init(state: AppPreferences.allowCloudAudioTranscription ? .queued : .consentBlocked,
                          requestFingerprint: "pending-audio-hash", estimatedCostUSD: estimate,
                          requestID: nil, retryAfter: nil, lastHTTPStatus: nil, lastErrorCode: nil,
                          updatedAt: Date(), provider: .deepgram)
        session.transcriptionJob = job
        do {
            try session.persist()
            notifyRecordingChanged()
            let provider = DeepgramTranscriptionProvider(configuration: .init(),
                                                         rawResponseDirectory: session.folderURL,
                                                         duration: duration,
                                                         responseCache: AppPaths.deepgramResponseCacheDir,
                                                         beforeUpload: { [id = session.id] fingerprint in
                try await persistDeepgramSubmission(sessionID: id, fingerprint: fingerprint)
            })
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
            try TranscriptStaging.promote(replacement, for: session)
            try session.persist()
            session = RecordingAudioPruner.pruneAfterConfirmedTranscription(
                session: session, syncConfirmed: true)
            notifyRecordingChanged()
            NotificationCenter.default.post(name: .halleTranscriptFinalized, object: nil)
            await DeepgramCreditMonitor.noteCredentialUsed(replacement.providerMetadata?.credential)
            return (session, replacement)
        } catch let error as DeepgramError {
            // A paid attempt may already have persisted its real fingerprint before the error.
            if let checkpoint = RecordingStore.allSessions().first(where: { $0.id == session.id })?.transcriptionJob?.cloud {
                job.cloud = checkpoint
            }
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
                job.automaticRetriesExhausted = true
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
            if await CloudFallbackPolicy.fallback(preference: preference, failedEngine: .deepgram,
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
            try TranscriptStaging.promote(replacement, for: session)
            try session.persist()
            session = RecordingAudioPruner.pruneAfterConfirmedTranscription(
                session: session, syncConfirmed: true)
            notifyRecordingChanged()
            NotificationCenter.default.post(name: .halleTranscriptFinalized, object: nil)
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
                job.automaticRetriesExhausted = true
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

    static func persistElevenLabsSubmission(sessionID: UUID, fingerprint: String,
                                            in root: URL = AppPaths.recordingsDir) throws {
        guard var session = RecordingStore.sessions(in: root).first(where: { $0.id == sessionID }),
              var job = session.transcriptionJob, job.status == .running,
              job.cloud?.provider == .elevenlabs, job.cloud?.state == .queued else {
            throw CocoaError(.fileWriteUnknown)
        }
        job.cloud?.state = .uploading
        job.cloud?.requestFingerprint = fingerprint
        job.cloud?.updatedAt = Date()
        session.transcriptionJob = job
        try session.persist(in: root)
    }

    static func persistDeepgramSubmission(sessionID: UUID, fingerprint: String,
                                          in root: URL = AppPaths.recordingsDir) throws {
        guard var session = RecordingStore.sessions(in: root).first(where: { $0.id == sessionID }),
              var job = session.transcriptionJob, job.status == .running,
              job.cloud?.provider == .deepgram, job.cloud?.state == .queued else {
            throw CocoaError(.fileWriteUnknown)
        }
        job.cloud?.state = .uploading
        job.cloud?.requestFingerprint = fingerprint
        job.cloud?.updatedAt = Date()
        session.transcriptionJob = job
        try session.persist(in: root)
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

    private static func markJobFailed(
        session initial: RecordingSession,
        message: String,
        in recordingsRoot: URL = AppPaths.recordingsDir
    ) -> (session: RecordingSession, transcript: Transcript)? {
        // The provider may already have saved a remote job ID while awaiting
        // network or disk I/O. Never overwrite it with the pre-upload snapshot.
        var session = RecordingStore.sessions(in: recordingsRoot).first(where: { $0.id == initial.id }) ?? initial
        var job = session.transcriptionJob ?? .legacy(status: .failed)
        job.recordUnexpectedFailure(message)
        session.transcriptionJob = job
        session.transcriptStatus = .failed
        session.save(in: recordingsRoot); notifyRecordingChanged()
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
                let label = segment.displaySpeakerNumber.map { "**Speaker \($0):**" } ?? "**Speaker:**"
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

    private static func materializeMarkdown(for session: RecordingSession) {
        let photos = AccountAgendaModel.shared.shareTarget(for: session).flatMap { target in
            AccountAgendaModel.shared.cache.meetings.first(where: { $0.id == target.meetingId })?.attachedPhotos
        } ?? []
        _ = TranscriptMarkdownMaterializer.materialize(session: session, photos: photos)
    }

    private static func writeBaseTranscriptToVault(
        service: MeetingNoteService,
        notePath: String,
        session: RecordingSession,
        transcript: Transcript,
        recordingPathLabel: String = "recording_path frontmatter",
        transcriptLabel: String = "transcript merge",
        statusLabel: String = "transcript_status frontmatter",
        screenLabel: String = "screen recordings block"
    ) {
        let pb = VaultPathBuilder(config: service.config)
        let writer = VaultWriter(vaultURL: service.vaultURL)
        attemptVaultUpdate(recordingPathLabel) {
            try writer.updateFrontmatter(relativePath: notePath, key: "recording_path",
                                          value: session.folderURL.path, pathBuilder: pb)
        }
        attemptVaultUpdate(transcriptLabel) {
            try writer.mergeSection(relativePath: notePath, section: "transcript",
                                    newContent: transcriptBody(transcript),
                                    headingAnchor: "Transcript", mode: .replace, pathBuilder: pb)
        }
        attemptVaultUpdate(statusLabel) {
            try writer.updateFrontmatter(relativePath: notePath, key: "transcript_status",
                                          value: "completed", pathBuilder: pb)
        }
        attemptVaultUpdate(screenLabel) {
            try service.updateScreenRecordings(notePath: notePath,
                                               clips: ScreenRecordingArtifacts.clips(for: session))
        }
    }

    static func finalizePostTranscription(
        session: RecordingSession,
        event: UnifiedEvent,
        transcript: Transcript,
        service: MeetingNoteService?,
        notePath: String?,
        attendees: [String],
        pipeline: DurablePipelineCoordinator? = nil,
        recordingsRoot: URL = AppPaths.recordingsDir,
        transcriptsRoot: URL = AppPaths.transcriptsDir,
        vaultMirror: TranscriptMarkdownMaterializer.VaultMirror = .connected,
        aiConfig: LLMProviderConfig = .load(),
        reindexVault: (@Sendable () async -> Void)? = nil
    ) async {
        let context = MeetingContext(title: event.title, project: event.projectId,
                                     date: HalleDate.day(event.startTs), attendees: attendees)
        if ImbaDurablePipelineFlag.isEnabled() {
            await runDurablePostTranscription(
                session: session,
                transcriptText: transcript.plainText,
                context: context,
                pipeline: pipeline ?? durablePipeline,
                recordingsRoot: recordingsRoot,
                transcriptsRoot: transcriptsRoot,
                vaultMirror: vaultMirror,
                aiConfig: aiConfig,
                reindexVault: reindexVault
            )
            return
        }

        materializeMarkdown(for: session)
        if session.transcriptionJob?.shouldProcessTranscriptTextWithAI != false {
            await TranscriptPostProcessor(service: service, notePath: notePath, context: context, session: session)
                .enrich(transcript: transcript.plainText)
            materializeMarkdown(for: session)
        }
        if service != nil {
            await VaultIndex.shared.reindex()
        }
    }

    // MARK: - HAL-13 Durable Capture Pipeline Integration

    static func durableCheckpoint(
        for sessionID: UUID,
        pipeline: DurablePipelineCoordinator? = nil
    ) async -> DurablePipelineCheckpoint? {
        await (pipeline ?? durablePipeline).loadCheckpoint(sessionId: sessionID)
    }

    static func captureFinalized(
        for session: RecordingSession,
        in recordingsRoot: URL = AppPaths.recordingsDir
    ) -> CaptureFinalized {
        var audioTracks: [MediaTrackRef] = []
        let micURL = session.micURL(in: recordingsRoot)
        if FileManager.default.fileExists(atPath: micURL.path) {
            audioTracks.append(MediaTrackRef(
                trackId: "mic",
                kind: "microphone",
                relativePath: session.micFileName,
                startOffsetSeconds: session.timelineOffset(for: "mic"),
                durationSeconds: max(0, (session.endedAt ?? Date()).timeIntervalSince(session.micStartedAt ?? session.startedAt)),
                sha256: nil
            ))
        }
        if let systemName = session.systemAudioFileName {
            let sysURL = session.systemAudioURL(in: recordingsRoot)
            if FileManager.default.fileExists(atPath: sysURL.path) {
                audioTracks.append(MediaTrackRef(
                    trackId: "system",
                    kind: "system_audio",
                    relativePath: systemName,
                    startOffsetSeconds: session.timelineOffset(for: "system"),
                    durationSeconds: max(0, (session.endedAt ?? Date()).timeIntervalSince(session.systemAudioStartedAt ?? session.startedAt)),
                    sha256: nil
                ))
            }
        }
        if audioTracks.isEmpty, session.transcriptStatus == .completed || session.hasPlayableAudio {
            audioTracks.append(MediaTrackRef(
                trackId: "playback",
                kind: "playback",
                relativePath: session.playbackFileName ?? session.micFileName,
                startOffsetSeconds: 0,
                durationSeconds: max(0, (session.endedAt ?? Date()).timeIntervalSince(session.startedAt)),
                sha256: nil
            ))
        }

        let folder = session.folderURL(in: recordingsRoot)
        let screenClips = ScreenRecordingArtifacts.clips(for: session, in: recordingsRoot).map { clip in
            let clipURL = folder.appendingPathComponent(clip.fileName)
            let exists = FileManager.default.fileExists(atPath: clipURL.path)
            return ScreenClipRef(
                clipId: clip.id,
                relativePath: (exists && clip.isFinalized) ? clip.fileName : nil,
                startOffsetSeconds: clip.startOffsetSeconds,
                durationSeconds: clip.durationSeconds,
                status: (exists && clip.isFinalized) ? "finalized" : "failed"
            )
        }
        return CaptureFinalized(
            sessionId: session.id,
            deviceId: Host.current().localizedName ?? "mac",
            audioTracks: audioTracks,
            screenClips: screenClips
        )
    }

    static func draftMarkdown(
        for session: RecordingSession,
        in recordingsRoot: URL = AppPaths.recordingsDir
    ) -> String? {
        let photos = AccountAgendaModel.shared.shareTarget(for: session).flatMap { target in
            AccountAgendaModel.shared.cache.meetings.first(where: { $0.id == target.meetingId })?.attachedPhotos
        } ?? []
        guard let document = TranscriptShareBuilder.document(
            for: session,
            in: recordingsRoot,
            photos: photos
        ) else {
            return nil
        }
        let markdown = TranscriptShareFormatter.markdown(
            document,
            locale: AppLanguageStore.shared.locale,
            timeZone: .current
        )
        return markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : markdown
    }

    private static func makeDurableSynthesizeStep(
        session: RecordingSession,
        context: MeetingContext,
        recordingsRoot: URL,
        aiConfig: LLMProviderConfig = .load(),
        onAISynthesis: (@Sendable (Bool) -> Void)? = nil,
        synthesizeInsights: (@Sendable (String) async throws -> Void)?
    ) -> @Sendable (String) async throws -> String {
        { text in
            if session.transcriptionJob?.shouldProcessTranscriptTextWithAI != false {
                if let synthesizeInsights {
                    try await synthesizeInsights(text)
                    onAISynthesis?(true)
                } else {
                    let processor = TranscriptPostProcessor(
                        service: nil, notePath: nil, context: context,
                        session: session, recordingsRoot: recordingsRoot
                    )
                    let insights = try await processor.extractAndSaveInsights(transcript: text, config: aiConfig)
                    onAISynthesis?(insights != nil)
                }
            } else {
                onAISynthesis?(false)
            }
            let latest = RecordingStore.sessions(in: recordingsRoot).first(where: { $0.id == session.id }) ?? session
            return await MainActor.run {
                draftMarkdown(for: latest, in: recordingsRoot) ?? "# \(latest.eventTitle)\n\n\(text)"
            }
        }
    }

    @discardableResult
    static func runDurablePostTranscription(
        session: RecordingSession,
        transcriptText: String,
        context: MeetingContext,
        pipeline: DurablePipelineCoordinator? = nil,
        recordingsRoot: URL = AppPaths.recordingsDir,
        transcriptsRoot: URL = AppPaths.transcriptsDir,
        vaultMirror: TranscriptMarkdownMaterializer.VaultMirror = .connected,
        aiConfig: LLMProviderConfig = .load(),
        reindexVault: (@Sendable () async -> Void)? = nil,
        synthesizeInsights: (@Sendable (String) async throws -> Void)? = nil
    ) async -> DurablePipelineCheckpoint? {
        let targetPipeline = pipeline ?? durablePipeline
        let capture = captureFinalized(for: session, in: recordingsRoot)
        final class SynthesisTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ next: Bool) { lock.withLock { value = next } }
            func get() -> Bool { lock.withLock { value } }
        }
        let tracker = SynthesisTracker()
        let synthesize = makeDurableSynthesizeStep(
            session: session,
            context: context,
            recordingsRoot: recordingsRoot,
            aiConfig: aiConfig,
            onAISynthesis: { tracker.set($0) },
            synthesizeInsights: synthesizeInsights
        )
        do {
            _ = try await targetPipeline.recordCaptureFinalized(capture)
            let checkpoint = try await targetPipeline.runUntilReview(
                sessionId: session.id,
                transcribe: { _ in transcriptText },
                synthesize: synthesize
            )
            // A genuinely AI-off session has no summary to review, so skipping the
            // review card is the whole point: materialize and index immediately
            // instead of leaving it blocked in .draft. `useAI == true` with no
            // insights is a different case — the provider is unconfigured, or raw
            // transcripts may not reach it (`allowsSensitiveTranscriptContent`) —
            // and those users keep the review card rather than silently publishing.
            let hasInsights = MeetingInsightsStore.load(session, in: recordingsRoot) != nil
            if checkpoint.stage == .draft, !aiConfig.useAI, !tracker.get(), !hasInsights {
                return try await approveAndFinalizeDurablePipeline(
                    sessionID: session.id,
                    editedMarkdown: checkpoint.draftMarkdown,
                    pipeline: targetPipeline,
                    recordingsRoot: recordingsRoot,
                    transcriptsRoot: transcriptsRoot,
                    vaultMirror: vaultMirror,
                    reindexVault: reindexVault
                )
            }
            notifyRecordingChanged()
            return checkpoint
        } catch {
            Log.ai.error("durable pipeline paused for \(session.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            notifyRecordingChanged()
            return await targetPipeline.loadCheckpoint(sessionId: session.id)
        }
    }

    static func retryDurablePipelineSynthesis(
        sessionID: UUID,
        pipeline: DurablePipelineCoordinator? = nil,
        recordingsRoot: URL = AppPaths.recordingsDir,
        synthesizeInsights: (@Sendable (String) async throws -> Void)? = nil
    ) async throws -> DurablePipelineCheckpoint {
        let targetPipeline = pipeline ?? durablePipeline
        guard let session = RecordingStore.sessions(in: recordingsRoot).first(where: { $0.id == sessionID }) else {
            throw DurablePipelineError.emptyAudioTracks
        }
        let event = session.eventSnapshot ?? recoveryEvent(for: session)
        let context = MeetingContext(
            title: event.title,
            project: event.projectId,
            date: HalleDate.day(event.startTs),
            attendees: event.attendees.compactMap { $0.email }
        )
        let synthesize = makeDurableSynthesizeStep(
            session: session,
            context: context,
            recordingsRoot: recordingsRoot,
            synthesizeInsights: synthesizeInsights
        )
        let checkpoint = try await targetPipeline.runUntilReview(
            sessionId: sessionID,
            transcribe: { _ in TranscriptStore.load(session, in: recordingsRoot)?.plainText ?? "" },
            synthesize: synthesize
        )
        notifyRecordingChanged()
        return checkpoint
    }

    @discardableResult
    static func approveAndFinalizeDurablePipeline(
        sessionID: UUID,
        editedMarkdown: String? = nil,
        pipeline: DurablePipelineCoordinator? = nil,
        recordingsRoot: URL = AppPaths.recordingsDir,
        transcriptsRoot: URL = AppPaths.transcriptsDir,
        vaultMirror: TranscriptMarkdownMaterializer.VaultMirror = .connected,
        reindexVault: (@Sendable () async -> Void)? = nil
    ) async throws -> DurablePipelineCheckpoint {
        let targetPipeline = pipeline ?? durablePipeline
        guard let session = RecordingStore.sessions(in: recordingsRoot).first(where: { $0.id == sessionID }) else {
            throw DurablePipelineError.emptyAudioTracks
        }
        let current = await targetPipeline.loadCheckpoint(sessionId: sessionID)
        var reviewMarkdown = editedMarkdown
        if (reviewMarkdown ?? current?.draftMarkdown ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           current?.stage == .mdPending {
            reviewMarkdown = draftMarkdown(for: session, in: recordingsRoot)
                ?? current?.transcriptText.map { "# \(session.eventTitle)\n\n\($0)" }
        }
        _ = try await targetPipeline.approveReview(sessionId: sessionID, editedMarkdown: reviewMarkdown)

        let vaultRoot: URL? = switch vaultMirror {
        case .connected: TranscriptMarkdownMaterializer.connectedVaultTranscriptsRoot()
        case .none: nil
        case .custom(let url): url
        }
        let noteService = MeetingNoteService.make()
        let event = session.eventSnapshot ?? recoveryEvent(for: session)
        let context = MeetingContext(
            title: event.title, project: event.projectId,
            date: HalleDate.day(event.startTs), attendees: []
        )
        let insights = MeetingInsightsStore.load(session, in: recordingsRoot)

        let final = try await targetPipeline.finalizeMarkdownAndIndex(
            sessionId: sessionID,
            writeMarkdown: { _, markdown in
                guard let written = TranscriptMarkdownMaterializer.writeReviewedMarkdown(
                    markdown,
                    for: session,
                    transcriptsRoot: transcriptsRoot,
                    vaultTranscriptsRoot: vaultRoot
                ) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                if let noteService, let notePath = session.notePath, let insights {
                    TranscriptPostProcessor(
                        service: noteService, notePath: notePath, context: context,
                        session: session, recordingsRoot: recordingsRoot
                    ).mergeInsights(insights, service: noteService, notePath: notePath)
                }
                return written
            },
            updateIndex: { _, _ in
                if let reindexVault {
                    await reindexVault()
                } else {
                    await VaultIndex.shared.reindex()
                }
            }
        )
        notifyRecordingChanged()
        return final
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
    private let recordingsRoot: URL

    init(session: RecordingSession, transcript: Transcript,
         recordingsRoot: URL = AppPaths.recordingsDir) {
        self.session = session
        self.transcript = transcript
        self.recordingsRoot = recordingsRoot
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
        TranscriptStaging.save(transcript, for: session, in: recordingsRoot)
        persist()
    }

    func checkpoint(track: String, segments: [TranscriptSegment]) {
        mutateTrack(track, fileName: "") { value in
            value.chunks = [TranscriptionChunkProgress(index: 0, offset: 0, completed: true)]
        }
        transcript.segments.removeAll { $0.track == track }
        transcript.segments.append(contentsOf: segments)
        transcript.segments.sort { $0.start < $1.start }
        TranscriptStaging.save(transcript, for: session, in: recordingsRoot)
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
        session.save(in: recordingsRoot)
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
    }
}
