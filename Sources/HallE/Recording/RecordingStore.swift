import Foundation

/// Reads recording sessions from disk (there's no DB table for them) so the UI
/// can show a per-meeting transcript button keyed by the event's dedupKey.
///
/// Recordings are kept indefinitely. Nothing in Imba-Context expires, rotates, or
/// prunes them: the only removal path is `RecordingDeletionService`, driven by
/// an explicit user action. Anything added here that deletes audio on the
/// app's own initiative breaks that guarantee.
enum RecordingStore {
    enum DeletionError: LocalizedError {
        case invalidRecordingFolder

        var errorDescription: String? {
            "Imba-Context refused to delete a folder outside its recordings directory."
        }
    }

    static func allSessions() -> [RecordingSession] {
        sessions(in: AppPaths.recordingsDir)
    }

    static func accountSessions(in root: URL, partition: String, database: AppDatabase, forTranscription: Bool = false) throws -> [RecordingSession] {
        let sessions = sessions(in: root)
        return try database.dbQueue.read { try LegacyLibraryAdoption($0).visible(sessions, to: partition, forTranscription: forTranscription) }
    }

    @MainActor static func activeAccountSessions(forTranscription: Bool = false) -> [RecordingSession] {
        guard let partition = AccountAgendaModel.shared.partition else { return DebugFixtures.bypassSignIn ? allSessions() : [] }
        return (try? accountSessions(in: AppPaths.recordingsDir, partition: partition, database: .shared, forTranscription: forTranscription)) ?? []
    }

    /// Recordings sit one level deep, inside their thematic project folder.
    /// The root is still read directly so recordings from the flat layout — or
    /// from a migration that was interrupted halfway — stay visible instead of
    /// silently disappearing from the UI.
    static func sessions(in root: URL) -> [RecordingSession] {
        directories(in: root).flatMap { entry -> [RecordingSession] in
            if let session = session(inFolder: entry, root: root) { return [session] }
            return directories(in: entry).compactMap { session(inFolder: $0, root: root) }
        }
    }

    private static func directories(in url: URL) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        return contents.filter {
            guard let flags = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return flags.isDirectory == true && flags.isSymbolicLink != true && !$0.lastPathComponent.hasPrefix(".receiving-")
        }
    }

    private static func session(inFolder folder: URL, root: URL) -> RecordingSession? {
        let manifest = folder.appendingPathComponent("session.json")
        guard (try? manifest.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
              let data = try? Data(contentsOf: manifest) else { return nil }
        guard var session = try? JSONDecoder().decode(RecordingSession.self, from: data) else { return nil }
        // The folder the session was found in wins over the one it remembers.
        // Once they diverge — the user moved it in Finder, or a refile moved
        // the files and then failed to save — every derived URL points at
        // nothing: playback, Reveal, transcript lookup, re-transcription, and
        // a Delete that would report success and leave the audio behind (M8).
        //
        // A session written before the per-project layout remembers no folder
        // at all and is read from the root under its slug. One still sitting
        // flat at the root keeps its empty `folderPath`, so
        // `migrateFlatLayoutOnce` goes on seeing it; one that has been moved
        // into a project folder is already filed and is corrected like any
        // other.
        if let actual = relativePath(of: folder, under: root), (session.folderPath ?? session.slug) != actual,
           session.folderPath != nil || actual.contains("/") {
            session.folderPath = actual
        }
        return session
    }

    /// `folder` expressed relative to `root`, or nil when it is not under it.
    private static func relativePath(of folder: URL, under root: URL) -> String? {
        let rootParts = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let folderParts = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard folderParts.count > rootParts.count,
              Array(folderParts.prefix(rootParts.count)) == rootParts else { return nil }
        return folderParts.dropFirst(rootParts.count).joined(separator: "/")
    }

    struct EventIndex {
        let latest: [String: RecordingSession]
        let withSnapshot: [String: RecordingSession]
        let finishedWithSnapshot: [String: RecordingSession]

        init(_ sessions: [RecordingSession] = []) {
            latest = Self.latestByEvent(sessions)
            let verified = sessions.filter { session in
                guard let event = session.eventSnapshot, event.dedupKey == session.eventDedupKey else { return false }
                return event.status == "cancelled" || event.isAllDay || event.endTs > event.startTs
            }
            withSnapshot = Self.latestByEvent(verified)
            // A cancellation or all-day change supersedes an older timed snapshot.
            finishedWithSnapshot = Self.latestByEvent(verified.filter {
                $0.isFinished || $0.eventSnapshot?.status == "cancelled" || $0.eventSnapshot?.isAllDay == true
            })
        }

        private static func latestByEvent(_ sessions: [RecordingSession]) -> [String: RecordingSession] {
            var latest: [String: RecordingSession] = [:]
            for session in sessions {
                let key = session.eventDedupKey
                if let current = latest[key], current.startedAt >= session.startedAt { continue }
                latest[key] = session
            }
            return latest
        }
    }

    static func allSessions(for eventDedupKey: String) -> [RecordingSession] {
        allSessions().filter { $0.eventDedupKey == eventDedupKey }
            .sorted { $0.startedAt > $1.startedAt }
    }

    static func transcriptText(for session: RecordingSession) -> String? {
        TranscriptStore.load(session)?.plainText
    }

    /// Deletes exactly one recording folder. Now that recordings are nested a
    /// level deeper, the old "parent must be the root" guard would have to be
    /// relaxed — so the check is instead that the target sits one or two levels
    /// under the root *and* holds a `session.json`. Without the second half, a
    /// bad relative path could take out a whole project folder.
    static func deleteSessionFolder(relativePath: String, recordingsDirectory: URL) throws {
        let root = recordingsDirectory.standardizedFileURL.resolvingSymlinksInPath()
        var candidate = root
        for part in relativePath.split(separator: "/") { candidate.appendPathComponent(String(part)) }
        let target = candidate.standardizedFileURL.resolvingSymlinksInPath()

        let rootParts = root.pathComponents
        let targetParts = target.pathComponents
        let depth = targetParts.count - rootParts.count
        guard depth == 1 || depth == 2, Array(targetParts.prefix(rootParts.count)) == rootParts else {
            throw DeletionError.invalidRecordingFolder
        }
        guard FileManager.default.fileExists(atPath: target.path) else { return }
        guard FileManager.default.fileExists(
            atPath: target.appendingPathComponent("session.json").path) else {
            throw DeletionError.invalidRecordingFolder
        }
        try FileManager.default.removeItem(at: target)
    }

    /// Called once at launch: an in-flight transcription cannot still own the
    /// Speech request after Imba-Context quits. Queue it for resume, retaining all
    /// completed chunk checkpoints rather than turning it into a generic error.
    static func reconcileStaleTranscripts(in root: URL = AppPaths.recordingsDir) {
        for var session in sessions(in: root) {
            // Nothing local ever transcribed a text-only session, so there is
            // no stale job of ours behind it to repair.
            guard !session.isTextOnly else { continue }
            var job = session.transcriptionJob ?? .legacy(status: session.transcriptStatus)
            guard job.status == .running || session.transcriptStatus == .inProgress else { continue }
            if job.cloud?.provider == .speechmatics,
               job.cloud?.phase == .submitting,
               job.cloud?.providerJobID == nil {
                if job.cloud?.speechmaticsSubmissionMayHaveBeenSent == false {
                    // The coordinator persists `false` before entering the
                    // provider and flips it only after persisting the exact
                    // fingerprint immediately before createJob's POST. Thus
                    // this marker proves the process stopped pre-upload.
                    //
                    // The checkpoint has to be cleared with the job. Left at
                    // `.uploading`/`.submitting` it still reads as an upload
                    // with an unknown outcome, so the queue pass that runs
                    // moments later turns this proven-safe interruption into
                    // `ambiguousBilling` — where the plain Transcribe button is
                    // disabled and both recovery buttons refuse a fingerprint
                    // that was never persisted. The provider and its region are
                    // kept: they are routing, not evidence of a submission.
                    job.cloud?.state = .queued
                    job.cloud?.phase = nil
                    job.cloud?.updatedAt = Date()
                    job.status = .queued
                    job.startedAt = nil
                    job.lastError = nil
                    for index in job.tracks.indices where job.tracks[index].status == .running {
                        job.tracks[index].status = .queued
                    }
                    session.transcriptionJob = job
                    session.transcriptStatus = .pending
                    session.save(in: root)
                    Log.rec.info("queued pre-upload Speechmatics interruption: \(session.id.uuidString, privacy: .public)")
                    continue
                }
                job.status = .ambiguousBilling
                job.lastError = "Speechmatics may have accepted the audio before Imba-Context quit, but no job ID was saved. The audio will not be uploaded again automatically."
                job.cloud?.state = .ambiguousBilling
                job.cloud?.phase = .ambiguousSubmission
                job.cloud?.updatedAt = Date()
                session.transcriptionJob = job
                session.transcriptStatus = .failed
                session.save(in: root)
                Log.rec.error("speechmatics submission became ambiguous after interruption: \(session.id.uuidString, privacy: .public)")
                continue
            }
            if let cloud = job.cloud, cloud.provider != .speechmatics, CloudFallbackPolicy.requiresReview(cloud) {
                // Older builds wrote the same placeholder both before and after sending audio.
                // Without a provider receipt, either an interrupted upload or a lost response can be billable.
                job.status = .ambiguousBilling
                job.lastError = PublicUICopy.text(
                    "Deepgram may already have processed this upload. Check your provider activity or transcribe on this Mac.",
                    "Es posible que Deepgram ya haya procesado este envío. Revisa la actividad del proveedor o transcribe en este Mac.")
                session.transcriptionJob = job
                session.transcriptStatus = .failed
                session.save(in: root)
                continue
            }
            job.status = .queued
            job.startedAt = nil
            job.lastError = nil
            for index in job.tracks.indices where job.tracks[index].status == .running {
                job.tracks[index].status = .queued
            }
            session.transcriptionJob = job
            session.transcriptStatus = .pending
            session.save(in: root)
            Log.rec.info("queued interrupted transcription for resume: \(session.id.uuidString, privacy: .public)")
        }
    }

    /// Migration for recordings created before durable jobs. Failed recordings
    /// get exactly one idle retry after upgrade; later retries remain user-led.
    static func enqueueLegacyFailuresForRetryOnce() {
        guard AppPreferences.transcriptionRecoveryMigration < 1 else { return }
        for var session in allSessions()
        where session.transcriptStatus == .failed && !session.isTextOnly {
            var job = session.transcriptionJob ?? .legacy(status: .failed)
            job.queueForRetry()
            session.transcriptionJob = job
            session.transcriptStatus = job.status == .queued ? .pending : .failed
            session.save()
        }
        AppPreferences.transcriptionRecoveryMigration = 1
    }

    /// Retire the old engine-replacement migration. Completed local transcripts
    /// are valid user data; upgrading must not remove them or trigger uploads.
    static func enqueueAppleSpeechFallbacksForRetryOnce() {
        guard AppPreferences.transcriptionRecoveryMigration < 2 else { return }
        AppPreferences.transcriptionRecoveryMigration = 2
    }

    static func queuedSessions(in root: URL = AppPaths.recordingsDir) -> [RecordingSession] {
        queuedSessions(from: sessions(in: root))
    }
    static func queuedSessions(from sessions: [RecordingSession]) -> [RecordingSession] {
        sessions.filter {
            // A text-only session has nothing to transcribe. It is excluded
            // here, at the one place the automatic queue picks its work, so a
            // delivered transcript cannot be driven into the providers' "no
            // audio available" failure and come back marked failed.
            guard !$0.isTextOnly else { return false }
            let job = $0.transcriptionJob ?? .legacy(status: $0.transcriptStatus)
            return job.status == .queued
        // Recover the newest meeting first so a just-finished call is not
        // hidden behind an older, potentially hours-long recording.
        }.sorted { $0.startedAt > $1.startedAt }
    }

    @discardableResult
    static func queueRetry(slug: String, in root: URL = AppPaths.recordingsDir) -> RecordingSession? {
        guard var session = sessions(in: root).first(where: { $0.slug == slug }) else { return nil }
        // Nothing to retry: the audio a retry would read never existed here.
        guard !session.isTextOnly else { return nil }
        var job = session.transcriptionJob ?? .legacy(status: session.transcriptStatus)
        job.queueForRetry()
        guard job.status == .queued else {
            session.transcriptionJob = job
            session.transcriptStatus = .failed
            session.save(in: root)
            return nil
        }
        session.transcriptionJob = job
        session.transcriptStatus = .pending
        session.save(in: root)
        return session
    }

    @discardableResult
    static func queueRetranscription(slug: String, in root: URL = AppPaths.recordingsDir) -> RecordingSession? {
        guard var session = sessions(in: root).first(where: { $0.slug == slug }) else { return nil }
        // Re-transcription needs the audio this session never had. Refusing
        // here keeps the delivered transcript on disk and its status intact,
        // instead of resetting it to pending for a job that cannot run.
        guard !session.isTextOnly else { return nil }
        var job = session.transcriptionJob ?? .legacy(status: session.transcriptStatus)
        job.resetForRetranscription()
        session.transcriptionJob = job
        session.transcriptStatus = .pending
        session.localeUsed = nil
        // Keep the active transcript until a replacement validates and is
        // atomically promoted. A failed cloud request must never erase the last
        // usable local result.
        session.save(in: root)
        return session
    }
}
