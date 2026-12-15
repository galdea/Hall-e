import Foundation
import Testing
@testable import HallE

@Suite("ElevenLabs Scribe v2 Provider & Routing")
struct ElevenLabsTranscriptionProviderTests {
    @Test("parseResponse groups diarized words per speaker, drops audio events, and preserves metadata")
    func parseDiarizedWordsResponse() throws {
        let json = """
        {
          "language_code": "spa",
          "transcription_id": "tr_scribe_cl_123",
          "text": "Pe, ¿vais a mandar el link? Ya, yo lo mando.",
          "words": [
            { "type": "word", "text": "Pe,", "start": 0.10, "end": 0.35, "speaker_id": "speaker_0" },
            { "type": "spacing", "text": " ", "start": 0.35, "end": 0.38, "speaker_id": "speaker_0" },
            { "type": "word", "text": "¿vais a mandar el link?", "start": 0.40, "end": 1.85, "speaker_id": "speaker_0" },
            { "type": "audio_event", "text": "(keyboard clicks)", "start": 1.86, "end": 1.95, "speaker_id": "speaker_0" },
            { "type": "word", "text": "Ya,", "start": 2.00, "end": 2.25, "speaker_id": "speaker_2" },
            { "type": "spacing", "text": " ", "start": 2.25, "end": 2.30, "speaker_id": "speaker_2" },
            { "type": "word", "text": "yo lo mando.", "start": 2.30, "end": 3.40, "speaker_id": "speaker_2" }
          ]
        }
        """
        let sessionID = UUID()
        let config = ElevenLabsConfiguration(languageCode: "spa")
        let transcript = try ElevenLabsTranscriptionProvider.parseResponse(
            data: Data(json.utf8),
            sessionID: sessionID,
            track: "mixed",
            digest: "deadbeef1234",
            optionsFingerprint: config.optionsFingerprint,
            rawName: "elevenlabs-response-deadbeef.json"
        )

        #expect(transcript.sessionID == sessionID)
        #expect(transcript.localeUsed == "spa")
        #expect(transcript.source == "elevenlabs:scribe_v2")
        #expect(transcript.providerMetadata?.provider == "elevenlabs")
        #expect(transcript.providerMetadata?.model == "scribe_v2")
        #expect(transcript.providerMetadata?.requestID == "tr_scribe_cl_123")
        #expect(transcript.segments.count == 2)
        #expect(transcript.segments[0].speaker == 0)
        #expect(transcript.segments[0].text == "Pe, ¿vais a mandar el link?")
        #expect(transcript.segments[1].speaker == 2)
        #expect(transcript.segments[1].text == "Ya, yo lo mando.")
        #expect(transcript.words?.count == 4)
    }

    @Test("parseResponse falls back to plain text when words array is absent")
    func parseFallbackText() throws {
        let json = """
        {
          "language_code": "spa",
          "text": "Son cincuenta mil pesos en total."
        }
        """
        let transcript = try ElevenLabsTranscriptionProvider.parseResponse(
            data: Data(json.utf8),
            sessionID: UUID(),
            track: "mixed",
            digest: "abcd",
            optionsFingerprint: "fp"
        )
        #expect(transcript.segments.count == 1)
        #expect(transcript.segments[0].text == "Son cincuenta mil pesos en total.")
        #expect(transcript.segments[0].speaker == 0)
    }

    @Test("languageCode mapping and TranscriptionEngineResolver route ElevenLabs cleanly while preserving checkpoints")
    func routingAndLanguageMapping() {
        #expect(ElevenLabsConfiguration.languageCode(for: .spanish) == nil)
        #expect(ElevenLabsConfiguration.languageCode(for: .english) == nil)
        #expect(ElevenLabsConfiguration.languageCode(for: .auto) == nil)
        #expect(ElevenLabsConfiguration.legacyCacheLanguage(from: "elevenlabs|session|digest|10|1.000|elevenlabs-v1|scribe_v2|spa|diarize|word|") == "spa")
        #expect(ElevenLabsConfiguration.legacyCacheLanguage(from: "elevenlabs|session|digest|10|1.000|elevenlabs-v1|scribe_v2|auto|diarize|word|") == nil)
        #expect(ElevenLabsConfiguration.legacyCacheLanguage(from: "pending-audio-hash") == nil)

        #expect(TranscriptionEngineResolver.resolve(preference: .elevenlabs, language: .spanish) == .elevenlabs)

        let elevenAvailable = CloudFallbackPolicy.Availability(
            accountCloudAvailable: false,
            elevenLabsConfigured: true,
            elevenLabsConsented: true,
            deepgramConfigured: true,
            deepgramConsented: true,
            speechmaticsConfigured: true,
            speechmaticsConsented: true
        )
        #expect(TranscriptionEngineResolver.resolve(preference: .auto, language: .spanish, availability: elevenAvailable) == .elevenlabs)

        let deepgramCheckpoint = CloudTranscriptionJob(
            state: .retryableFailure,
            requestFingerprint: "fp",
            estimatedCostUSD: 0.01,
            requestID: nil,
            retryAfter: nil,
            lastHTTPStatus: 429,
            lastErrorCode: nil,
            updatedAt: Date(),
            provider: .deepgram
        )
        #expect(
            TranscriptionEngineResolver.resolve(
                preference: .auto,
                language: .spanish,
                availability: elevenAvailable,
                checkpoint: deepgramCheckpoint
            ) == .deepgram
        )
    }

    @Test("classifyHTTPError parses HTTP 401 quota_exceeded and preserves code in errorDescription")
    func classifyQuotaExceededAndProviderErrors() {
        let quotaPayload = """
        {
          "detail": {
            "status": "quota_exceeded",
            "message": "This request exceeds your quota of 10000 characters."
          }
        }
        """
        let quotaError = ElevenLabsTranscriptionProvider.classifyHTTPError(
            status: 401,
            data: Data(quotaPayload.utf8)
        )
        #expect(
            quotaError == .quotaExceeded(
                status: 401,
                code: "quota_exceeded",
                message: "This request exceeds your quota of 10000 characters."
            )
        )
        #expect(quotaError.errorDescription?.contains("quota_exceeded") == true)
        #expect(quotaError.errorDescription?.contains("HTTP 401") == true)
        #expect(quotaError.isRecoverableProviderFailure == true)
        #expect(quotaError.fallbackReasonLabel == "quota_exceeded")

        let insufficientCreditsPayload = """
        {
          "detail": {
            "status": "insufficient_credits",
            "message": "Not enough credits remaining."
          }
        }
        """
        let creditsError = ElevenLabsTranscriptionProvider.classifyHTTPError(
            status: 402,
            data: Data(insufficientCreditsPayload.utf8)
        )
        #expect(
            creditsError == .quotaExceeded(
                status: 402,
                code: "insufficient_credits",
                message: "Not enough credits remaining."
            )
        )
        #expect(creditsError.errorDescription?.contains("insufficient_credits") == true)

        let invalidKeyPayload = """
        {
          "detail": {
            "status": "invalid_api_key",
            "message": "Invalid API key."
          }
        }
        """
        let actionError = ElevenLabsTranscriptionProvider.classifyHTTPError(
            status: 401,
            data: Data(invalidKeyPayload.utf8)
        )
        #expect(actionError == .actionRequired(status: 401, code: "invalid_api_key"))
        #expect(actionError.errorDescription?.contains("invalid_api_key") == true)
        #expect(actionError.errorDescription?.contains("HTTP 401") == true)
        #expect(actionError.isRecoverableProviderFailure == true)

        let rateLimitError = ElevenLabsTranscriptionProvider.classifyHTTPError(
            status: 429,
            data: Data("{}".utf8)
        )
        if case .retryable(let status, _, _) = rateLimitError {
            #expect(status == 429)
        } else {
            Issue.record("Expected retryable for HTTP 429, got \(rateLimitError)")
        }
        #expect(rateLimitError.isRecoverableProviderFailure == true)

        let serverError = ElevenLabsTranscriptionProvider.classifyHTTPError(
            status: 500,
            data: Data("{}".utf8)
        )
        if case .retryable(let status, _, _) = serverError {
            #expect(status == 500)
        } else {
            Issue.record("Expected retryable for HTTP 500, got \(serverError)")
        }
        #expect(serverError.isRecoverableProviderFailure == true)
        #expect(serverError.mayHaveBeenProcessed == true)
        #expect(rateLimitError.mayHaveBeenProcessed == false)
        #expect(quotaError.mayHaveBeenProcessed == false)

        let interrupted = ElevenLabsError.interruptedUpload("ElevenLabs request timed out; it may still have processed the audio.")
        #expect(interrupted.isRecoverableProviderFailure == true)
        #expect(interrupted.mayHaveBeenProcessed == true)
        #expect(interrupted.fallbackReasonLabel == "upload_interrupted")

        // Alternate JSON shape and plain-text 401 bodies still classify quota_exceeded.
        let flatJSONQuota = ElevenLabsTranscriptionProvider.classifyHTTPError(
            status: 401,
            data: Data(#"{"error":"quota_exceeded","message":"Not enough credits remaining"}"#.utf8)
        )
        #expect(
            flatJSONQuota == .quotaExceeded(
                status: 401,
                code: "quota_exceeded",
                message: "Not enough credits remaining"
            )
        )

        let plainTextQuota = ElevenLabsTranscriptionProvider.classifyHTTPError(
            status: 401,
            data: Data("quota_exceeded: This request exceeds your quota".utf8)
        )
        #expect(
            plainTextQuota == .quotaExceeded(
                status: 401,
                code: "quota_exceeded",
                message: "quota_exceeded: This request exceeds your quota"
            )
        )

        #expect(ElevenLabsError.invalidAudioFile("Unreadable audio").isRecoverableProviderFailure == false)
    }
}
