import Foundation

/// Shared by the meeting controls and command boundary. A visible stale row
/// must not reset a queued job or turn an uncertain upload into a new request.
enum MeetingTranscriptionAction: Equatable {
    enum Block: Equatable {
        case noAudio, recording, processing, providerReview, textOnly, audioPruned
    }
    case transcribe
    case retranscribe
    case unavailable(Block)

    var isEnabled: Bool {
        if case .unavailable = self { return false }
        return true
    }

    static func evaluate(isFinished: Bool, hasAudio: Bool,
                         job: TranscriptionJob, isProcessing: Bool,
                         isTextOnly: Bool = false,
                         isAudioPruned: Bool = false) -> Self {
        guard isFinished else { return .unavailable(.recording) }
        // Audio that was automatically removed after transcription was confirmed
        // gets its own honest explanation so the user knows the transcript is
        // kept permanently and nothing went missing.
        guard !isAudioPruned else { return .unavailable(.audioPruned) }
        // Distinct from `noAudio`, which means "this meeting's audio is not
        // here": a text-only session never had any and never will, so the
        // explanation has to say that rather than imply something is missing.
        guard !isTextOnly else { return .unavailable(.textOnly) }
        guard hasAudio else { return .unavailable(.noAudio) }
        guard !isProcessing, job.status != .running else { return .unavailable(.processing) }
        guard job.status != .ambiguousBilling,
              !CloudFallbackPolicy.requiresReview(job.cloud) else { return .unavailable(.providerReview) }
        return job.status == .completed ? .retranscribe : .transcribe
    }

    static func forSession(_ session: RecordingSession?, isProcessing: Bool) -> Self {
        guard let session else { return .unavailable(.noAudio) }
        return evaluate(isFinished: session.isFinished, hasAudio: session.hasPlayableAudio,
                        job: session.transcriptionJob ?? .legacy(status: session.transcriptStatus),
                        isProcessing: isProcessing || session.transcriptStatus == .inProgress,
                        isTextOnly: session.isTextOnly,
                        isAudioPruned: session.wasAudioPruned)
    }

    var title: String {
        switch self {
        case .retranscribe: PublicUICopy.text("Re-transcribe", "Volver a transcribir")
        case .unavailable(.processing): PublicUICopy.text("Transcribing…", "Transcribiendo…")
        default: PublicUICopy.text("Transcribe", "Transcribir")
        }
    }

    var help: String {
        switch self {
        case .transcribe:
            PublicUICopy.text("Transcribe the saved recording using your current settings.",
                              "Transcribir la grabación guardada con tu configuración actual.")
        case .retranscribe:
            PublicUICopy.text("Confirm before generating a new transcript. The current transcript is kept until its replacement is ready.",
                              "Confirma antes de generar otra transcripción. La actual se conserva hasta que la nueva esté lista.")
        case .unavailable(.noAudio):
            PublicUICopy.text("No saved audio is available for this meeting.",
                              "No hay audio guardado disponible para esta reunión.")
        case .unavailable(.textOnly):
            PublicUICopy.text("This transcript arrived without audio, so it cannot be transcribed again.",
                              "Esta transcripción llegó sin audio, así que no se puede volver a transcribir.")
        case .unavailable(.audioPruned):
            PublicUICopy.text("Audio was automatically removed after transcription. Your transcript is kept permanently.",
                              "El audio se eliminó automáticamente tras la transcripción. Tu transcripción se conserva permanentemente.")
        case .unavailable(.recording):
            PublicUICopy.text("Finish the recording before transcribing it.",
                              "Termina la grabación antes de transcribirla.")
        case .unavailable(.processing):
            PublicUICopy.text("This recording is already queued or being transcribed.",
                              "Esta grabación ya está en cola o se está transcribiendo.")
        case .unavailable(.providerReview):
            PublicUICopy.text("Review the uncertain provider submission in Transcript before retrying.",
                              "Revisa el envío pendiente de confirmar en Transcripción antes de reintentarlo.")
        }
    }
}

/// Claims synchronously, before a worker Task starts, so two menu/toolbar clicks
/// cannot reset or queue the same recording during the async handoff.
struct MeetingTranscriptionRequestGate {
    private var requests = Set<UUID>()

    func contains(_ sessionID: UUID) -> Bool { requests.contains(sessionID) }

    mutating func begin(_ sessionID: UUID, action: MeetingTranscriptionAction,
                        confirmedRetranscription: Bool) -> Bool {
        guard action.isEnabled,
              action != .retranscribe || confirmedRetranscription else { return false }
        return requests.insert(sessionID).inserted
    }

    mutating func finish(_ sessionID: UUID) { requests.remove(sessionID) }
}
