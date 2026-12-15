import Foundation

/// Pure routing inputs: no Keychain, preferences, network, or spend side effects.
enum CloudFallbackPolicy {
    struct Availability: Equatable {
        var accountCloudAvailable = false
        var elevenLabsConfigured = false
        var elevenLabsConsented = false
        var deepgramConfigured = false
        var deepgramConsented = false
        var speechmaticsConfigured = false
        var speechmaticsConsented = false

        var elevenLabsAvailable: Bool { elevenLabsConfigured && elevenLabsConsented }
        var deepgramAvailable: Bool { deepgramConfigured && deepgramConsented }
        var speechmaticsAvailable: Bool { speechmaticsConfigured && speechmaticsConsented }
    }

    /// An accepted Speechmatics job can be retrieved safely, and Imba-Context Account
    /// uploads are idempotent by `(meetingId, recordingId, sha256)` on Coordinator.
    /// An upload without a definite outcome to a BYO provider must be reviewed
    /// before any new provider submission.
    static func requiresReview(_ checkpoint: CloudTranscriptionJob?) -> Bool {
        guard let checkpoint else { return false }
        if checkpoint.provider == .halleAccount { return false }
        if checkpoint.provider == .speechmatics, checkpoint.providerJobID != nil { return false }
        return checkpoint.state == .ambiguousBilling
            || checkpoint.state == .uploading
            || checkpoint.state == .awaitingResponse
            || checkpoint.phase == .submitting
            || checkpoint.phase == .ambiguousSubmission
    }

    static func hasStartedAccountCloudJob(_ checkpoint: CloudTranscriptionJob?) -> Bool {
        guard let checkpoint, checkpoint.provider == .halleAccount else { return false }
        return checkpoint.providerJobID != nil
            || checkpoint.state == .awaitingResponse
            || checkpoint.phase == .polling
            || checkpoint.phase == .completed
    }

    static func isPreTranscriptionErrorCode(_ code: String?) -> Bool {
        guard let code else { return false }
        return [
            "provider_not_allowed",
            "no_allowed_provider",
            "account_transcription_unavailable",
            "direct_transcription_disabled",
            "direct_transcribe_disabled",
            "direct_cloud_transcription_disabled",
            "cloud_transcription_disabled",
            "transcription_disabled",
            "feature_disabled",
            "direct_audio_too_large",
            "audio_too_large",
            // Coordinator refuses on the monthly beta cap before it writes a
            // usage row or calls a provider, so nothing was started — and the
            // cap cannot clear before next month, so a retry is pointless.
            "beta_monthly_quota_exceeded",
        ].contains(code)
    }

    static func isPreTranscriptionAccountCloudError(_ error: Error) -> Bool {
        if let accountError = error as? AccountCloudTranscriptionError {
            switch accountError {
            case .noAllowedProvider, .accountTranscriptionUnavailable, .directAudioTooLarge, .audioTooLarge, .sessionUnavailable:
                return true
            // A manifest conflict proves the server already holds a row for
            // this recording and may be transcribing it. Submitting the same
            // audio to a BYO provider would transcribe and bill it twice.
            case .missingAudio, .incompleteMix, .manifestConflict:
                return false
            }
        }
        if case AccountAgendaError.response(let status, let code) = error {
            if status == 400 || status == 403, code == "provider_not_allowed" { return true }
            if status == 429, code == "beta_monthly_quota_exceeded" { return true }
        }
        return false
    }

    static func isElevenLabsFallbackEligible(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return false
        }
        if error is CocoaError || nsError.domain == NSPOSIXErrorDomain {
            return false
        }
        if let elError = error as? ElevenLabsError {
            return elError.isRecoverableProviderFailure
        }
        if let urlError = error as? URLError {
            let nonProviderCodes: Set<URLError.Code> = [
                .cancelled,
                .fileDoesNotExist,
                .noPermissionsToReadFile,
                .cannotOpenFile,
                .badURL,
                .unsupportedURL,
            ]
            return !nonProviderCodes.contains(urlError.code)
        }
        return false
    }

    static func isElevenLabsRecoverableCheckpoint(_ checkpoint: CloudTranscriptionJob) -> Bool {
        guard checkpoint.provider == .elevenlabs, !requiresReview(checkpoint) else { return false }
        if checkpoint.state == .consentBlocked || checkpoint.lastErrorCode == "missing_api_key" {
            return true
        }
        if checkpoint.state == .retryableFailure {
            return true
        }
        if checkpoint.state == .actionRequired {
            if checkpoint.lastErrorCode == "spend_limit_exceeded"
                || checkpoint.lastErrorCode == "invalid_audio_file" {
                return false
            }
            return true
        }
        return false
    }

    /// Called after Deepgram's own credential failover has finished, when
    /// ElevenLabs fails with a provider-side error, or when Account Cloud fails
    /// before starting a server-side transcription job.
    /// `isUserInitiatedImport` marks a session that came from *Import Audio
    /// Files…*: the cost sheet quoted US$0.00 for the account cloud, so routing
    /// a long batch to a paid BYO provider would bill the user for something
    /// they never confirmed. Those failures are surfaced instead.
    static func fallback(preference: TranscriptionEnginePreference,
                         failedEngine: SolvedTranscriptionEngine,
                         error: Error,
                         availability: Availability,
                         checkpoint: CloudTranscriptionJob? = nil,
                         language: TranscriptionLanguagePreference = .auto,
                         isUserInitiatedImport: Bool = false) -> SolvedTranscriptionEngine? {
        guard preference == .auto, !requiresReview(checkpoint) else { return nil }
        switch failedEngine {
        case .elevenlabs:
            guard availability.speechmaticsAvailable,
                  checkpoint?.provider != .speechmatics,
                  isElevenLabsFallbackEligible(error) else { return nil }
            return .speechmatics
        case .deepgram:
            guard availability.speechmaticsAvailable,
                  checkpoint?.provider != .speechmatics,
                  let error = error as? DeepgramError,
                  case .creditExhausted = error else { return nil }
            return .speechmatics
        case .accountCloud:
            guard !isUserInitiatedImport,
                  !hasStartedAccountCloudJob(checkpoint),
                  isPreTranscriptionAccountCloudError(error) else { return nil }
            if availability.elevenLabsAvailable { return .elevenlabs }
            if availability.deepgramAvailable { return .deepgram }
            if availability.speechmaticsAvailable { return .speechmatics }
            return .sfSpeech(language: language.sfSpeechCode)
        case .speechmatics, .sfSpeech:
            return nil
        }
    }
}
