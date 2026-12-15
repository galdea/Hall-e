import Darwin
import Foundation

/// Why automatic post-transcription audio cleanup did not delete audio.
/// Every failure or uncertainty fails closed: audio stays on disk until a
/// completed, non-empty transcript is durably written and (when cloud-linked)
/// confirmed synced/delivered.
enum AudioPruneSkipReason: Equatable {
    case activelyRecording
    case sessionNotFinished
    case transcriptStatusNotCompleted
    case jobNotCompleted
    case cloudReviewRequired
    case syncNotConfirmed
    case outsideLibraryRoot
    case sessionMetadataMismatch
    case transcriptMissing
    case transcriptInvalidOrEmpty
    case durabilitySyncFailed
    case noAudioFilesPresent
}

enum AudioPruneResult: Equatable {
    case pruned(deletedFiles: [String], freedBytes: Int64)
    case alreadyPruned
    case skipped(AudioPruneSkipReason)

    var didPrune: Bool {
        if case .pruned = self { return true }
        return false
    }
}

/// Deletes local recording audio (`mic.m4a`, `system.m4a`, `playback.m4a`)
/// strictly AFTER a valid, non-empty `transcript.json` is durably on disk and
/// (for cloud-account recordings) confirmed synced/delivered.
///
/// Transcripts (`transcript.json`), metadata (`session.json`), AI insights
/// (`insights.json`), notes (`Meeting Notes/<id>.md`), screen clips
/// (`screen-*.mp4`), and materialized `.md` files are kept permanently.
enum RecordingAudioPruner {
    private static let standardAudioNames = ["mic.m4a", "system.m4a", "playback.m4a"]

    /// Pure, filesystem-scoped cleanup entry point. Tests pass a temporary
    /// `recordingsRoot` so the real library is never touched.
    static func pruneIfEligible(
        session initial: RecordingSession,
        in recordingsRoot: URL = AppPaths.recordingsDir,
        syncConfirmed: Bool,
        isActivelyRecording: Bool = false,
        now: Date = Date()
    ) -> (session: RecordingSession, result: AudioPruneResult) {
        guard !isActivelyRecording else {
            return (initial, .skipped(.activelyRecording))
        }
        guard initial.isFinished, initial.state == .completed else {
            return (initial, .skipped(.sessionNotFinished))
        }
        guard initial.transcriptStatus == .completed else {
            return (initial, .skipped(.transcriptStatusNotCompleted))
        }
        if let job = initial.transcriptionJob {
            guard job.status == .completed else {
                return (initial, .skipped(.jobNotCompleted))
            }
            guard !CloudFallbackPolicy.requiresReview(job.cloud) else {
                return (initial, .skipped(.cloudReviewRequired))
            }
            if let cloud = job.cloud, cloud.state != .completed {
                return (initial, .skipped(.jobNotCompleted))
            }
        }
        let isCloudAccountSession = initial.accountImport != nil
            || initial.transcriptionJob?.cloud?.provider == .halleAccount
        if isCloudAccountSession && !syncConfirmed {
            return (initial, .skipped(.syncNotConfirmed))
        }

        let root = recordingsRoot.standardizedFileURL.resolvingSymlinksInPath()
        let folder = initial.folderURL(in: root).standardizedFileURL.resolvingSymlinksInPath()
        guard isContained(folder, within: root) else {
            return (initial, .skipped(.outsideLibraryRoot))
        }

        let fm = FileManager.default
        let metadataURL = folder.appendingPathComponent("session.json")
        let transcriptURL = initial.transcriptFileURL(in: root)
        guard isRegularFile(metadataURL, containedIn: folder),
              let metadataData = try? Data(contentsOf: metadataURL),
              let savedSession = try? JSONDecoder().decode(RecordingSession.self, from: metadataData),
              savedSession.id == initial.id,
              savedSession.transcriptStatus == .completed else {
            return (initial, .skipped(.sessionMetadataMismatch))
        }
        if let savedJob = savedSession.transcriptionJob {
            guard savedJob.status == .completed,
                  !CloudFallbackPolicy.requiresReview(savedJob.cloud),
                  savedJob.cloud?.state ?? .completed == .completed else {
                return (initial, .skipped(.jobNotCompleted))
            }
        }

        guard isRegularFile(transcriptURL, containedIn: folder) else {
            return (initial, .skipped(.transcriptMissing))
        }
        guard let transcriptData = try? Data(contentsOf: transcriptURL),
              let transcript = try? JSONDecoder().decode(Transcript.self, from: transcriptData),
              transcript.sessionID == initial.id,
              transcript.status == .completed,
              !transcript.segments.isEmpty,
              !transcript.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (initial, .skipped(.transcriptInvalidOrEmpty))
        }

        // Ensure transcript.json, session.json, and their directory are durably
        // flushed before unlinking any audio file.
        do {
            try fsyncFiles([transcriptURL, metadataURL, folder])
        } catch {
            Log.rec.error("audio prune skipped: fsync failed for \(initial.id.uuidString, privacy: .public): \(error, privacy: .public)")
            return (initial, .skipped(.durabilitySyncFailed))
        }

        let candidates = candidateAudioFileNames(for: initial)
        var existingFiles: [(name: String, url: URL, size: Int64)] = []
        for name in candidates {
            let fileURL = folder.appendingPathComponent(name)
            guard isRegularFile(fileURL, containedIn: folder) else { continue }
            let size = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            existingFiles.append((name, fileURL, size))
        }

        if existingFiles.isEmpty {
            if initial.wasAudioPruned {
                return (initial, .alreadyPruned)
            }
            return (initial, .skipped(.noAudioFilesPresent))
        }

        var deletedNames: [String] = []
        var freedBytes: Int64 = 0
        for item in existingFiles {
            do {
                try fm.removeItem(at: item.url)
                deletedNames.append(item.name)
                freedBytes += item.size
            } catch {
                Log.rec.error("audio prune could not remove \(item.name, privacy: .public) for \(initial.id.uuidString, privacy: .public): \(error, privacy: .public)")
            }
        }

        guard !deletedNames.isEmpty else {
            return (initial, .skipped(.noAudioFilesPresent))
        }

        // Check whether any candidate audio still lingers on disk; only mark
        // `audioAvailable = false` once every candidate audio file is gone.
        let stillRemaining = existingFiles.contains { fm.fileExists(atPath: $0.url.path) }
        var updated = initial
        if !stillRemaining {
            updated.audioAvailable = false
            updated.audioPrunedAt = updated.audioPrunedAt ?? now
            updated.playbackFileName = nil
            updated.mixdownFailedAt = nil
        }
        updated.save(in: root)
        Log.rec.info("auto-pruned \(deletedNames.count, privacy: .public) audio file(s) (\(freedBytes, privacy: .public) bytes) for \(updated.id.uuidString, privacy: .public)")
        return (updated, .pruned(deletedFiles: deletedNames, freedBytes: freedBytes))
    }

    /// Main-actor coordinator helper: stops playback of the session if active,
    /// verifies the recorder is not currently writing to it, prunes audio, and
    /// notifies the UI when the session metadata changed.
    @MainActor @discardableResult
    static func pruneAfterConfirmedTranscription(
        session: RecordingSession,
        syncConfirmed: Bool,
        recordingsRoot: URL = AppPaths.recordingsDir
    ) -> RecordingSession {
        let isLive = RecordingService.shared.currentSession?.id == session.id
            && !session.isFinished
        if !isLive && RecordingPlaybackService.shared.activeSessionID == session.id {
            RecordingPlaybackService.shared.stop()
        }
        let (updated, result) = pruneIfEligible(
            session: session,
            in: recordingsRoot,
            syncConfirmed: syncConfirmed,
            isActivelyRecording: isLive
        )
        if result.didPrune {
            NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
        }
        return updated
    }

    /// Resolves candidate audio filenames strictly inside the session folder.
    /// Never includes `.json`, `.md`, or `screen-*.mp4` clips.
    private static func candidateAudioFileNames(for session: RecordingSession) -> [String] {
        var names: [String] = []
        var seen = Set<String>()
        func add(_ raw: String?) {
            guard let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.contains("/"),
                  !trimmed.contains("\\"),
                  trimmed != ".",
                  trimmed != ".." else { return }
            let lower = trimmed.lowercased()
            // Never delete metadata, transcripts, notes, or screen-recording video clips.
            guard !lower.hasSuffix(".json"),
                  !lower.hasSuffix(".md"),
                  !lower.hasSuffix(".txt"),
                  !lower.hasPrefix("screen-") else { return }
            if seen.insert(trimmed).inserted {
                names.append(trimmed)
            }
        }
        add(session.micFileName)
        add(session.systemAudioFileName)
        add(session.playbackFileName)
        for seg in session.additionalMicSegments ?? [] { add(seg.fileName) }
        for seg in session.additionalSystemAudioSegments ?? [] { add(seg.fileName) }
        add(session.importedAudio?.libraryOriginalFileName)
        for standard in standardAudioNames { add(standard) }
        return names
    }

    private static func isContained(_ url: URL, within root: URL) -> Bool {
        let rootParts = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let targetParts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return targetParts.count > rootParts.count
            && Array(targetParts.prefix(rootParts.count)) == rootParts
    }

    private static func isRegularFile(_ url: URL, containedIn folder: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey]),
              values.isSymbolicLink != true,
              values.isDirectory != true,
              values.isRegularFile == true else { return false }
        return isContained(url, within: folder)
    }

    private static func fsyncFiles(_ urls: [URL]) throws {
        for url in urls {
            let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            defer { _ = Darwin.close(descriptor) }
            var result: Int32
            repeat { result = Darwin.fsync(descriptor) } while result != 0 && errno == EINTR
            guard result == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }
}
