import Foundation

/// Feature flag for the additive HAL-13 durable capture -> evidence pipeline.
/// Production default is ON unless explicitly disabled via environment or UserDefaults.
enum ImbaDurablePipelineFlag {
    static let defaultsKey = "imbaDurablePipelineEnabled"
    static let envKey = "IMBA_DURABLE_PIPELINE_ENABLED"

    static func isEnabled(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let raw = environment[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
            if raw == "0" || raw == "false" || raw == "off" || raw == "no" {
                return false
            }
            return raw == "1" || raw == "true" || raw == "on" || raw == "yes"
        }
        if let explicit = defaults.object(forKey: defaultsKey) as? Bool {
            return explicit
        }
        return true
    }
}

/// Target English transcription engine policy on macOS (Speechmatics or Apple Dictation, not Apple Speech default).
/// Advisory/target selection only; does not alter production provider defaults unless opted in.
enum MacEnglishTranscriptionTarget: String, Codable, Equatable, Sendable {
    case speechmatics
    case appleDictation = "apple_dictation"
}

enum DurablePipelineTranscriptionPolicy {
    static func targetEnglishEngine(preferCloud: Bool, speechmaticsReady: Bool) -> MacEnglishTranscriptionTarget {
        (preferCloud && speechmaticsReady) ? .speechmatics : .appleDictation
    }
}

struct MediaTrackRef: Codable, Equatable, Sendable {
    var trackId: String
    var kind: String
    var relativePath: String
    var startOffsetSeconds: TimeInterval
    var durationSeconds: TimeInterval
    var sha256: String?
}

struct ScreenClipRef: Codable, Equatable, Sendable {
    var clipId: String
    var relativePath: String?
    var startOffsetSeconds: TimeInterval?
    var durationSeconds: TimeInterval?
    var status: String // "finalized" | "failed"
}

struct CaptureFinalized: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var sessionId: UUID
    var deviceId: String
    var schemaVersion: Int
    var audioTracks: [MediaTrackRef]
    var screenClips: [ScreenClipRef]

    init(
        sessionId: UUID,
        deviceId: String,
        schemaVersion: Int = Self.currentSchemaVersion,
        audioTracks: [MediaTrackRef],
        screenClips: [ScreenClipRef]
    ) {
        self.sessionId = sessionId
        self.deviceId = deviceId
        self.schemaVersion = schemaVersion
        self.audioTracks = audioTracks
        self.screenClips = screenClips
    }

    /// A failed screen clip never invalidates usable captured audio tracks.
    var hasUsableAudio: Bool { !audioTracks.isEmpty }
}

enum DurablePipelineStage: String, Codable, Equatable, Sendable {
    case captured
    case transcribed
    case synthesizing
    case mdPending = "md_pending"
    case draft
    case reviewed
    case indexed
}

struct DurablePipelineCheckpoint: Codable, Equatable, Sendable {
    var scopeId: String
    var sessionId: UUID
    var schemaVersion: Int
    var stage: DurablePipelineStage
    var inputRevision: Int
    var completedIdempotencyKeys: [String]
    var capture: CaptureFinalized
    var transcriptText: String?
    var draftMarkdown: String?
    var reviewApproved: Bool
    var finalMarkdownPath: String?
    var indexedRevision: Int?
    var lastError: String?

    /// `.reviewed` with no final `.md` means the review was approved but
    /// `finalizeMarkdownAndIndex` failed afterwards (an unwritable transcripts
    /// root, for instance). The draft is still on disk and finalization is
    /// idempotent, so this is recoverable: the review card keeps offering the
    /// save instead of rendering nothing and stranding the note.
    var needsFinalizationRetry: Bool {
        stage == .reviewed && finalMarkdownPath == nil
    }

    static func stageKey(scopeId: String, sessionId: UUID, stage: DurablePipelineStage, inputRevision: Int) -> String {
        "\(scopeId)/\(sessionId.uuidString.lowercased())/\(stage.rawValue)/\(inputRevision)"
    }
}

enum DurablePipelineError: Error, LocalizedError, Equatable {
    case emptyAudioTracks
    case synthesisFailedPreservedTranscript(String)
    case reviewRequiredBeforeFinalMarkdown

    var errorDescription: String? {
        switch self {
        case .emptyAudioTracks:
            return "No audio tracks were captured for this session."
        case .synthesisFailedPreservedTranscript(let detail):
            return "The summary failed (\(detail)). Your transcript was saved."
        case .reviewRequiredBeforeFinalMarkdown:
            return "Review the note before it is saved."
        }
    }
}

/// Resumable, idempotent, single-writer-per-session pipeline coordinator for HAL-13.
actor DurablePipelineCoordinator {
    private let rootDirectory: URL
    private let scopeId: String
    private var activeSessionIds: Set<UUID> = []

    init(rootDirectory: URL, scopeId: String = "local") {
        self.rootDirectory = rootDirectory
        self.scopeId = scopeId
    }

    func checkpointURL(for sessionId: UUID) -> URL {
        rootDirectory
            .appendingPathComponent(sessionId.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent("pipeline-checkpoint.json")
    }

    func loadCheckpoint(sessionId: UUID) -> DurablePipelineCheckpoint? {
        let url = checkpointURL(for: sessionId)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DurablePipelineCheckpoint.self, from: data)
    }

    private func saveCheckpoint(_ checkpoint: DurablePipelineCheckpoint) throws {
        let url = checkpointURL(for: checkpoint.sessionId)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(checkpoint)
        try data.write(to: url, options: [.atomic])
    }

    func recordCaptureFinalized(_ capture: CaptureFinalized, inputRevision: Int = 1) throws -> DurablePipelineCheckpoint {
        guard capture.hasUsableAudio else { throw DurablePipelineError.emptyAudioTracks }
        if let existing = loadCheckpoint(sessionId: capture.sessionId) {
            return existing
        }
        let key = DurablePipelineCheckpoint.stageKey(
            scopeId: scopeId,
            sessionId: capture.sessionId,
            stage: .captured,
            inputRevision: inputRevision
        )
        let checkpoint = DurablePipelineCheckpoint(
            scopeId: scopeId,
            sessionId: capture.sessionId,
            schemaVersion: capture.schemaVersion,
            stage: .captured,
            inputRevision: inputRevision,
            completedIdempotencyKeys: [key],
            capture: capture,
            transcriptText: nil,
            draftMarkdown: nil,
            reviewApproved: false,
            finalMarkdownPath: nil,
            indexedRevision: nil,
            lastError: nil
        )
        try saveCheckpoint(checkpoint)
        return checkpoint
    }

    func runUntilReview(
        sessionId: UUID,
        transcribe: @Sendable (CaptureFinalized) async throws -> String,
        synthesize: @Sendable (String) async throws -> String
    ) async throws -> DurablePipelineCheckpoint {
        guard activeSessionIds.insert(sessionId).inserted else {
            if let current = loadCheckpoint(sessionId: sessionId) { return current }
            throw DurablePipelineError.emptyAudioTracks
        }
        defer { activeSessionIds.remove(sessionId) }

        guard var checkpoint = loadCheckpoint(sessionId: sessionId) else {
            throw DurablePipelineError.emptyAudioTracks
        }

        let transcribeKey = DurablePipelineCheckpoint.stageKey(
            scopeId: scopeId,
            sessionId: sessionId,
            stage: .transcribed,
            inputRevision: checkpoint.inputRevision
        )
        if !checkpoint.completedIdempotencyKeys.contains(transcribeKey) {
            let text = try await transcribe(checkpoint.capture)
            checkpoint.transcriptText = text
            checkpoint.stage = .transcribed
            checkpoint.completedIdempotencyKeys.append(transcribeKey)
            checkpoint.lastError = nil
            try saveCheckpoint(checkpoint)
        }

        guard let transcript = checkpoint.transcriptText, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DurablePipelineError.emptyAudioTracks
        }

        let draftKey = DurablePipelineCheckpoint.stageKey(
            scopeId: scopeId,
            sessionId: sessionId,
            stage: .draft,
            inputRevision: checkpoint.inputRevision
        )
        if !checkpoint.completedIdempotencyKeys.contains(draftKey) {
            checkpoint.stage = .synthesizing
            try saveCheckpoint(checkpoint)
            do {
                let synthesized = try await synthesize(transcript)
                let trimmed = synthesized.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw DurablePipelineError.synthesisFailedPreservedTranscript("empty_synthesis")
                }
                checkpoint.draftMarkdown = synthesized
                checkpoint.stage = .draft
                checkpoint.completedIdempotencyKeys.append(draftKey)
                checkpoint.lastError = nil
                try saveCheckpoint(checkpoint)
            } catch {
                // Preserve transcript durably and mark MD pending; never write an empty final MD.
                checkpoint.stage = .mdPending
                checkpoint.lastError = error.localizedDescription
                try saveCheckpoint(checkpoint)
                throw DurablePipelineError.synthesisFailedPreservedTranscript(error.localizedDescription)
            }
        }

        return checkpoint
    }

    func approveReview(sessionId: UUID, editedMarkdown: String? = nil) throws -> DurablePipelineCheckpoint {
        guard var checkpoint = loadCheckpoint(sessionId: sessionId) else {
            throw DurablePipelineError.emptyAudioTracks
        }
        if let editedMarkdown, !editedMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            checkpoint.draftMarkdown = editedMarkdown
        }
        guard let draft = checkpoint.draftMarkdown, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DurablePipelineError.reviewRequiredBeforeFinalMarkdown
        }
        checkpoint.reviewApproved = true
        checkpoint.stage = .reviewed
        let reviewKey = DurablePipelineCheckpoint.stageKey(
            scopeId: scopeId,
            sessionId: sessionId,
            stage: .reviewed,
            inputRevision: checkpoint.inputRevision
        )
        if !checkpoint.completedIdempotencyKeys.contains(reviewKey) {
            checkpoint.completedIdempotencyKeys.append(reviewKey)
        }
        try saveCheckpoint(checkpoint)
        return checkpoint
    }

    /// Single-writer finalization into Meeting MD + index update after explicit review.
    func finalizeMarkdownAndIndex(
        sessionId: UUID,
        writeMarkdown: @Sendable (UUID, String) throws -> URL,
        updateIndex: @Sendable (UUID, Int) async throws -> Void
    ) async throws -> DurablePipelineCheckpoint {
        guard activeSessionIds.insert(sessionId).inserted else {
            if let current = loadCheckpoint(sessionId: sessionId) { return current }
            throw DurablePipelineError.emptyAudioTracks
        }
        defer { activeSessionIds.remove(sessionId) }

        guard var checkpoint = loadCheckpoint(sessionId: sessionId) else {
            throw DurablePipelineError.emptyAudioTracks
        }
        guard checkpoint.reviewApproved, let draft = checkpoint.draftMarkdown,
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DurablePipelineError.reviewRequiredBeforeFinalMarkdown
        }

        let indexKey = DurablePipelineCheckpoint.stageKey(
            scopeId: scopeId,
            sessionId: sessionId,
            stage: .indexed,
            inputRevision: checkpoint.inputRevision
        )
        if checkpoint.completedIdempotencyKeys.contains(indexKey), checkpoint.finalMarkdownPath != nil {
            return checkpoint
        }

        let writtenURL = try writeMarkdown(sessionId, draft)
        try await updateIndex(sessionId, checkpoint.inputRevision)

        checkpoint.finalMarkdownPath = writtenURL.path
        checkpoint.indexedRevision = checkpoint.inputRevision
        checkpoint.stage = .indexed
        checkpoint.completedIdempotencyKeys.append(indexKey)
        try saveCheckpoint(checkpoint)
        return checkpoint
    }
}
