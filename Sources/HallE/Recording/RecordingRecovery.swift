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
        for session in RecordingStore.sessions(in: recordingsRoot) where !session.isTextOnly && session.endedAt == nil {
            switch session.state {
            case .preparing, .recording, .stopping: break
            default: continue
            }
            let duration: TimeInterval?
            if let file = try? AVAudioFile(forReading: session.micURL(in: recordingsRoot)),
               file.fileFormat.sampleRate > 0 {
                duration = Double(file.length) / file.fileFormat.sampleRate
            } else { duration = nil }
            if let recovered = interrupted(session, audioDuration: duration, now: Date()) {
                do { try recovered.persist(in: recordingsRoot) }
                catch { Log.rec.error("session save failed for \(recovered.id.uuidString, privacy: .public): \(error, privacy: .public)") }
            }
        }
    }

    /// Screen clips, at launch (ADR 0011 D5/D8). A **separate entry point**, not
    /// a line inside `reconcileInterruptedCaptures`: that pass skips text-only
    /// sessions and is about an interrupted *audio* recording, while a clip can
    /// be orphaned in a session whose audio finished perfectly well.
    ///
    /// Two cases, and they are not the same:
    ///
    /// * a clip file with **no index entry** — a lost or never-written
    ///   `session.json`. The entry is rebuilt from the name, the file size and
    ///   the real duration; the offset stays unknown, because nothing but the
    ///   index ever held it, and a guessed offset would send an AI to the wrong
    ///   moment.
    /// * an entry whose duration was never written — the app crashed or was
    ///   quit mid-clip. Its duration and size are read off the file.
    ///
    /// Nothing is deleted, ever. A file that cannot be opened is reported and
    /// left alone, which is `RecordingStore`'s "nothing expires, rotates or
    /// prunes" guarantee applied to video.
    ///
    /// Must finish **before** the transcription pipeline resumes: that pipeline
    /// saves whole-session copies, so a clip written into `session.json` after
    /// it started could be overwritten. `AppDelegate` awaits this first inside
    /// the same launch task.
    @discardableResult
    static func reconcileScreenClips(in recordingsRoot: URL = AppPaths.recordingsDir) async -> ScreenRecorderRecoveryReport {
        var report = ScreenRecorderRecoveryReport()
        for session in RecordingStore.sessions(in: recordingsRoot) {
            let folder = session.folderURL(in: recordingsRoot)
            let audit = ScreenClipStore.audit(recorded: session.screenClips, in: folder)
            guard audit.needsAttention else { continue }
            // Every probe happens before the read-modify-write below, so there
            // is no suspension point between loading a `session.json` and
            // writing it back.
            var durations: [String: TimeInterval?] = [:]
            for clip in audit.clips where !clip.isFinalized {
                durations[clip.fileName] = await ScreenRecorderClipProbe.durationSeconds(
                    of: folder.appendingPathComponent(clip.fileName))
            }
            let plan = ScreenRecorderRecoveryPlan.make(audit: audit, durations: durations)
            report = report + plan.report
            guard plan.changesAnything(from: session.screenClips) else { continue }
            let wrote = ScreenRecorderClipIndex.update(sessionIn: folder) { stored in
                stored.screenClips = plan.clips
                return true
            }
            if wrote { report.sessionsChanged += 1 }
        }
        if report.needsAttention {
            Log.rec.info("screen clip recovery: \(report.recovered.count, privacy: .public) recovered, \(report.completed.count, privacy: .public) completed, \(report.unreadable.count, privacy: .public) unreadable, \(report.missing.count, privacy: .public) missing")
        }
        return report
    }
}
