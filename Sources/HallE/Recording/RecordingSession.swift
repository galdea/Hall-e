import Foundation

enum RecordingState: Codable, Equatable {
    case idle, preparing, recording, stopping, completed
    case failed(String)

    var canProcessQueuedTranscriptions: Bool {
        switch self {
        case .preparing, .recording, .stopping: return false
        case .idle, .completed, .failed: return true
        }
    }
}

enum TranscriptStatus: String, Codable {
    case pending, inProgress, completed, failed
}

enum RecordingSourceKind: String, Codable {
    case calendarMeeting, whatsAppCall, chromeCall, zoomCall, manual
}

enum RecordingStopReason: String, Codable {
    case manual, scheduledEnd, sourceEnded, silencePrompt, recorderFinished, recorderFailed, sharedSessionEnded
}

/// Proposed link between an ad-hoc / WhatsApp recording and a scheduled
/// calendar meeting when ImbaBrain wants explicit 1-click user confirmation.
struct PendingScheduledMeetingLink: Codable, Equatable, Sendable {
    var targetDedupKey: String
    var targetTitle: String
    var confidence: Double
    var evidence: String
    var evidenceSignals: [String]
}

/// Metadata for one recording, linked to a unified event and its Obsidian note.
struct RecordingSession: Codable, Identifiable {
    let id: UUID
    var eventDedupKey: String
    /// Mutable because an ad hoc meeting is named after its recording starts
    /// (ADR 0009 §9); the dedup key it is filed under never changes.
    var eventTitle: String
    var notePath: String?          // vault-relative note this attaches to
    var micFileName: String        // relative to the session folder
    var systemAudioFileName: String?
    var startedAt: Date
    var endedAt: Date?
    var state: RecordingState
    var transcriptStatus: TranscriptStatus
    var localeUsed: String?
    var eventStartAt: Date?
    var scheduledEndAt: Date?
    var sourceKind: RecordingSourceKind?
    var stopReason: RecordingStopReason?
    var playbackFileName: String?
    var systemAudioStartedAt: Date?
    /// When the mic recorder actually began capturing — later than `startedAt`,
    /// which is stamped before the mic-permission prompt. Optional for sessions
    /// saved by older builds.
    var micStartedAt: Date?
    /// Durable checkpoint state for local/on-device transcription. Optional so
    /// recordings written by Imba-Context versions before job persistence still load.
    var transcriptionJob: TranscriptionJob?
    /// Report generation is independent from transcription: a report failure
    /// never changes a completed transcript back to failed.
    var briefingJob: BriefingJob?
    /// A snapshot makes retry-after-relaunch independent of a later calendar
    /// refresh. It is particularly important for Imba-Context-only local call events.
    var eventSnapshot: UnifiedEvent?
    /// Exact normalized call identity that started this capture, if any. A call
    /// end/tab-close signal only stops a recording with this same identity.
    var callIdentityKey: String?
    var localCaptureEventID: String?
    /// Non-fatal capture limitation, e.g. system-audio permission unavailable.
    var audioCaptureNotice: String?
    /// Explicitly selected app; nil for microphone-only and older recordings.
    var capturedAppBundleID: String?
    /// Shared metadata links segments; the audio remains on its recording device.
    var sharedSessionID: String?
    /// This recording's folder relative to `AppPaths.recordingsDir`, e.g.
    /// `Accurate/2026-08-04 1801 - Revisión de resultados - Sebastián`.
    /// Recordings are filed under their thematic project and renamed once the
    /// transcript reveals the subject, so the location cannot be derived from
    /// `slug`. Nil for recordings written before the per-project layout, which
    /// still live flat at the root under their slug.
    var folderPath: String?
    /// Transcript-derived subject used in the folder name. Recorded so a second
    /// pass can tell "never titled" from "titled, and this is what we chose".
    var contentTitle: String?
    /// Set when the audio came from a file imported into the library rather
    /// than a capture. A plain struct of strings and dates, not an enum case,
    /// so builds that predate imports still decode the session and ignore it.
    var importedAudio: ImportedAudioSource?
    /// Where a transcript delivered by the cloud account service came from
    /// (ADR 0009 §11). A sibling of `importedAudio`, and optional for the same
    /// reason: a build that predates account imports still decodes the folder
    /// and ignores the field rather than dropping the session.
    var accountImport: AccountImportSource?
    var captureOwnerPartition: String? = nil
    /// `false` exactly for a session that arrived as text with no audio of its
    /// own (ADR 0009 §4). Optional, and `nil` means "an ordinary capture" —
    /// never "text-only" — so a session written before this field existed, or
    /// one whose audio is merely unreadable right now, keeps the behaviour it
    /// has today instead of being reclassified.
    var audioAvailable: Bool?
    /// Stamped when local recording audio (`mic.m4a`, `system.m4a`, `playback.m4a`)
    /// was automatically removed after the transcript was durably saved and synced.
    /// Optional so builds predating auto-pruning decode `session.json` unchanged.
    var audioPrunedAt: Date? = nil
    /// Screen clips recorded during this meeting (ADR 0011 D5). Optional for
    /// the same reason as `importedAudio` and `accountImport`: a build that
    /// predates the field still decodes the session and ignores it, and a
    /// meeting with no video keeps a `session.json` byte-identical to today's.
    /// Never authoritative on its own — `ScreenClipStore.rebuild` reconciles it
    /// against the files actually in the folder, so clips survive a lost
    /// `session.json`. Holds no window title and no URL, by design.
    var screenClips: [ScreenClip]?
    /// Stamped when the two captured tracks could not be combined into the one
    /// file the cloud providers upload, and cleared as soon as a mix succeeds
    /// or turns out not to be needed. Optional, so a `session.json` written
    /// before this field existed decodes unchanged and keeps its behaviour.
    var mixdownFailedAt: Date?
    /// Cumulative seconds during live capture where speech or audible audio
    /// (> -45 dB) was detected on microphone or system output. Optional so
    /// sessions written by older builds decode unchanged.
    var detectedSpeechSeconds: Double? = nil
    /// Total recorded duration in seconds captured when the recording ended.
    /// Optional so sessions written by older builds decode unchanged.
    var recordingDurationSeconds: Double? = nil
    /// Additional microphone segments recorded after mid-session input device
    /// changes (e.g. `mic-02.m4a`). Optional so older builds decode unchanged.
    var additionalMicSegments: [AudioTrackSegment]? = nil
    /// Additional system-audio segments recorded after mid-session output route
    /// changes or tap stalls (e.g. `system-02.m4a`). Optional so older builds
    /// decode unchanged.
    var additionalSystemAudioSegments: [AudioTrackSegment]? = nil
    /// Local capture event ID that originally backed this recording before it was
    /// linked to a scheduled calendar meeting (`SessionEventLinkingService`).
    var mergedFromLocalEventID: String? = nil
    /// Preserves the unlinked local title and start time so 1-click Unlink can restore cleanly.
    var originalUnlinkedTitle: String? = nil
    var originalUnlinkedStartAt: Date? = nil
    /// Set when ImbaBrain identifies a plausible nearby scheduled meeting that needs 1-click user confirmation.
    var pendingScheduledMeetingLink: PendingScheduledMeetingLink? = nil

    /// The session states that it has no audio to read. Pure: it answers
    /// without touching the disk, so the passes that walk the whole library at
    /// launch can skip these sessions before opening anything.
    var isTextOnly: Bool { audioAvailable == false }

    /// True when this session originally recorded local audio on Mac and Imba-Context
    /// automatically removed those audio files once the transcript was confirmed.
    var wasAudioPruned: Bool { audioPrunedAt != nil && audioAvailable == false }

    /// …/Application Support/Hall-e/Recordings/<project>/<name>/
    var folderURL: URL { folderURL(in: AppPaths.recordingsDir) }

    /// The same location under an explicit recordings root.
    func folderURL(in recordingsRoot: URL) -> URL {
        var url = recordingsRoot
        for part in (folderPath ?? slug).split(separator: "/") where part != "." && part != ".." {
            url.appendPathComponent(String(part))
        }
        return url
    }
    var micURL: URL { folderURL.appendingPathComponent(micFileName) }
    /// The microphone track under an explicit recordings root, for the passes
    /// that are given one. `micFileName` stays non-optional for compatibility,
    /// so on a text-only session this names a file that does not exist.
    func micURL(in recordingsRoot: URL) -> URL {
        folderURL(in: recordingsRoot).appendingPathComponent(micFileName)
    }
    var systemAudioURL: URL { systemAudioURL(in: AppPaths.recordingsDir) }
    /// The system track under an explicit recordings root.
    func systemAudioURL(in recordingsRoot: URL) -> URL {
        folderURL(in: recordingsRoot).appendingPathComponent(systemAudioFileName ?? "system.m4a")
    }
    var sessionFileURL: URL { folderURL.appendingPathComponent("session.json") }
    var transcriptFileURL: URL { folderURL.appendingPathComponent("transcript.json") }
    /// The transcript under an explicit recordings root. On a text-only
    /// session this is the only artifact the folder holds.
    func transcriptFileURL(in recordingsRoot: URL) -> URL {
        folderURL(in: recordingsRoot).appendingPathComponent("transcript.json")
    }
    /// Called after both capture writers close. Point playback at the surviving
    /// track even if the failed microphone writer left an unreadable file.
    mutating func checkClosedAudioTracks(in recordingsRoot: URL = AppPaths.recordingsDir) -> (microphone: Bool, output: Bool) {
        let mic = allMicSegments(in: recordingsRoot).contains { SystemAudioFileWriter.hasDecodableFrames(at: $0.url) }
        let decodableSystem = allSystemAudioSegments(in: recordingsRoot).first { SystemAudioFileWriter.hasDecodableFrames(at: $0.url) }
        let output = decodableSystem != nil
        if let decodableSystem, !mic { playbackFileName = decodableSystem.fileName }
        return (mic, output)
    }

    /// True when either track split into multiple segments after a mid-recording
    /// audio route or device change.
    var hasMultipleAudioSegments: Bool {
        !(additionalMicSegments?.isEmpty ?? true) || !(additionalSystemAudioSegments?.isEmpty ?? true)
    }

    /// Every microphone segment in chronological order with its offset relative
    /// to the session's playback timeline origin.
    func allMicSegments(in recordingsRoot: URL = AppPaths.recordingsDir) -> [(fileName: String, url: URL, offsetSeconds: TimeInterval)] {
        let folder = folderURL(in: recordingsRoot)
        let origin = micStartedAt ?? startedAt
        var result: [(String, URL, TimeInterval)] = [(micFileName, folder.appendingPathComponent(micFileName), 0)]
        for segment in additionalMicSegments ?? [] {
            let offset = max(0, segment.startedAt.timeIntervalSince(origin))
            result.append((segment.fileName, folder.appendingPathComponent(segment.fileName), offset))
        }
        return result
    }

    /// Every system-audio segment in chronological order with its offset
    /// relative to the session's playback timeline origin.
    func allSystemAudioSegments(in recordingsRoot: URL = AppPaths.recordingsDir) -> [(fileName: String, url: URL, offsetSeconds: TimeInterval)] {
        let folder = folderURL(in: recordingsRoot)
        let origin = micStartedAt ?? startedAt
        var result: [(String, URL, TimeInterval)] = []
        if let primary = systemAudioFileName {
            result.append((primary, folder.appendingPathComponent(primary), timelineOffset(for: "system")))
        }
        for segment in additionalSystemAudioSegments ?? [] {
            let offset = max(0, segment.startedAt.timeIntervalSince(origin))
            result.append((segment.fileName, folder.appendingPathComponent(segment.fileName), offset))
        }
        return result
    }

    /// Allocates the next non-colliding microphone segment filename (`mic-02.m4a`,
    /// `mic-03.m4a`, …) inside the session folder.
    func nextMicSegmentFileName(in recordingsRoot: URL = AppPaths.recordingsDir) -> String {
        nextSegmentFileName(prefix: "mic", existingCount: additionalMicSegments?.count ?? 0, in: recordingsRoot)
    }

    /// Allocates the next non-colliding system-audio segment filename
    /// (`system-02.m4a`, `system-03.m4a`, …) inside the session folder.
    func nextSystemAudioSegmentFileName(in recordingsRoot: URL = AppPaths.recordingsDir) -> String {
        nextSegmentFileName(prefix: "system", existingCount: additionalSystemAudioSegments?.count ?? 0, in: recordingsRoot)
    }

    private func nextSegmentFileName(prefix: String, existingCount: Int, in recordingsRoot: URL) -> String {
        let folder = folderURL(in: recordingsRoot)
        var index = max(2, existingCount + 2)
        while true {
            let candidate = String(format: "%@-%02d.m4a", prefix, index)
            if !FileManager.default.fileExists(atPath: folder.appendingPathComponent(candidate).path) {
                return candidate
            }
            index += 1
        }
    }

    var playbackURL: URL { playbackURL(in: AppPaths.recordingsDir) }

    func playbackURL(in recordingsRoot: URL) -> URL {
        if let playbackFileName {
            let candidate = folderURL(in: recordingsRoot).appendingPathComponent(playbackFileName)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return micURL(in: recordingsRoot)
    }
    /// A text-only session answers `false` without a filesystem lookup, which
    /// is what turns off playback, mixdown and (re-)transcription everywhere
    /// they already key off this property.
    var hasPlayableAudio: Bool {
        !isTextOnly && FileManager.default.fileExists(atPath: playbackURL.path)
    }

    /// The cloud providers upload one mixed file. When the mix is known to
    /// have failed and no mixed file resolves, `playbackURL` falls back to
    /// `mic.m4a`, which exists — so every existence check passes and the paid
    /// transcript would silently contain one side of the call only.
    var mixedAudioIsIncomplete: Bool { mixedAudioIsIncomplete(in: AppPaths.recordingsDir) }

    /// The same question under an explicit recordings root.
    func mixedAudioIsIncomplete(in recordingsRoot: URL) -> Bool {
        guard mixdownFailedAt != nil else { return false }
        guard let playbackFileName else { return true }
        let mixed = folderURL(in: recordingsRoot).appendingPathComponent(playbackFileName)
        return !FileManager.default.fileExists(atPath: mixed.path)
    }

    /// The capture is over and its artifacts are on disk. The UI keys playback
    /// and transcript controls off this rather than the meeting's scheduled end,
    /// so a manually stopped recording is reachable immediately instead of
    /// looking deleted for the remainder of the booked slot.
    var isFinished: Bool {
        if endedAt != nil { return true }
        switch state {
        case .completed, .failed: return true
        case .idle, .preparing, .recording, .stopping: return false
        }
    }

    let slug: String

    /// Match the playback timeline, which starts with the microphone rather
    /// than the session's earlier setup/permission timestamp.
    func timelineOffset(for track: String) -> TimeInterval {
        guard track == "system" else { return 0 }
        let playbackStart = micStartedAt ?? startedAt
        return max(0, (systemAudioStartedAt ?? playbackStart).timeIntervalSince(playbackStart))
    }

    init(event: UnifiedEvent, notePath: String?, sourceKind: RecordingSourceKind = .calendarMeeting,
         startedAt: Date = Date()) {
        id = UUID()
        eventDedupKey = event.dedupKey
        eventTitle = event.title
        self.notePath = notePath
        micFileName = "mic.m4a"
        systemAudioFileName = nil
        self.startedAt = startedAt
        endedAt = nil
        state = .idle
        transcriptStatus = .pending
        eventStartAt = event.startTs
        scheduledEndAt = event.endTs > Date() ? event.endTs : nil
        self.sourceKind = sourceKind
        stopReason = nil
        playbackFileName = nil
        systemAudioStartedAt = nil
        micStartedAt = nil
        transcriptionJob = TranscriptionJob()
        briefingJob = nil
        eventSnapshot = event
        callIdentityKey = nil
        localCaptureEventID = nil
        audioCaptureNotice = nil
        let stamp = HalleDate.day(startedAt) + "-" + HalleDate.time(startedAt).replacingOccurrences(of: ":", with: "")
        slug = "\(stamp)-\(FilenameSanitizer.sanitize(event.title, maxBytes: 40))-\(id.uuidString)"
        // File it under the project straight away so a recording is never
        // stranded at the root if titling later fails. The descriptive rename
        // happens once there is a transcript to describe.
        folderPath = "\(RecordingFolderName.projectFolder(event.projectId))/\(slug)"
        contentTitle = nil
        importedAudio = nil
        accountImport = nil
        audioAvailable = nil
        audioPrunedAt = nil
        screenClips = nil
        mixdownFailedAt = nil
        detectedSpeechSeconds = nil
        recordingDurationSeconds = nil
        additionalMicSegments = nil
        additionalSystemAudioSegments = nil
        mergedFromLocalEventID = nil
        originalUnlinkedTitle = nil
        originalUnlinkedStartAt = nil
        pendingScheduledMeetingLink = nil
    }

    func save() { save(in: AppPaths.recordingsDir) }

    /// The same best-effort write under an explicit recordings root.
    func save(in recordingsRoot: URL) {
        do {
            try persist(in: recordingsRoot)
        } catch {
            Log.rec.error("session save failed for \(id.uuidString, privacy: .public): \(error, privacy: .public)")
        }
    }

    func persist() throws {
        try persist(in: AppPaths.recordingsDir)
    }

    func persist(in recordingsRoot: URL) throws {
        let folder = folderURL(in: recordingsRoot)
        let file = folder.appendingPathComponent("session.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try JSONEncoder().encode(self).write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// Additional audio segment captured after a mid-recording device/route change
/// or tap stall, so earlier audio is preserved untouched and the mixdown
/// stitches every segment at its timeline offset.
struct AudioTrackSegment: Codable, Equatable {
    var fileName: String
    var startedAt: Date
}

/// Where an imported recording came from. `sha256` is the digest of the
/// original file's bytes and is what makes a second import of the same file a
/// no-op. `originalFileName` is the name the file had when it was imported;
/// `libraryOriginalFileName` names a verbatim copy kept beside a converted
/// `micFileName` when the format needed converting for transcription.
struct ImportedAudioSource: Codable, Equatable {
    var originalFileName: String
    var sha256: String
    var importedAt: Date
    var libraryOriginalFileName: String?
    /// The `project` named by the sidecar, kept even when no Mac project
    /// matched so the user can see what was asked for.
    var requestedProject: String?
    var usedSidecar: Bool?
}

/// Where a transcript delivered by the cloud account service came from
/// (ADR 0009 §11). `accountPartition` is the same origin-and-user partition
/// `AccountCalendarCache` files its caches under, so a deletion arriving for
/// one account can never be matched against a session imported from another.
/// `audioSHA256` is the digest the service recorded for the uploaded file; it
/// is what lets an account transcript and an *Import Audio Files…* session of
/// the same bytes be recognised as one recording rather than imported twice.
struct AccountImportSource: Codable, Equatable {
    var accountPartition: String
    var meetingID: String
    var recordingID: String
    /// The transcription provider the service named, when it named one. Also
    /// the label shown beside the session, the way an imported file shows the
    /// name it was imported from.
    var provider: String?
    var audioSHA256: String?
    var importedAt: Date
    /// Stamped when the owner was told the recording had been deleted on the
    /// account and chose to keep this local copy, so it is never asked about,
    /// re-linked or re-imported again (ADR 0009 §10).
    var deletedOnAccountAt: Date?
}
