import Foundation

struct TranscriptSegment: Codable, Hashable {
    var start: TimeInterval      // offset from recording start (chunk offset applied)
    var duration: TimeInterval
    var text: String
    var track: String            // "mic" | "system"
    /// Deepgram diarization is anonymous. A speaker label is evidence about a
    /// voice cluster, never a person's identity.
    var speaker: Int? = nil
    var speakerConfidence: Double? = nil

    var displaySpeakerNumber: Int? {
        guard let speaker, speaker >= 0, speaker < Int.max else { return nil }
        return speaker + 1
    }
}

struct TranscriptWord: Codable, Hashable {
    var word: String
    var punctuatedWord: String?
    var start: TimeInterval
    var end: TimeInterval
    var confidence: Double?
    var speaker: Int?
    var speakerConfidence: Double?
}

struct TranscriptProviderMetadata: Codable, Hashable {
    var provider: String
    var model: String
    var requestID: String?
    var createdAt: Date
    var audioSHA256: String
    var optionsFingerprint: String
    var rawResponseFileName: String?
    /// True when this transcript was normalized from a locally cached response
    /// instead of a new paid request. Optional so older transcripts still decode.
    var reusedCachedResponse: Bool? = nil
    /// Which Deepgram account paid for this transcript: "primary" or "fallback".
    /// Recorded so a switch is auditable after the fact, not just at alert time.
    var credential: String? = nil
}

struct Transcript: Codable {
    var sessionID: UUID
    var localeUsed: String
    var segments: [TranscriptSegment]
    var status: TranscriptStatus
    var source: String           // "sfspeech-on-device"
    var words: [TranscriptWord]? = nil
    var providerMetadata: TranscriptProviderMetadata? = nil

    /// Readable copy/export with stable anonymous voice labels and time offsets.
    /// Keep plainText separate for language-model input and classification.
    var speakerLabeledText: String {
        segments.map { segment in
            let seconds = segment.start.isFinite ? Int(max(0, min(segment.start, 35_999_999))) : 0
            let timestamp = String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
            let label = segment.displaySpeakerNumber.map { "Speaker \($0)" }
                ?? (segment.track == "mic" ? "Microphone" : "Audio")
            return "[\(timestamp)] \(label): \(segment.text)"
        }.joined(separator: "\n\n")
    }

    var plainText: String {
        segments.map(\.text).joined(separator: " ")
    }

    /// `transcript.json`, with the screen-recording notice as its **first** key
    /// (ADR 0011 D6). An agent that globs for transcripts opens this file and
    /// nothing else, and a long transcript may be truncated before its tail is
    /// ever read — so the notice has to be at the top, not merely present.
    ///
    /// The ordering is done by splicing bytes rather than by a custom
    /// `encode(to:)`: `JSONEncoder`'s keyed container is dictionary-backed, so
    /// the order keys are encoded in is not the order they are written in, and
    /// `.sortedKeys` would sort the notice down behind `providerMetadata`.
    /// Splicing is the only way to *pin* the position.
    ///
    /// Nothing here changes decoding. The key is not a property of `Transcript`
    /// and `JSONDecoder` ignores keys it does not know, so a file written by
    /// this build decodes on an older one and a file written by an older build
    /// decodes here. The notice is re-rendered from the session at every save,
    /// never round-tripped from the file, so it cannot go stale.
    ///
    /// `notice == nil` — a meeting with no video — writes exactly what this
    /// build would have written before the feature existed.
    static func encoded(_ transcript: Transcript, screenRecordingNotice notice: String?) throws -> Data {
        let body = try JSONEncoder().encode(transcript)
        guard let notice else { return body }
        guard body.first == UInt8(ascii: "{") else { return body }
        let key = try JSONEncoder().encode(ScreenRecordingNotice.transcriptJSONKey)
        let value = try JSONEncoder().encode(notice)
        var out = Data([UInt8(ascii: "{")])
        out.append(key)
        out.append(UInt8(ascii: ":"))
        out.append(value)
        // `{}` would otherwise become `{"…":"…",}`. A transcript always has
        // keys, but the splice must not depend on that.
        if body.count > 2 { out.append(UInt8(ascii: ",")) }
        out.append(body.dropFirst())
        return out
    }
}
