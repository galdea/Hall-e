import Foundation

/// Platform-agnostic port for recoverable discard of genuinely empty recordings.
///
/// Each platform binds this contract to its native recoverable bin:
/// - macOS: `MacOSTrashDiscardPort` (`FileManager.default.trashItem`)
/// - Windows: Recycle Bin (`SHFileOperation` / `IFileOperation`)
/// - Android / iOS: internal `DiscardedRecordings/` bin with 7-day TTL
///
/// See `docs/invariants/EMPTY_RECORDING_DISCARD.md` for the cross-platform contract.
protocol EmptyRecordingDiscardPort: Sendable {
    func discard(sessionDirectory: URL, noteURL: URL?) throws
}

/// macOS recoverable discard adapter backed by the system Trash.
struct MacOSTrashDiscardPort: EmptyRecordingDiscardPort {
    func discard(sessionDirectory: URL, noteURL: URL?) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: sessionDirectory.path) {
            try fm.trashItem(at: sessionDirectory, resultingItemURL: nil)
        }
        if let noteURL, fm.fileExists(atPath: noteURL.path) {
            try fm.trashItem(at: noteURL, resultingItemURL: nil)
        }
    }
}

/// Outcome of the double-lock empty-recording evaluation (acoustic telemetry + transcript).
enum EmptyRecordingVerdict: Equatable, Sendable {
    case keep
    case discardEmpty(reason: String)
    case suspectedTranscriptionFailure(reason: String)
}

/// Live speech telemetry accumulator feeding `RecordingSession.detectedSpeechSeconds`.
///
/// Classifier-first: when a source's SoundAnalysis voice classifier has a verdict,
/// that verdict wins over raw level, so a loud non-speech sound (a WhatsApp ring,
/// beeps, music) above `-45 dB` is NOT counted as speech. Raw level (`> -45 dB`)
/// is only used as a fallback for a source whose classifier never produced a
/// verdict during the whole capture (unavailable or failed). Ticks where the
/// classifier was momentarily unknown (warm-up/settling, stale results) on a
/// source that *does* report elsewhere in the session are ignored, so the warm-up
/// window cannot inflate a missed-call ring past the 5 s safety lock.
struct SpeechActivityMeter: Equatable, Sendable {
    static let audibleThresholdDB: Float = -45

    private(set) var classifiedSpeechSeconds: Double = 0
    private var micOnlyFallbackSeconds: Double = 0
    private var systemOnlyFallbackSeconds: Double = 0
    private var bothFallbackSeconds: Double = 0
    private(set) var micClassifierReported = false
    private(set) var systemClassifierReported = false

    init() {}

    /// Records one monitoring tick.
    /// - Parameters:
    ///   - micClassified: microphone classifier verdict (`nil` = unavailable/unknown).
    ///   - micPowerDB: microphone average power (non-finite = no signal).
    ///   - systemClassified: system-audio classifier verdict (`nil` = unavailable/unknown).
    ///   - systemPowerDB: system-audio power, or `nil` when there is no system track.
    mutating func observe(micClassified: Bool?,
                          micPowerDB: Float,
                          systemClassified: Bool? = nil,
                          systemPowerDB: Float? = nil,
                          tick: Double = 1) {
        if micClassified != nil { micClassifierReported = true }
        if systemClassified != nil { systemClassifierReported = true }
        if micClassified == true || systemClassified == true {
            classifiedSpeechSeconds += tick
            return
        }
        let micFallback = micClassified == nil && Self.isAudible(micPowerDB)
        let systemFallback = systemClassified == nil && Self.isAudible(systemPowerDB)
        switch (micFallback, systemFallback) {
        case (true, true): bothFallbackSeconds += tick
        case (true, false): micOnlyFallbackSeconds += tick
        case (false, true): systemOnlyFallbackSeconds += tick
        case (false, false): break
        }
    }

    /// Seconds of detected speech: classifier speech plus level-only ticks from
    /// sources whose classifier never reported during the capture.
    var detectedSpeechSeconds: Double {
        var total = classifiedSpeechSeconds
        if !micClassifierReported { total += micOnlyFallbackSeconds }
        if !systemClassifierReported { total += systemOnlyFallbackSeconds }
        if !micClassifierReported || !systemClassifierReported { total += bothFallbackSeconds }
        return total
    }

    private static func isAudible(_ powerDB: Float?) -> Bool {
        guard let powerDB, powerDB.isFinite else { return false }
        return powerDB > audibleThresholdDB
    }
}

/// Pure, platform-agnostic double-lock evaluator that distinguishes genuinely
/// empty calls/recordings from transcription failures.
///
/// Contract: `docs/invariants/EMPTY_RECORDING_DISCARD.md`.
enum EmptyRecordingGuard {
    static let maxDiscardableSpokenWords = 3
    static let safetySpeechThresholdSeconds: Double = 5.0
    static let maxDiscardableDurationSeconds: Double = 90.0
    static let safetyLongDurationThresholdSeconds: Double = 180.0

    static var suspectedFailureMessage: String {
        PublicUICopy.text(
            "Audio with speech detected, but transcript came back empty. Audio preserved — retry transcription.",
            "Se detectó voz o audio largo, pero la transcripción llegó vacía. Audio preservado: reintenta transcribir."
        )
    }

    /// Counts real spoken words in `transcript`, ignoring non-verbal sound tags
    /// such as `(ringing)`, `[silencio]`, `[música]`, `{applause}` and standalone punctuation.
    static func spokenWordCount(in transcript: Transcript) -> Int {
        spokenWordCount(in: transcript.plainText)
    }

    static func spokenWordCount(in text: String) -> Int {
        let withoutTags = text.replacingOccurrences(
            of: #"\([^)]*\)|\[[^\]]*\]|\{[^}]*\}"#,
            with: " ",
            options: .regularExpression
        )
        let separators = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "'’-")))
            .union(.symbols)
        let tokens = withoutTags.components(separatedBy: separators)
        return tokens.reduce(into: 0) { count, raw in
            let trimmed = raw.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if trimmed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                count += 1
            }
        }
    }

    /// Fallback duration when `session.recordingDurationSeconds` was not stamped
    /// (for example, legacy sessions or imported files).
    static func sessionDurationFallback(for session: RecordingSession, transcript: Transcript? = nil) -> Double {
        if let endedAt = session.endedAt {
            let start = session.micStartedAt ?? session.startedAt
            let elapsed = endedAt.timeIntervalSince(start)
            if elapsed.isFinite && elapsed > 0 {
                return elapsed
            }
        }
        if let transcript,
           let maxEnd = transcript.segments.map({ $0.start + $0.duration }).max(),
           maxEnd.isFinite && maxEnd > 0 {
            return maxEnd
        }
        return 0
    }

    /// Evaluates whether a completed recording should be kept, discarded as empty,
    /// or flagged as a suspected transcription failure (preserving audio).
    static func evaluate(
        session: RecordingSession,
        transcript: Transcript,
        hasUserNotes: Bool,
        hasScreenClips: Bool
    ) -> EmptyRecordingVerdict {
        guard session.transcriptStatus == .completed, !hasUserNotes, !hasScreenClips else {
            return .keep
        }

        let words = spokenWordCount(in: transcript)
        guard words <= maxDiscardableSpokenWords else {
            return .keep
        }

        let duration = session.recordingDurationSeconds
            ?? sessionDurationFallback(for: session, transcript: transcript)

        // Safety lock: never discard when live VAD heard >= 5 s of speech or duration >= 180 s.
        if (session.detectedSpeechSeconds ?? 0) >= safetySpeechThresholdSeconds
            || duration >= safetyLongDurationThresholdSeconds {
            let speechDesc = session.detectedSpeechSeconds.map { String(format: "%.1fs", $0) } ?? "unknown"
            return .suspectedTranscriptionFailure(
                reason: "words=\(words), speech=\(speechDesc), duration=\(String(format: "%.1fs", duration))"
            )
        }

        if let speech = session.detectedSpeechSeconds {
            if speech < safetySpeechThresholdSeconds && duration < maxDiscardableDurationSeconds {
                return .discardEmpty(
                    reason: "words=\(words), speech=\(String(format: "%.1fs", speech)), duration=\(String(format: "%.1fs", duration))"
                )
            }
            return .keep
        }

        // No live VAD telemetry: only discard when literally 0 spoken words and < 90 s.
        if words == 0 && duration < maxDiscardableDurationSeconds {
            return .discardEmpty(
                reason: "words=0, speech=nil, duration=\(String(format: "%.1fs", duration))"
            )
        }

        return .keep
    }

    /// Returns `true` if a Markdown meeting/call note contains user-written content
    /// beyond the empty Imba-Context template boilerplate. Fails closed on ambiguity.
    static func noteHasUserContent(_ markdown: String) -> Bool {
        var body = markdown
        // Strip YAML frontmatter block if present at the top of the file.
        if body.hasPrefix("---\n") || body.hasPrefix("---\r\n") {
            let lines = body.components(separatedBy: .newlines)
            if let closingIndex = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
                body = lines.dropFirst(closingIndex + 1).joined(separator: "\n")
            }
        }
        // Strip app-managed marker blocks entirely (their content, e.g. generated
        // links, is rewritten by merges and is never user-authored), then any
        // remaining HTML comments.
        body = body.replacingOccurrences(
            of: #"<!--\s*hall-e:([A-Za-z0-9_-]+):start\s*-->[\s\S]*?<!--\s*hall-e:\1:end\s*-->"#,
            with: "",
            options: .regularExpression
        )
        body = body.replacingOccurrences(of: #"<!--[\s\S]*?-->"#, with: "", options: .regularExpression)

        let boilerplateHeadings: Set<String> = [
            "## context",
            "## pre-meeting notes",
            "## screen recordings",
            "## transcript",
            "## summary",
            "## decisions",
            "## action items",
            "## follow-ups",
            "## links",
        ]
        let boilerplatePrefixes = [
            "- project:",
            "- calendar source:",
            "- attendees:",
            "- meeting link:",
            "- source:",
        ]

        var sawTitleHeading = false
        for rawLine in body.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if !sawTitleHeading, trimmed.hasPrefix("# ") {
                sawTitleHeading = true
                continue
            }
            let lower = trimmed.lowercased()
            if boilerplateHeadings.contains(lower) { continue }
            if boilerplatePrefixes.contains(where: { lower.hasPrefix($0) }) { continue }
            if trimmed == "-" || trimmed == "*" || trimmed == "- [ ]" { continue }
            return true
        }
        return false
    }
}
