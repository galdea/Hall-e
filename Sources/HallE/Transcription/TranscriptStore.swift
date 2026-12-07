import Foundation

/// Persists transcript.json next to the recording; status survives restarts.
enum TranscriptStore {
    static func save(_ transcript: Transcript, to session: RecordingSession) {
        save(transcript, to: session, in: AppPaths.recordingsDir)
    }

    /// The same write under an explicit recordings root, so a test never
    /// touches the real library.
    ///
    /// Every save re-renders the screen-recording notice from the session's own
    /// folder (ADR 0011 D6). Deriving it here rather than at the call sites is
    /// what makes a re-transcription, a checkpoint and a cloud replacement all
    /// keep the notice without any of them knowing it exists.
    static func save(_ transcript: Transcript, to session: RecordingSession, in recordingsRoot: URL) {
        let file = session.transcriptFileURL(in: recordingsRoot)
        do {
            let clips = ScreenRecordingArtifacts.clips(for: session, in: recordingsRoot)
            let data = try Transcript.encoded(transcript,
                                              screenRecordingNotice: ScreenRecordingNotice.block(for: clips))
            try data.write(to: file, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            Log.rec.error("transcript save failed for \(session.id.uuidString, privacy: .public): \(error, privacy: .public)")
        }
    }

    static func load(_ session: RecordingSession) -> Transcript? {
        load(session, in: AppPaths.recordingsDir)
    }

    /// The same read under an explicit recordings root. A session with no
    /// audio still has its transcript here, which is what keeps copy and
    /// export working for one delivered by the account service.
    static func load(_ session: RecordingSession, in recordingsRoot: URL) -> Transcript? {
        let file = session.transcriptFileURL(in: recordingsRoot)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            let data = try Data(contentsOf: file)
            return try JSONDecoder().decode(Transcript.self, from: data)
        } catch {
            Log.rec.error("transcript load failed for \(session.id.uuidString, privacy: .public): \(error, privacy: .public)")
            return nil
        }
    }
}
