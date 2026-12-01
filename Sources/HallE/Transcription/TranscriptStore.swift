import Foundation

/// Persists transcript.json next to the recording; status survives restarts.
enum TranscriptStore {
    static func save(_ transcript: Transcript, to session: RecordingSession) {
        do {
            let data = try JSONEncoder().encode(transcript)
            try data.write(to: session.transcriptFileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: session.transcriptFileURL.path)
        } catch {
            Log.rec.error("transcript save failed for \(session.slug, privacy: .public): \(error, privacy: .public)")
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
            Log.rec.error("transcript load failed for \(session.slug, privacy: .public): \(error, privacy: .public)")
            return nil
        }
    }
}
