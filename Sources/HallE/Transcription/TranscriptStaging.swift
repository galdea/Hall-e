import Foundation

/// Where a transcription run accumulates its own checkpoints, and how a
/// finished run replaces the active transcript.
///
/// The app promises in two places that "the current transcript is kept until
/// its replacement is ready". That holds only if a run never writes into
/// `transcript.json` while it is still producing one: a run interrupted at
/// chunk 5 of 20 would otherwise leave a truncated transcript where a complete
/// one used to be, with nothing to roll back to. Checkpoints land in a staging
/// file beside the active transcript and replace it in a single filesystem
/// operation, only once the whole run has succeeded.
enum TranscriptStaging {
    static func fileURL(for session: RecordingSession,
                        in recordingsRoot: URL = AppPaths.recordingsDir) -> URL {
        session.folderURL(in: recordingsRoot).appendingPathComponent("transcript.staging.json")
    }

    /// Best-effort, like `TranscriptStore.save`: a staging write that fails
    /// costs the run its resume point, never the transcript already on disk.
    static func save(_ transcript: Transcript, for session: RecordingSession,
                     in recordingsRoot: URL = AppPaths.recordingsDir) {
        let url = fileURL(for: session, in: recordingsRoot)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(transcript).write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            Log.rec.error("transcript staging save failed for \(session.id.uuidString, privacy: .public): \(error, privacy: .public)")
        }
    }

    static func load(for session: RecordingSession,
                     in recordingsRoot: URL = AppPaths.recordingsDir) -> Transcript? {
        let url = fileURL(for: session, in: recordingsRoot)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Transcript.self, from: data)
    }

    static func discard(for session: RecordingSession,
                        in recordingsRoot: URL = AppPaths.recordingsDir) {
        try? FileManager.default.removeItem(at: fileURL(for: session, in: recordingsRoot))
    }

    /// Replaces the active transcript with the finished one by way of the
    /// staging file, so the previous transcript is either entirely replaced or
    /// entirely intact. Throws rather than reporting a success the caller would
    /// record as a completed transcript.
    static func promote(_ transcript: Transcript, for session: RecordingSession,
                        in recordingsRoot: URL = AppPaths.recordingsDir) throws {
        let staging = fileURL(for: session, in: recordingsRoot)
        let active = session.transcriptFileURL(in: recordingsRoot)
        try FileManager.default.createDirectory(at: staging.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let clips = ScreenRecordingArtifacts.clips(for: session, in: recordingsRoot)
        let data = try Transcript.encoded(transcript,
                                          screenRecordingNotice: ScreenRecordingNotice.block(for: clips))
        try data.write(to: staging, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        if FileManager.default.fileExists(atPath: active.path) {
            _ = try FileManager.default.replaceItemAt(active, withItemAt: staging)
        } else {
            try FileManager.default.moveItem(at: staging, to: active)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: active.path)
    }

    /// What a run starts from. A job with no track progress has nothing of its
    /// own to resume — a first attempt, or a re-transcription, which clears the
    /// progress deliberately — so it starts from an empty transcript. Taking
    /// the transcript on disk as the baseline instead is what made a local
    /// re-run duplicate every sentence, and a cloud→local re-run keep the old
    /// provider's `mixed` segments interleaved with the new ones forever.
    static func baseline(job: TranscriptionJob, staged: Transcript?) -> Transcript? {
        guard !job.tracks.isEmpty else { return nil }
        return staged
    }
}
