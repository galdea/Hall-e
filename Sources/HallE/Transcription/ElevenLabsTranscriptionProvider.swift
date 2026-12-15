import Foundation
import CryptoKit

struct ElevenLabsConfiguration: Equatable, Sendable {
    static let model = "scribe_v2"
    static let schemaVersion = 1
    static let rateUSDPerHour = 0.40
    static let rateObservedAt = "2026-12-09"

    var endpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!
    var languageCode: String? = nil
    var keyterms: [String] = []
    var timeout: TimeInterval = 60 * 60

    var optionsFingerprint: String {
        let terms = keyterms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.sorted().joined(separator: "|")
        let lang = languageCode ?? "auto"
        return "elevenlabs-v\(Self.schemaVersion)|\(Self.model)|\(lang)|diarize|word|\(terms)"
    }

    var optionsDigest: String {
        SHA256.hash(data: Data(optionsFingerprint.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    static func estimatedCostUSD(duration: TimeInterval) -> Double {
        max(0, duration / 3600) * rateUSDPerHour
    }

    // Scribe v2 detects language switches in one recording. The preference is
    // only for the single-locale on-device recognizer, including older settings.
    static func languageCode(for preference: TranscriptionLanguagePreference) -> String? {
        nil
    }

    // Read the historical language only to recover an already-paid cached response.
    static func legacyCacheLanguage(from fingerprint: String?) -> String? {
        guard let fingerprint else { return nil }
        let fields = fingerprint.split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count > 7, fields[0] == "elevenlabs", fields[5] == "elevenlabs-v1",
              fields[6] == Substring(model) else { return nil }
        let language = String(fields[7])
        return ["spa", "eng", "por", "fra", "deu", "ita"].contains(language) ? language : nil
    }
}

enum ElevenLabsError: Error, LocalizedError, Equatable {
    case consentRequired
    case missingAPIKey
    case spendLimitExceeded(projected: Double, limit: Double)
    case quotaExceeded(status: Int, code: String, message: String?)
    case retryable(status: Int?, retryAfter: Date?, message: String)
    case actionRequired(status: Int, code: String?)
    case ambiguousBilling(String)
    case invalidResponse(String)
    case invalidAudioFile(String)
    /// The connection dropped or timed out after the audio may have reached
    /// ElevenLabs. Another provider may take over, but ElevenLabs itself must
    /// never be resubmitted automatically: the first request may be billed.
    case interruptedUpload(String)

    /// Provider-side failure where falling back to another cloud provider is safe and appropriate.
    var isRecoverableProviderFailure: Bool {
        switch self {
        case .quotaExceeded, .retryable, .invalidResponse, .interruptedUpload:
            return true
        case .actionRequired(let status, _):
            return [401, 402, 429].contains(status) || (500...599).contains(status)
        case .consentRequired, .missingAPIKey, .spendLimitExceeded, .ambiguousBilling, .invalidAudioFile:
            return false
        }
    }

    /// The request may have been processed (and billed) by ElevenLabs even
    /// though no transcript came back. Such a failure may hand over to a
    /// different provider, but must not schedule an automatic ElevenLabs retry.
    var mayHaveBeenProcessed: Bool {
        switch self {
        case .interruptedUpload, .ambiguousBilling:
            return true
        case .retryable(let status?, _, _):
            return status == 408 || (500...599).contains(status)
        default:
            return false
        }
    }

    var fallbackReasonLabel: String {
        switch self {
        case .interruptedUpload:
            return "upload_interrupted"
        case .quotaExceeded(_, let code, _):
            return code
        case .actionRequired(let status, let code):
            if let code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return code
            }
            return "HTTP \(status)"
        case .retryable(let status, _, _):
            if let status { return "HTTP \(status)" }
            return "network_error"
        case .invalidResponse:
            return "invalid_response"
        case .consentRequired:
            return "consent_required"
        case .missingAPIKey:
            return "missing_api_key"
        case .spendLimitExceeded:
            return "spend_limit_exceeded"
        case .ambiguousBilling:
            return "ambiguous_billing"
        case .invalidAudioFile:
            return "invalid_audio_file"
        }
    }

    var errorDescription: String? {
        switch self {
        case .consentRequired:
            return "ElevenLabs audio consent is required before uploading a recording."
        case .missingAPIKey:
            return "Add and test your ElevenLabs API key in Settings → Transcription."
        case .spendLimitExceeded(let projected, let limit):
            return "ElevenLabs monthly spend guard would reach $\(String(format: "%.2f", projected)) (limit $\(String(format: "%.2f", limit)))."
        case .quotaExceeded(let status, let code, let message):
            if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "ElevenLabs quota exceeded (\(code), HTTP \(status)): \(message)"
            }
            return "ElevenLabs quota exceeded (\(code), HTTP \(status))."
        case .retryable(_, _, let message), .ambiguousBilling(let message), .invalidResponse(let message),
             .invalidAudioFile(let message), .interruptedUpload(let message):
            return message
        case .actionRequired(let status, let code):
            if let code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "ElevenLabs requires attention (\(code), HTTP \(status))."
            }
            return "ElevenLabs requires attention (HTTP \(status))."
        }
    }
}

struct ElevenLabsResponse: Decodable {
    struct Word: Decodable {
        var text: String
        var type: String?
        var start: Double?
        var end: Double?
        var speakerId: String?

        enum CodingKeys: String, CodingKey {
            case text, type, start, end
            case speakerId = "speaker_id"
        }
    }

    var text: String?
    var languageCode: String?
    var transcriptionId: String?
    var words: [Word]?

    enum CodingKeys: String, CodingKey {
        case text, words
        case languageCode = "language_code"
        case transcriptionId = "transcription_id"
    }
}

private struct ElevenLabsErrorEnvelope: Decodable {
    struct Detail: Decodable {
        var status: String?
        var code: String?
        var message: String?
    }
    var detail: Detail?
    var detailMessage: String?

    enum CodingKeys: String, CodingKey {
        case detail, error, status, code, message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let structured = try? container.decode(Detail.self, forKey: .detail) {
            self.detail = structured
            self.detailMessage = structured.message
        } else if let plain = try? container.decode(String.self, forKey: .detail) {
            self.detail = nil
            self.detailMessage = plain
        } else if let structuredError = try? container.decode(Detail.self, forKey: .error) {
            self.detail = structuredError
            self.detailMessage = structuredError.message
        } else {
            let topCode = (try? container.decode(String.self, forKey: .code))
                ?? (try? container.decode(String.self, forKey: .status))
                ?? (try? container.decode(String.self, forKey: .error))
            let topMessage = try? container.decode(String.self, forKey: .message)
            if topCode != nil || topMessage != nil {
                self.detail = Detail(status: topCode, code: topCode, message: topMessage)
                self.detailMessage = topMessage ?? topCode
            }
        }
    }
}

struct ElevenLabsTranscriptionProvider: TranscriptionProvider {
    var configuration: ElevenLabsConfiguration
    let rawResponseDirectory: URL
    let duration: TimeInterval
    var session: URLSession = PrivateHTTP.session
    var responseCache: URL? = nil
    var legacyCacheLanguageCode: String? = nil
    var beforeUpload: (@Sendable (String) async throws -> Void)? = nil

    func transcribe(fileURL: URL, sessionID: UUID, track: String) async throws -> Transcript {
        guard AppPreferences.allowElevenLabsAudioTranscription else {
            throw ElevenLabsError.consentRequired
        }
        guard let key = KeychainStore.get(account: KeychainStore.elevenLabsTranscriptionAccount),
              !key.isEmpty else {
            throw ElevenLabsError.missingAPIKey
        }

        let digest = try DeepgramTranscriptionProvider.sha256(fileURL)
        if let cached = try cachedTranscript(digest: digest, sessionID: sessionID, track: track) {
            return cached
        }
        if let legacyCacheLanguageCode {
            var legacy = self
            legacy.configuration.languageCode = legacyCacheLanguageCode
            legacy.legacyCacheLanguageCode = nil
            if let cached = try legacy.cachedTranscript(digest: digest, sessionID: sessionID, track: track) {
                return cached
            }
        }

        let bytes = ((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)) ?? 0
        let estimate = ElevenLabsConfiguration.estimatedCostUSD(duration: duration)
        let requestFingerprint = fingerprint(sessionID: sessionID, digest: digest, bytes: bytes)
        do {
            try CloudTranscriptionSpendLedger.authorize(
                provider: .elevenlabs,
                estimateUSD: estimate,
                fingerprint: requestFingerprint,
                rateUSDPerHour: ElevenLabsConfiguration.rateUSDPerHour,
                rateObservedAt: ElevenLabsConfiguration.rateObservedAt
            )
        } catch let error as CloudTranscriptionSpendError {
            if case .limitExceeded(let projected, let limit) = error {
                throw ElevenLabsError.spendLimitExceeded(projected: projected, limit: limit)
            }
            throw error
        }

        do {
            try await beforeUpload?(requestFingerprint)
        } catch {
            CloudTranscriptionSpendLedger.release(fingerprint: requestFingerprint)
            throw error
        }

        return try await send(
            fileURL: fileURL,
            sessionID: sessionID,
            track: track,
            key: key,
            digest: digest,
            estimate: estimate,
            requestFingerprint: requestFingerprint
        )
    }

    private func send(
        fileURL: URL,
        sessionID: UUID,
        track: String,
        key: String,
        digest: String,
        estimate: Double,
        requestFingerprint: String
    ) async throws -> Transcript {
        let boundary = "hall-e-\(UUID().uuidString)"
        let uploadBodyURL = try writeMultipartBody(fileURL: fileURL, boundary: boundary)
        defer { try? FileManager.default.removeItem(at: uploadBodyURL) }

        var request = URLRequest(url: configuration.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = configuration.timeout
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(for: request, fromFile: uploadBodyURL)
        } catch is CancellationError {
            CloudTranscriptionSpendLedger.release(fingerprint: requestFingerprint)
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            CloudTranscriptionSpendLedger.release(fingerprint: requestFingerprint)
            throw error
        } catch let error as URLError where [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost].contains(error.code) {
            // No connection was ever established: nothing reached ElevenLabs.
            CloudTranscriptionSpendLedger.release(fingerprint: requestFingerprint)
            throw ElevenLabsError.retryable(status: nil, retryAfter: nil, message: "Imba-Context could not connect to ElevenLabs.")
        } catch let error as URLError where [.timedOut, .networkConnectionLost].contains(error.code) {
            // The audio may already be uploaded and processing (a long meeting
            // can take minutes server-side), so the charge may be real.
            CloudTranscriptionSpendLedger.markAmbiguous(fingerprint: requestFingerprint)
            let message = error.code == .timedOut
                ? "ElevenLabs request timed out; it may still have processed the audio."
                : "The connection to ElevenLabs dropped; it may still have processed the audio."
            throw ElevenLabsError.interruptedUpload(message)
        } catch {
            CloudTranscriptionSpendLedger.markAmbiguous(fingerprint: requestFingerprint)
            throw ElevenLabsError.ambiguousBilling("ElevenLabs may have received the audio. Review your usage before submitting again.")
        }

        guard let http = response as? HTTPURLResponse else {
            CloudTranscriptionSpendLedger.markAmbiguous(fingerprint: requestFingerprint)
            throw ElevenLabsError.ambiguousBilling("ElevenLabs returned an unexpected response; avoiding automatic resubmission.")
        }

        guard (200..<300).contains(http.statusCode) else {
            let error = Self.classifyHTTPError(
                status: http.statusCode,
                data: data,
                retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After")
            )
            if http.statusCode == 408 || (500...599).contains(http.statusCode) {
                CloudTranscriptionSpendLedger.markAmbiguous(fingerprint: requestFingerprint)
            } else {
                CloudTranscriptionSpendLedger.release(fingerprint: requestFingerprint)
            }
            throw error
        }

        CloudTranscriptionSpendLedger.complete(provider: .elevenlabs, estimateUSD: estimate,
                                                fingerprint: requestFingerprint, requestID: nil)
        let transcript = try self.transcript(from: data, sessionID: sessionID, track: track, digest: digest)
        CloudTranscriptionSpendLedger.complete(provider: .elevenlabs, estimateUSD: estimate,
                                                fingerprint: requestFingerprint,
                                                requestID: transcript.providerMetadata?.requestID)
        return transcript
    }

    private func writeMultipartBody(fileURL: URL, boundary: String) throws -> URL {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("halle-el-\(UUID().uuidString).body")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: tempURL)
        defer { try? handle.close() }

        func append(_ string: String) throws {
            if let data = string.data(using: .utf8) {
                try handle.write(contentsOf: data)
            }
        }
        func appendField(_ name: String, _ value: String) throws {
            try append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }

        try appendField("model_id", ElevenLabsConfiguration.model)
        try appendField("diarize", "true")
        try appendField("timestamps_granularity", "word")
        if let lang = configuration.languageCode, !lang.isEmpty {
            try appendField("language_code", lang)
        }
        if !configuration.keyterms.isEmpty,
           let encodedTerms = try? JSONSerialization.data(withJSONObject: configuration.keyterms),
           let termsString = String(data: encodedTerms, encoding: .utf8) {
            try appendField("keyterms", termsString)
        }

        let filename = fileURL.lastPathComponent.isEmpty ? "recording.m4a" : fileURL.lastPathComponent
        let mime = DeepgramTranscriptionProvider.contentType(for: fileURL)
        try append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: \(mime)\r\n\r\n")

        let reader = try FileHandle(forReadingFrom: fileURL)
        defer { try? reader.close() }
        while autoreleasepool(invoking: {
            let chunk = try? reader.read(upToCount: 512 * 1024)
            guard let chunk, !chunk.isEmpty else { return false }
            try? handle.write(contentsOf: chunk)
            return true
        }) {}
        try append("\r\n--\(boundary)--\r\n")
        return tempURL
    }

    func transcript(from data: Data, sessionID: UUID, track: String, digest: String) throws -> Transcript {
        let rawName = "elevenlabs-response-\(digest.prefix(12)).json"
        let rawURL = rawResponseDirectory.appendingPathComponent(rawName)
        try FileManager.default.createDirectory(at: rawResponseDirectory, withIntermediateDirectories: true)
        try data.write(to: rawURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rawURL.path)

        let parsed = try Self.parseResponse(
            data: data,
            sessionID: sessionID,
            track: track,
            digest: digest,
            optionsFingerprint: configuration.optionsFingerprint,
            rawName: rawName,
            fallbackLanguage: configuration.languageCode ?? "auto"
        )

        if let cached = cachedResponseURL(digest: digest) {
            try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cached, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cached.path)
        }
        return parsed
    }

    func cachedTranscript(digest: String, sessionID: UUID, track: String) throws -> Transcript? {
        guard let cached = cachedResponseURL(digest: digest),
              let data = try? Data(contentsOf: cached) else { return nil }
        guard var parsed = try? Self.parseResponse(
            data: data,
            sessionID: sessionID,
            track: track,
            digest: digest,
            optionsFingerprint: configuration.optionsFingerprint,
            rawName: cached.lastPathComponent,
            fallbackLanguage: configuration.languageCode ?? "auto"
        ) else {
            try? FileManager.default.removeItem(at: cached)
            return nil
        }
        parsed.providerMetadata?.reusedCachedResponse = true
        return parsed
    }

    static func parseResponse(
        data: Data,
        sessionID: UUID,
        track: String,
        digest: String,
        optionsFingerprint: String,
        rawName: String? = nil,
        fallbackLanguage: String = "auto"
    ) throws -> Transcript {
        let decoded: ElevenLabsResponse
        do {
            decoded = try JSONDecoder().decode(ElevenLabsResponse.self, from: data)
        } catch {
            throw ElevenLabsError.invalidResponse("ElevenLabs returned an unreadable response; the active transcript was preserved.")
        }

        var speakerMap: [String: Int] = [:]
        func speakerIndex(for speakerID: String?) -> Int {
            let trimmed = speakerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmed.hasPrefix("speaker_"), let n = Int(trimmed.dropFirst("speaker_".count)), n >= 0 {
                return n
            }
            if let existing = speakerMap[trimmed] { return existing }
            let next = speakerMap.count
            speakerMap[trimmed] = next
            return next
        }

        var transcriptWords: [TranscriptWord] = []
        var segments: [TranscriptSegment] = []

        var currentSpeaker: Int?
        var currentStart: Double = 0
        var currentEnd: Double = 0
        var currentText = ""

        func flush() {
            let cleaned = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                segments.append(TranscriptSegment(
                    start: currentStart,
                    duration: max(0, currentEnd - currentStart),
                    text: cleaned,
                    track: track,
                    speaker: currentSpeaker,
                    speakerConfidence: nil
                ))
            }
            currentSpeaker = nil
            currentStart = 0
            currentEnd = 0
            currentText = ""
        }

        for item in decoded.words ?? [] {
            if item.type == "audio_event" { continue }
            if item.type == "spacing" {
                if currentSpeaker != nil {
                    currentText += item.text
                }
                continue
            }
            let tokenText = item.text
            guard !tokenText.isEmpty else { continue }
            let spk = speakerIndex(for: item.speakerId)
            let start = item.start ?? currentEnd
            let end = item.end ?? start

            transcriptWords.append(TranscriptWord(
                word: tokenText,
                punctuatedWord: tokenText,
                start: start,
                end: end,
                confidence: nil,
                speaker: spk,
                speakerConfidence: nil
            ))

            if let activeSpeaker = currentSpeaker, activeSpeaker != spk {
                flush()
            }
            if currentSpeaker == nil {
                currentSpeaker = spk
                currentStart = start
                currentEnd = end
                currentText = tokenText
            } else {
                currentEnd = max(currentEnd, end)
                currentText += tokenText
            }
        }
        flush()

        if segments.isEmpty, let plain = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines), !plain.isEmpty {
            segments.append(TranscriptSegment(
                start: 0,
                duration: 0,
                text: plain,
                track: track,
                speaker: 0,
                speakerConfidence: nil
            ))
        }

        let locale = (decoded.languageCode?.isEmpty == false ? decoded.languageCode! : fallbackLanguage)
        return Transcript(
            sessionID: sessionID,
            localeUsed: locale,
            segments: segments,
            status: .completed,
            source: "elevenlabs:\(ElevenLabsConfiguration.model)",
            words: transcriptWords.isEmpty ? nil : transcriptWords,
            providerMetadata: .init(
                provider: "elevenlabs",
                model: ElevenLabsConfiguration.model,
                requestID: decoded.transcriptionId,
                createdAt: Date(),
                audioSHA256: digest,
                optionsFingerprint: optionsFingerprint,
                rawResponseFileName: rawName
            )
        )
    }

    private func cachedResponseURL(digest: String) -> URL? {
        responseCache?.appendingPathComponent("\(digest)-\(configuration.optionsDigest).json")
    }

    private func fingerprint(sessionID: UUID, digest: String, bytes: Int64) -> String {
        "elevenlabs|\(sessionID.uuidString)|\(digest)|\(bytes)|\(String(format: "%.3f", duration))|\(configuration.optionsFingerprint)"
    }

    static func isQuotaError(status: Int, code: String?, message: String?) -> Bool {
        guard [401, 402, 429].contains(status) else { return false }
        let normalizedCode = code?.lowercased() ?? ""
        let normalizedMessage = message?.lowercased() ?? ""
        let quotaTokens = [
            "quota_exceeded",
            "insufficient_credits",
            "credit_limit_exceeded",
            "credits_exhausted",
            "exceeds your quota",
            "exceeded your quota",
            "insufficient credit",
            "out of credits",
        ]
        return quotaTokens.contains(where: { normalizedCode.contains($0) || normalizedMessage.contains($0) })
    }

    static func classifyHTTPError(status: Int, data: Data, retryAfterHeader: String? = nil) -> ElevenLabsError {
        let envelope = try? JSONDecoder().decode(ElevenLabsErrorEnvelope.self, from: data)
        let rawCode = envelope?.detail?.status ?? envelope?.detail?.code
        let trimmedCode = rawCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = (trimmedCode?.isEmpty == false) ? trimmedCode : nil
        let trimmedMessage = envelope?.detailMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        var message = (trimmedMessage?.isEmpty == false) ? trimmedMessage : nil
        if code == nil && message == nil,
           let rawText = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawText.isEmpty,
           !rawText.hasPrefix("{") {
            message = String(rawText.prefix(240))
        }

        if isQuotaError(status: status, code: code, message: message) {
            return .quotaExceeded(status: status, code: code ?? "quota_exceeded", message: message)
        }
        if status == 429 {
            let detailSuffix = code.map { " (\($0))" } ?? ""
            return .retryable(
                status: status,
                retryAfter: retryAfter(retryAfterHeader),
                message: "ElevenLabs temporarily rate-limited the request\(detailSuffix) (HTTP 429)."
            )
        }
        if status == 408 || (500...599).contains(status) {
            let detailSuffix = code.map { " (\($0))" } ?? ""
            return .retryable(
                status: status,
                retryAfter: retryAfter(retryAfterHeader),
                message: "ElevenLabs service error\(detailSuffix) (HTTP \(status))."
            )
        }
        return .actionRequired(status: status, code: code)
    }

    private static func retryAfter(_ value: String?) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = TimeInterval(value), seconds >= 0 else { return nil }
        return Date().addingTimeInterval(seconds)
    }
}
