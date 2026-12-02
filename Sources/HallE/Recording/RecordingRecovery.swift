import Foundation
import AVFoundation

enum RecordingRecovery {
    /// Only interrupted capture is changed. Completed audio and paid provider
    /// jobs retain their existing recovery rules and are never uploaded here.
    static func interrupted(_ original: RecordingSession, audioDuration: TimeInterval?, now: Date) -> RecordingSession? {
        // A text-only session (ADR 0009 §4) never had a capture to interrupt.
        // Without this guard an imported transcript whose state says anything
        // but finished would be rewritten as a damaged recording and its
        // perfectly good transcript marked failed.
        guard !original.isTextOnly else { return nil }
        guard original.endedAt == nil else { return nil }
        switch original.state {
        case .preparing, .recording, .stopping: break
        default: return nil
        }
        var session = original
        let message = "Recording was interrupted. Original audio is preserved; review playback before retrying transcription."
        session.endedAt = audioDuration.map { (session.micStartedAt ?? session.startedAt).addingTimeInterval($0) } ?? now
        session.state = .failed(message)
        session.stopReason = .recorderFailed
        session.transcriptStatus = .failed
        var job = session.transcriptionJob ?? TranscriptionJob()
        job.status = .retryableFailed
        job.lastError = message
        session.transcriptionJob = job
        return session
    }

    /// Runs over every session in the library at launch, so it is the pass most
    /// likely to damage a text-only session: those are skipped before anything
    /// is opened, rather than relying on `AVAudioFile` failing on the file
    /// `micFileName` still names.
    static func reconcileInterruptedCaptures(in recordingsRoot: URL = AppPaths.recordingsDir) {
        for session in RecordingStore.sessions(in: recordingsRoot) where !session.isTextOnly {
            let duration: TimeInterval?
            if let file = try? AVAudioFile(forReading: session.micURL(in: recordingsRoot)),
               file.fileFormat.sampleRate > 0 {
                duration = Double(file.length) / file.fileFormat.sampleRate
            } else { duration = nil }
            if let recovered = interrupted(session, audioDuration: duration, now: Date()) {
                do { try recovered.persist(in: recordingsRoot) }
                catch { Log.rec.error("session save failed for \(recovered.slug, privacy: .public): \(error, privacy: .public)") }
            }
        }
    }
}
