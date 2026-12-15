import Foundation
import Testing
@testable import HallE

struct CloudFallbackPolicyTests {
    private let ready = CloudFallbackPolicy.Availability(
        deepgramConfigured: true, deepgramConsented: true,
        speechmaticsConfigured: true, speechmaticsConsented: true)

    private func checkpoint(provider: CloudTranscriptionProvider? = nil,
                            state: CloudTranscriptionState = .actionRequired,
                            phase: CloudTranscriptionPhase? = nil,
                            jobID: String? = nil) -> CloudTranscriptionJob {
        .init(state: state, requestFingerprint: "test", estimatedCostUSD: 0,
              updatedAt: Date(timeIntervalSince1970: 0), provider: provider,
              phase: phase, providerJobID: jobID)
    }

    @Test func automaticSelectionRequiresEachProvidersOwnConfigurationAndConsent() {
        for dgKey in [false, true] {
            for dgConsent in [false, true] {
                for smConfiguration in [false, true] {
                    for smConsent in [false, true] {
                        let availability = CloudFallbackPolicy.Availability(
                            deepgramConfigured: dgKey, deepgramConsented: dgConsent,
                            speechmaticsConfigured: smConfiguration, speechmaticsConsented: smConsent)
                        let expected: SolvedTranscriptionEngine = dgKey && dgConsent ? .deepgram
                            : smConfiguration && smConsent ? .speechmatics : .sfSpeech(language: "es")
                        #expect(TranscriptionEngineResolver.resolve(
                            preference: .auto, language: .spanish, availability: availability) == expected)
                    }
                }
            }
        }
    }

    @Test func onlyDefiniteExhaustedCreditFallsBack() {
        #expect(CloudFallbackPolicy.fallback(
            preference: .auto, failedEngine: .deepgram,
            error: DeepgramError.creditExhausted("Trial credit exhausted"), availability: ready) == .speechmatics)
        let failures: [Error] = [
            DeepgramError.consentRequired, DeepgramError.missingAPIKey,
            DeepgramError.spendLimitExceeded(projected: 11, limit: 10),
            DeepgramError.actionRequired(status: 403, code: "forbidden"),
            DeepgramError.actionRequired(status: 402, code: nil),
            DeepgramError.ambiguousBilling("Lost response"),
            DeepgramError.retryable(status: nil, retryAfter: nil, message: "Upload unknown"),
            DeepgramError.retryable(status: 429, retryAfter: nil, message: "Rate limit"),
            DeepgramError.retryable(status: 503, retryAfter: nil, message: "Unavailable"),
            DeepgramError.invalidResponse("Invalid transcript"),
            URLError(.networkConnectionLost),
            CloudTranscriptionSpendError.limitExceeded(projected: 11, limit: 10),
            SpeechmaticsError.rejected("Rejected")
        ]
        for error in failures {
            #expect(CloudFallbackPolicy.fallback(preference: .auto, failedEngine: .deepgram,
                                                 error: error, availability: ready) == nil)
        }
    }

    @Test func preUploadSetupFailuresCanRecoverLocallyWithoutCloudConsent() {
        var missingKey = checkpoint(state: .actionRequired)
        missingKey.lastErrorCode = "missing_api_key"
        for saved in [checkpoint(state: .consentBlocked), missingKey] {
            #expect(TranscriptionEngineResolver.resolve(preference: .auto, language: .english,
                availability: .init(), checkpoint: saved) == .sfSpeech(language: "en"))
        }
        for state in [CloudTranscriptionState.retryableFailure, .actionRequired, .ambiguousBilling] {
            #expect(TranscriptionEngineResolver.resolve(preference: .auto, language: .english,
                availability: .init(), checkpoint: checkpoint(state: state)) == .deepgram)
        }
    }

    @Test func fallbackRequiresSpeechmaticsConfigurationAndConsent() {
        for configured in [false, true] {
            for consented in [false, true] {
                var availability = ready
                availability.speechmaticsConfigured = configured
                availability.speechmaticsConsented = consented
                #expect((CloudFallbackPolicy.fallback(
                    preference: .auto, failedEngine: .deepgram,
                    error: DeepgramError.creditExhausted("Exhausted"), availability: availability) != nil)
                    == (configured && consented))
            }
        }
    }

    @Test func explicitEnginesNeverFallbackOrChangeSelection() {
        for preference in [TranscriptionEnginePreference.deepgram, .speechmatics, .sfSpeech] {
            #expect(CloudFallbackPolicy.fallback(
                preference: preference, failedEngine: .deepgram,
                error: DeepgramError.creditExhausted("Exhausted"), availability: ready) == nil)
        }
        for availability in [ready, .init()] {
            #expect(TranscriptionEngineResolver.resolve(preference: .deepgram, language: .auto,
                                                        availability: availability) == .deepgram)
            #expect(TranscriptionEngineResolver.resolve(preference: .speechmatics, language: .auto,
                                                        availability: availability) == .speechmatics)
            #expect(TranscriptionEngineResolver.resolve(preference: .sfSpeech, language: .english,
                                                        availability: availability) == .sfSpeech(language: "en"))
        }
    }

    @Test func speechmaticsRetryCannotLoopBackToDeepgram() {
        let saved = checkpoint(provider: .speechmatics, state: .retryableFailure)
        #expect(TranscriptionEngineResolver.resolve(preference: .auto, language: .auto,
                                                    availability: ready, checkpoint: saved) == .speechmatics)
        #expect(CloudFallbackPolicy.fallback(
            preference: .auto, failedEngine: .speechmatics,
            error: DeepgramError.creditExhausted("Exhausted"), availability: ready) == nil)
        #expect(CloudFallbackPolicy.fallback(
            preference: .auto, failedEngine: .deepgram,
            error: DeepgramError.creditExhausted("Exhausted"), availability: ready,
            checkpoint: saved) == nil)
    }

    @Test func deepgramRetryDoesNotSwitchWhenItsConfigurationChanges() {
        let speechmaticsOnly = CloudFallbackPolicy.Availability(
            speechmaticsConfigured: true, speechmaticsConsented: true)
        let providers: [CloudTranscriptionProvider?] = [nil, .deepgram]
        for provider in providers {
            for state in [CloudTranscriptionState.retryableFailure, .actionRequired, .ambiguousBilling] {
                #expect(TranscriptionEngineResolver.resolve(
                    preference: .auto, language: .auto, availability: speechmaticsOnly,
                    checkpoint: checkpoint(provider: provider, state: state)) == .deepgram)
            }
        }
    }

    @Test func recordingBeforeSetupCanUseSpeechmaticsWhenConnectedLater() {
        let onlySpeechmatics = CloudFallbackPolicy.Availability(speechmaticsConfigured: true, speechmaticsConsented: true)
        var missingKey = checkpoint(state: .actionRequired)
        missingKey.lastErrorCode = "missing_api_key"
        for saved in [checkpoint(state: .consentBlocked), missingKey] {
            #expect(TranscriptionEngineResolver.resolve(preference: .auto, language: .auto,
                availability: onlySpeechmatics, checkpoint: saved) == .speechmatics)
            #expect(TranscriptionEngineResolver.resolve(preference: .deepgram, language: .auto,
                availability: onlySpeechmatics, checkpoint: saved) == .deepgram)
        }
    }

    @Test func unresolvedUploadsBlockNewSubmissions() {
        let unresolved = [
            checkpoint(state: .ambiguousBilling),
            checkpoint(state: .uploading),
            checkpoint(state: .awaitingResponse),
            checkpoint(provider: .speechmatics, phase: .submitting),
            checkpoint(provider: .speechmatics, phase: .ambiguousSubmission)
        ]
        for saved in unresolved {
            #expect(CloudFallbackPolicy.requiresReview(saved))
            #expect(CloudFallbackPolicy.fallback(
                preference: .auto, failedEngine: .deepgram,
                error: DeepgramError.creditExhausted("Exhausted"), availability: ready,
                checkpoint: saved) == nil)
        }
        #expect(!CloudFallbackPolicy.requiresReview(nil))
        #expect(!CloudFallbackPolicy.requiresReview(checkpoint()))
    }

    @Test func acceptedSpeechmaticsJobResumesEvenAfterEngineOrAvailabilityChanges() {
        let saved = checkpoint(provider: .speechmatics, state: .awaitingResponse,
                               phase: .polling, jobID: "durable-job")
        #expect(!CloudFallbackPolicy.requiresReview(saved))
        for preference in TranscriptionEnginePreference.allCases {
            #expect(TranscriptionEngineResolver.resolve(preference: preference, language: .auto,
                                                        availability: .init(), checkpoint: saved) == .speechmatics)
        }
    }

    @Test func accountCloudPreTranscriptionFailuresFallbackToBYOInOrderBeforeLocal() {
        let allBYO = CloudFallbackPolicy.Availability(
            accountCloudAvailable: true,
            elevenLabsConfigured: true, elevenLabsConsented: true,
            deepgramConfigured: true, deepgramConsented: true,
            speechmaticsConfigured: true, speechmaticsConsented: true
        )
        let deepgramAndSpeechmatics = CloudFallbackPolicy.Availability(
            accountCloudAvailable: true,
            elevenLabsConfigured: true, elevenLabsConsented: false,
            deepgramConfigured: true, deepgramConsented: true,
            speechmaticsConfigured: true, speechmaticsConsented: true
        )
        let speechmaticsOnly = CloudFallbackPolicy.Availability(
            accountCloudAvailable: true,
            speechmaticsConfigured: true, speechmaticsConsented: true
        )
        let localOnly = CloudFallbackPolicy.Availability(accountCloudAvailable: true)

        let preTranscriptionErrors: [Error] = [
            AccountCloudTranscriptionError.noAllowedProvider,
            AccountCloudTranscriptionError.accountTranscriptionUnavailable,
            AccountCloudTranscriptionError.directAudioTooLarge,
            AccountCloudTranscriptionError.audioTooLarge,
            AccountCloudTranscriptionError.sessionUnavailable,
            AccountAgendaError.response(400, "provider_not_allowed"),
        ]

        for error in preTranscriptionErrors {
            #expect(CloudFallbackPolicy.fallback(
                preference: .auto, failedEngine: .accountCloud, error: error,
                availability: allBYO, language: .spanish) == .elevenlabs)
            #expect(CloudFallbackPolicy.fallback(
                preference: .auto, failedEngine: .accountCloud, error: error,
                availability: deepgramAndSpeechmatics, language: .spanish) == .deepgram)
            #expect(CloudFallbackPolicy.fallback(
                preference: .auto, failedEngine: .accountCloud, error: error,
                availability: speechmaticsOnly, language: .spanish) == .speechmatics)
            #expect(CloudFallbackPolicy.fallback(
                preference: .auto, failedEngine: .accountCloud, error: error,
                availability: localOnly, language: .spanish) == .sfSpeech(language: "es"))
        }

        // Unsafe / post-submission / non-pre-transcription failures must NOT fall back.
        let unsafeOrRetryable: [Error] = [
            AccountCloudTranscriptionError.incompleteMix,
            AccountCloudTranscriptionError.missingAudio,
            URLError(.notConnectedToInternet),
            AccountAgendaError.response(500, "internal_error"),
            AccountAgendaError.response(429, "rate_limited"),
        ]
        for error in unsafeOrRetryable {
            #expect(CloudFallbackPolicy.fallback(
                preference: .auto, failedEngine: .accountCloud, error: error,
                availability: allBYO, language: .spanish) == nil)
        }

        // A started server job (providerJobID != nil) must never switch to a BYO provider.
        let startedJob = checkpoint(provider: .halleAccount, state: .awaitingResponse,
                                    phase: .polling, jobID: "rec-123")
        #expect(CloudFallbackPolicy.fallback(
            preference: .auto, failedEngine: .accountCloud,
            error: AccountCloudTranscriptionError.accountTranscriptionUnavailable,
            availability: allBYO, checkpoint: startedJob, language: .spanish) == nil)
    }

    @Test func resolverRoutesUnstartedAccountCloudFailureToBYOButProtectsStartedJob() {
        let withBYO = CloudFallbackPolicy.Availability(
            accountCloudAvailable: true,
            elevenLabsConfigured: true, elevenLabsConsented: true,
            speechmaticsConfigured: true, speechmaticsConsented: true
        )

        var blocked = checkpoint(provider: .halleAccount, state: .actionRequired, jobID: nil)
        blocked.lastErrorCode = "provider_not_allowed"
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto, language: .spanish, availability: withBYO, checkpoint: blocked) == .elevenlabs)

        var offline = checkpoint(provider: .halleAccount, state: .retryableFailure, jobID: nil)
        offline.lastErrorCode = "network_offline"
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto, language: .spanish, availability: withBYO, checkpoint: offline) == .accountCloud)

        var disabledAccountCloud = withBYO
        disabledAccountCloud.accountCloudAvailable = false
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto, language: .spanish, availability: disabledAccountCloud, checkpoint: offline) == .elevenlabs)

        let started = checkpoint(provider: .halleAccount, state: .awaitingResponse, phase: .polling, jobID: "rec-started")
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto, language: .spanish, availability: disabledAccountCloud, checkpoint: started) == .sfSpeech(language: "es"))
    }

    @Test func elevenLabsProviderFailuresFallbackToSpeechmaticsInAutoMode() {
        let withSpeechmatics = CloudFallbackPolicy.Availability(
            elevenLabsConfigured: true, elevenLabsConsented: true,
            speechmaticsConfigured: true, speechmaticsConsented: true
        )
        let withoutSpeechmatics = CloudFallbackPolicy.Availability(
            elevenLabsConfigured: true, elevenLabsConsented: true,
            speechmaticsConfigured: false, speechmaticsConsented: false
        )

        let eligibleErrors: [Error] = [
            ElevenLabsError.quotaExceeded(status: 401, code: "quota_exceeded", message: "Quota exceeded"),
            ElevenLabsError.actionRequired(status: 401, code: "invalid_api_key"),
            ElevenLabsError.actionRequired(status: 402, code: "payment_required"),
            ElevenLabsError.actionRequired(status: 429, code: "too_many_requests"),
            ElevenLabsError.retryable(status: 429, retryAfter: nil, message: "Rate limited"),
            ElevenLabsError.retryable(status: 500, retryAfter: nil, message: "Server error"),
            ElevenLabsError.retryable(status: nil, retryAfter: nil, message: "ElevenLabs request timed out."),
            ElevenLabsError.interruptedUpload("ElevenLabs request timed out; it may still have processed the audio."),
            URLError(.timedOut),
            URLError(.notConnectedToInternet),
        ]

        for error in eligibleErrors {
            #expect(CloudFallbackPolicy.fallback(
                preference: .auto, failedEngine: .elevenlabs,
                error: error, availability: withSpeechmatics) == .speechmatics)
            #expect(CloudFallbackPolicy.fallback(
                preference: .auto, failedEngine: .elevenlabs,
                error: error, availability: withoutSpeechmatics) == nil)
            #expect(CloudFallbackPolicy.fallback(
                preference: .elevenlabs, failedEngine: .elevenlabs,
                error: error, availability: withSpeechmatics) == nil)
        }

        let excludedErrors: [Error] = [
            CancellationError(),
            URLError(.cancelled),
            CocoaError(.fileReadNoSuchFile),
            CocoaError(.fileReadCorruptFile),
            ElevenLabsError.invalidAudioFile("Corrupt audio file"),
            ElevenLabsError.spendLimitExceeded(projected: 12, limit: 10),
            ElevenLabsError.ambiguousBilling("Ambiguous"),
        ]

        for error in excludedErrors {
            #expect(CloudFallbackPolicy.fallback(
                preference: .auto, failedEngine: .elevenlabs,
                error: error, availability: withSpeechmatics) == nil)
        }
    }

    @Test func resolverUnblocksElevenLabsRetryToSpeechmaticsInAutoMode() {
        let withSpeechmatics = CloudFallbackPolicy.Availability(
            elevenLabsConfigured: true, elevenLabsConsented: true,
            speechmaticsConfigured: true, speechmaticsConsented: true
        )
        let withoutSpeechmatics = CloudFallbackPolicy.Availability(
            elevenLabsConfigured: true, elevenLabsConsented: true,
            speechmaticsConfigured: false, speechmaticsConsented: false
        )

        var quotaCheckpoint = checkpoint(provider: .elevenlabs, state: .actionRequired)
        quotaCheckpoint.lastHTTPStatus = 401
        quotaCheckpoint.lastErrorCode = "quota_exceeded"
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto, language: .spanish,
            availability: withSpeechmatics, checkpoint: quotaCheckpoint) == .speechmatics)
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto, language: .spanish,
            availability: withoutSpeechmatics, checkpoint: quotaCheckpoint) == .elevenlabs)
        #expect(TranscriptionEngineResolver.resolve(
            preference: .elevenlabs, language: .spanish,
            availability: withSpeechmatics, checkpoint: quotaCheckpoint) == .elevenlabs)

        let retryableCheckpoint = checkpoint(provider: .elevenlabs, state: .retryableFailure)
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto, language: .spanish,
            availability: withSpeechmatics, checkpoint: retryableCheckpoint) == .speechmatics)

        let ambiguousCheckpoint = checkpoint(provider: .elevenlabs, state: .ambiguousBilling)
        #expect(TranscriptionEngineResolver.resolve(
            preference: .auto, language: .spanish,
            availability: withSpeechmatics, checkpoint: ambiguousCheckpoint) == .elevenlabs)
    }
}
