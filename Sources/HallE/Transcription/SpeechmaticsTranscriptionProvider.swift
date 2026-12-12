import Foundation
import CryptoKit

enum SpeechmaticsRegion: String, CaseIterable, Codable, Identifiable {
    case us1
    case eu1
    case au1

    static let supportedRegions: [Self] = [.us1, .eu1]
    var isSupported: Bool { Self.supportedRegions.contains(self) }

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .us1: "US1 — United States"
        case .eu1: "EU1 — Europe"
        case .au1: "AU1 — Australia"
        }
    }
    var endpoint: URL { URL(string: "https://\(rawValue).asr.api.speechmatics.com/v2/jobs/")! }
    var consentProcessor: String { "Speechmatics \(rawValue.uppercased())" }
}

struct SpeechmaticsConfiguration: Equatable {
    static let model = "melia-1"
    static let schemaVersion = 1
    static let rateUSDPerHour = 0.129
    static let rateObservedAt = "2026-09-01"

    var region: SpeechmaticsRegion
    var timeout: TimeInterval = 60 * 60
    var pollWaitSeconds = 60

    var endpoint: URL { region.endpoint }
    var optionsFingerprint: String {
        "speechmatics-v\(Self.schemaVersion)|\(region.rawValue)|\(Self.model)|multi|speaker|prefer-current"
    }
    var optionsDigest: String {
        SHA256.hash(data: Data(optionsFingerprint.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    static func estimatedCostUSD(duration: TimeInterval) -> Double {
        max(0, duration / 3600) * rateUSDPerHour
    }

    func jobConfig(reference: String) throws -> Data {
        let value: [String: Any] = [
            "type": "transcription",
            "transcription_config": [
                "model": Self.model,
                "language": "multi",
                "diarization": "speaker",
                "speaker_diarization_config": ["prefer_current_speaker": true],
            ],
            "tracking": ["reference": reference],
        ]
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }
}

enum SpeechmaticsError: Error, LocalizedError, Equatable {
    case consentRequired
    case missingAPIKey
    case regionRequired
    case modelTrainingConfirmationRequired
    case spendLimitExceeded(projected: Double, limit: Double)
    case retryable(status: Int?, retryAfter: Date?, message: String)
    case actionRequired(status: Int, message: String)
    case ambiguousSubmission(String)
    case jobIdentityMismatch
    case rejected(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .consentRequired:
            "Speechmatics audio consent for the selected region is required."
        case .missingAPIKey:
            "A Speechmatics API key is required in macOS Keychain."
        case .regionRequired:
            "Select a supported Speechmatics region (United States or Europe) in Settings."
        case .modelTrainingConfirmationRequired:
            "Confirm that Speechmatics Model Training is off before uploading meeting audio."
        case .spendLimitExceeded(let projected, let limit):
            "Cloud transcription spend guard would reach $\(String(format: "%.2f", projected)) (limit $\(String(format: "%.2f", limit)))."
        case .retryable(_, _, let message), .ambiguousSubmission(let message),
             .rejected(let message), .invalidResponse(let message):
            message
        case .jobIdentityMismatch:
            "That Speechmatics job could not be verified as the job for this recording. No audio was uploaded and no job was attached."
        case .actionRequired(let status, let message):
            "Speechmatics requires attention (HTTP \(status)): \(message)"
        }
    }
}

struct SpeechmaticsTranscriptionProvider: TranscriptionProvider {
    let configuration: SpeechmaticsConfiguration
    let rawResponseDirectory: URL
    let duration: TimeInterval
    var session: URLSession = PrivateHTTP.session
    var responseCache: URL? = nil

    typealias JobCreatedHandler = @MainActor (String) async throws -> Void
    typealias FingerprintPreparedHandler = @MainActor (String) async throws -> Void

    func transcribe(fileURL: URL, sessionID: UUID, track: String) async throws -> Transcript {
        try await transcribe(fileURL: fileURL, sessionID: sessionID, track: track,
                             existingJobID: nil, onJobCreated: { _ in })
    }

    func transcribe(fileURL: URL, sessionID: UUID, track: String,
                    existingJobID: String?, submissionFingerprint: String? = nil,
                    onFingerprintPrepared: FingerprintPreparedHandler = { _ in },
                    onJobCreated: JobCreatedHandler) async throws -> Transcript {
        guard configuration.region.isSupported else { throw SpeechmaticsError.regionRequired }
        guard AppPreferences.speechmaticsRegion == configuration.region else {
            throw SpeechmaticsError.consentRequired
        }
        guard AppPreferences.speechmaticsModelTrainingConfirmedOff else {
            throw SpeechmaticsError.modelTrainingConfirmationRequired
        }
        guard AppPreferences.allowSpeechmaticsAudioTranscription else {
            throw SpeechmaticsError.consentRequired
        }
        guard let key = KeychainStore.get(account: KeychainStore.speechmaticsTranscriptionAccount),
              !key.isEmpty else { throw SpeechmaticsError.missingAPIKey }

        let digest = try DeepgramTranscriptionProvider.sha256(fileURL)
        if let transcript = try cachedTranscript(digest: digest, sessionID: sessionID, track: track) {
            return transcript
        }

        let bytes = ((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)) ?? 0
        let estimate = SpeechmaticsConfiguration.estimatedCostUSD(duration: duration)
        let fingerprint = submissionFingerprint ?? requestFingerprint(sessionID: sessionID, digest: digest, bytes: bytes)
        do {
            try CloudTranscriptionSpendLedger.authorize(
                provider: .speechmatics, estimateUSD: estimate, fingerprint: fingerprint,
                rateUSDPerHour: SpeechmaticsConfiguration.rateUSDPerHour,
                rateObservedAt: SpeechmaticsConfiguration.rateObservedAt)
        } catch CloudTranscriptionSpendError.limitExceeded(let projected, let limit) {
            throw SpeechmaticsError.spendLimitExceeded(projected: projected, limit: limit)
        }

        if existingJobID == nil { try await onFingerprintPrepared(fingerprint) }

        let jobID: String
        if let existingJobID, !existingJobID.isEmpty {
            jobID = existingJobID
        } else {
            jobID = try await createJob(fileURL: fileURL, key: key, fingerprint: fingerprint)
            try await onJobCreated(jobID)
        }
        // An accepted job is a charge, whatever happens to the transcript
        // afterwards. Settling it here records the provider's reference against
        // the spend, which is what later tells a real charge from a reservation
        // for a request that never reached Speechmatics at all.
        CloudTranscriptionSpendLedger.complete(provider: .speechmatics, estimateUSD: estimate,
                                                fingerprint: fingerprint, requestID: jobID)

        try await waitUntilDone(jobID: jobID, key: key)
        let data = try await retrieveTranscript(jobID: jobID, key: key)
        var transcript = try self.transcript(from: data, sessionID: sessionID, track: track, digest: digest)
        transcript.providerMetadata?.requestID = jobID
        return transcript
    }

    /// Read-only recovery check. A job ID is accepted only when Speechmatics
    /// returns Imba-Context's exact per-recording tracking reference in the same
    /// region that originally received the upload.
    func verifyExistingJob(jobID: String, expectedFingerprint: String) async throws -> String {
        guard configuration.region.isSupported else { throw SpeechmaticsError.regionRequired }
        guard (1...128).contains(jobID.utf8.count),
              jobID.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).contains($0) }) else {
            throw SpeechmaticsError.jobIdentityMismatch
        }
        guard AppPreferences.speechmaticsRegion == configuration.region,
              AppPreferences.speechmaticsModelTrainingConfirmedOff,
              AppPreferences.allowSpeechmaticsAudioTranscription else {
            throw SpeechmaticsError.consentRequired
        }
        guard let key = KeychainStore.get(account: KeychainStore.speechmaticsTranscriptionAccount),
              !key.isEmpty else { throw SpeechmaticsError.missingAPIKey }
        let (data, http) = try await get(url: jobURL(jobID), key: key)
        guard (200..<300).contains(http.statusCode) else { throw classify(http: http, data: data) }
        guard let response = try? JSONDecoder().decode(SpeechmaticsJobStatusResponse.self, from: data),
              SpeechmaticsJobIdentity.matches(jobID: jobID, returnedJobID: response.job.id,
                  reference: response.job.tracking?.reference ?? response.job.config?.tracking?.reference,
                  expectedFingerprint: expectedFingerprint) else {
            throw SpeechmaticsError.jobIdentityMismatch
        }
        guard response.job.status != "rejected", response.job.status != "deleted",
              response.job.status != "expired" else {
            throw SpeechmaticsError.rejected("Speechmatics reports that this job is \(response.job.status).")
        }
        return response.job.status
    }

    func cachedResponseURL(digest: String) -> URL? {
        responseCache?.appendingPathComponent("speechmatics-\(configuration.optionsDigest)-\(digest).json")
    }

    /// Turns a response into a transcript, and keeps it for reuse only once it
    /// has produced one. Caching before validating made a single unreadable or
    /// unusable response permanent: every later attempt loaded the same bytes
    /// from disk, threw the same error in milliseconds and never asked
    /// Speechmatics again. The per-recording copy stays either way — it is a
    /// diagnostic artifact, not an answer to a future request.
    func transcript(from data: Data, sessionID: UUID, track: String, digest: String) throws -> Transcript {
        let rawName = "speechmatics-response-\(digest.prefix(12)).json"
        try persist(data: data, at: rawResponseDirectory.appendingPathComponent(rawName))

        let decoded: SpeechmaticsTranscriptResponse
        do { decoded = try JSONDecoder().decode(SpeechmaticsTranscriptResponse.self, from: data) }
        catch {
            throw SpeechmaticsError.invalidResponse(
                "Speechmatics returned an unreadable transcript; the active transcript was preserved.")
        }
        let transcript = try normalize(decoded, sessionID: sessionID, track: track,
                                       digest: digest, rawName: rawName)
        if let cached = cachedResponseURL(digest: digest) { try? persist(data: data, at: cached) }
        return transcript
    }

    func cachedTranscript(digest: String, sessionID: UUID, track: String) throws -> Transcript? {
        guard let cached = cachedResponseURL(digest: digest),
              let data = try? Data(contentsOf: cached) else { return nil }
        guard let decoded = try? JSONDecoder().decode(SpeechmaticsTranscriptResponse.self, from: data) else {
            try? FileManager.default.removeItem(at: cached)
            return nil
        }
        // A cache entry that cannot produce a transcript is worse than none:
        // it answers every attempt without a request. Drop it and let the
        // caller make a fresh one rather than failing from disk forever.
        guard var transcript = try? normalize(decoded, sessionID: sessionID, track: track,
                                              digest: digest, rawName: cached.lastPathComponent) else {
            try? FileManager.default.removeItem(at: cached)
            return nil
        }
        transcript.providerMetadata?.reusedCachedResponse = true
        return transcript
    }

    private func createJob(fileURL: URL, key: String, fingerprint: String) async throws -> String {
        let boundary = "HallE-\(UUID().uuidString)"
        let bodyURL = try multipartBody(fileURL: fileURL, boundary: boundary, fingerprint: fingerprint)
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        var components = URLComponents(url: configuration.endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "wait", value: "0"),
                                 URLQueryItem(name: "format", value: "json-v2")]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = configuration.timeout
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.upload(for: request, fromFile: bodyURL) }
        catch {
            CloudTranscriptionSpendLedger.markAmbiguous(fingerprint: fingerprint)
            throw SpeechmaticsError.ambiguousSubmission(
                "Speechmatics may have created a paid job, but Imba-Context did not receive its ID. The job will not be uploaded again automatically.")
        }
        guard let http = response as? HTTPURLResponse else {
            CloudTranscriptionSpendLedger.markAmbiguous(fingerprint: fingerprint)
            throw SpeechmaticsError.ambiguousSubmission(
                "Speechmatics returned no HTTP response, so Imba-Context cannot safely repeat the upload.")
        }
        guard http.statusCode == 201 else {
            if (500...599).contains(http.statusCode) {
                CloudTranscriptionSpendLedger.markAmbiguous(fingerprint: fingerprint)
                throw SpeechmaticsError.ambiguousSubmission(
                    "Speechmatics returned a server error without a job ID, so Imba-Context cannot safely repeat the upload.")
            }
            let error = classify(http: http, data: data)
            // Speechmatics refused to create a job, so no audio was processed
            // and nothing will be charged. A retryable rejection keeps its
            // reservation: the retry runs under the same fingerprint.
            if case .actionRequired = error { CloudTranscriptionSpendLedger.release(fingerprint: fingerprint) }
            throw error
        }
        guard let created = try? JSONDecoder().decode(SpeechmaticsCreateJobResponse.self, from: data),
              !created.id.isEmpty else {
            CloudTranscriptionSpendLedger.markAmbiguous(fingerprint: fingerprint)
            throw SpeechmaticsError.ambiguousSubmission(
                "Speechmatics accepted the upload without a readable job ID; Imba-Context will not upload it again automatically.")
        }
        return created.id
    }

    private func waitUntilDone(jobID: String, key: String) async throws {
        let deadline = Date().addingTimeInterval(configuration.timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            var components = URLComponents(url: jobURL(jobID), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "wait", value: String(configuration.pollWaitSeconds))]
            let (data, http) = try await get(url: components.url!, key: key)
            guard (200..<300).contains(http.statusCode) else { throw classify(http: http, data: data) }
            guard let response = try? JSONDecoder().decode(SpeechmaticsJobStatusResponse.self, from: data) else {
                throw SpeechmaticsError.invalidResponse("Speechmatics returned unreadable job status.")
            }
            switch response.job.status {
            case "done": return
            case _ where SpeechmaticsJobLifecycle.isTerminalFailure(response.job.status):
                let detail = response.job.errors?.map(\.message).joined(separator: "; ")
                    ?? "Speechmatics could not process this recording."
                throw SpeechmaticsError.rejected(detail)
            default: continue
            }
        }
        throw SpeechmaticsError.retryable(status: nil, retryAfter: Date().addingTimeInterval(60),
                                           message: "Speechmatics is still processing this recording.")
    }

    private func retrieveTranscript(jobID: String, key: String) async throws -> Data {
        var components = URLComponents(url: jobURL(jobID).appendingPathComponent("transcript"),
                                      resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "wait", value: String(configuration.pollWaitSeconds)),
                                 URLQueryItem(name: "format", value: "json-v2")]
        let (data, http) = try await get(url: components.url!, key: key)
        guard (200..<300).contains(http.statusCode) else { throw classify(http: http, data: data) }
        return data
    }

    private func get(url: URL, key: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = configuration.timeout
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw SpeechmaticsError.retryable(status: nil, retryAfter: nil,
                                                   message: "Speechmatics returned no HTTP response.")
            }
            return (data, http)
        } catch let error as SpeechmaticsError { throw error }
        catch {
            throw SpeechmaticsError.retryable(status: nil, retryAfter: Date().addingTimeInterval(30),
                                               message: "Speechmatics job retrieval was interrupted and can be resumed.")
        }
    }

    private func classify(http: HTTPURLResponse, data: Data) -> SpeechmaticsError {
        let envelope = try? JSONDecoder().decode(SpeechmaticsErrorEnvelope.self, from: data)
        let message = envelope?.message ?? envelope?.error ?? "Request rejected"
        if http.statusCode == 408 || http.statusCode == 429 || (500...599).contains(http.statusCode) {
            return .retryable(status: http.statusCode,
                              retryAfter: DeepgramTranscriptionProvider.retryAfter(
                                http.value(forHTTPHeaderField: "Retry-After")),
                              message: "Speechmatics temporarily rejected the request (HTTP \(http.statusCode)).")
        }
        return .actionRequired(status: http.statusCode, message: message)
    }

    func normalize(_ response: SpeechmaticsTranscriptResponse, sessionID: UUID, track: String,
                   digest: String, rawName: String? = nil) throws -> Transcript {
        var speakerIndexes: [String: Int] = [:]
        func speakerIndex(_ label: String?) -> Int? {
            guard let label, !label.isEmpty, label != "UU" else { return nil }
            if let existing = speakerIndexes[label] { return existing }
            let next = speakerIndexes.count
            speakerIndexes[label] = next
            return next
        }

        var words: [TranscriptWord] = []
        var segments: [TranscriptSegment] = []
        var segmentText = ""
        var segmentStart: Double?
        var segmentEnd: Double = 0
        var segmentSpeaker: Int?

        func flushSegment() {
            let text = segmentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let start = segmentStart, !text.isEmpty {
                segments.append(.init(start: start, duration: max(0, segmentEnd - start), text: text,
                                      track: track, speaker: segmentSpeaker, speakerConfidence: nil))
            }
            segmentText = ""; segmentStart = nil; segmentEnd = 0; segmentSpeaker = nil
        }
        func append(_ content: String, attachesToPrevious: Bool) {
            if segmentText.isEmpty { segmentText = content }
            else if attachesToPrevious { segmentText += content }
            else { segmentText += " " + content }
        }

        var sawSpeech = false
        for result in response.results {
            guard let alternative = result.alternatives.first else { continue }
            let isWord = result.type == "word"
            let isPunctuation = result.type == "punctuation"
            guard isWord || isPunctuation else { continue }

            if isWord {
                sawSpeech = true
                let speaker = speakerIndex(alternative.speaker)
                if segmentStart != nil, speaker != segmentSpeaker { flushSegment() }
                if segmentStart == nil {
                    segmentStart = result.startTime
                    segmentSpeaker = speaker
                }
                segmentEnd = max(segmentEnd, result.endTime)
                append(alternative.content, attachesToPrevious: false)
                words.append(.init(word: alternative.content, punctuatedWord: alternative.content,
                                   start: result.startTime, end: result.endTime,
                                   confidence: alternative.confidence, speaker: speaker,
                                   speakerConfidence: nil))
            } else {
                segmentEnd = max(segmentEnd, result.endTime)
                append(alternative.content, attachesToPrevious: result.attachesTo == "previous")
                if result.attachesTo == "previous", !words.isEmpty {
                    words[words.count - 1].punctuatedWord = (words.last?.punctuatedWord ?? words.last!.word)
                        + alternative.content
                }
            }
            if result.isEOS == true { flushSegment() }
        }
        flushSegment()

        // The check exists to catch diarization being off entirely, not the
        // isolated unknown speaker this same function maps to nil on purpose:
        // `UU` is Speechmatics' own label for a voice it could not attribute,
        // and one of them in a meeting with crosstalk must not discard every
        // attributed word of an already-paid transcript. `TranscriptSegment`
        // and `TranscriptWord` both take an optional speaker, and
        // `speakerLabeledText` falls back to the track label, so nil renders.
        if sawSpeech && (words.isEmpty || segments.isEmpty || speakerIndexes.isEmpty) {
            throw SpeechmaticsError.invalidResponse(
                "Speechmatics returned speech without complete speaker diarization; the active transcript was preserved.")
        }
        return Transcript(sessionID: sessionID, localeUsed: "multi", segments: segments,
                          status: .completed, source: "speechmatics:\(SpeechmaticsConfiguration.model)",
                          words: words,
                          providerMetadata: .init(provider: "speechmatics",
                                                  model: SpeechmaticsConfiguration.model,
                                                  requestID: response.job?.id, createdAt: Date(),
                                                  audioSHA256: digest,
                                                  optionsFingerprint: configuration.optionsFingerprint,
                                                  rawResponseFileName: rawName))
    }

    private func requestFingerprint(sessionID: UUID, digest: String, bytes: Int64) -> String {
        "speechmatics|\(sessionID.uuidString)|\(digest)|\(bytes)|\(String(format: "%.3f", duration))|\(configuration.optionsFingerprint)"
    }

    private func jobURL(_ id: String) -> URL { configuration.endpoint.appendingPathComponent(id) }

    private func persist(data: Data, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func multipartBody(fileURL: URL, boundary: String, fingerprint: String) throws -> URL {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-speechmatics-\(UUID().uuidString).multipart")
        do {
            _ = FileManager.default.createFile(atPath: outputURL.path, contents: nil)
            let output = try FileHandle(forWritingTo: outputURL)
            defer { try? output.close() }
            func write(_ value: String) throws { try output.write(contentsOf: Data(value.utf8)) }

            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"config\"\r\nContent-Type: application/json\r\n\r\n")
            try output.write(contentsOf: configuration.jobConfig(reference: fingerprint))
            try write("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"data_file\"; filename=\"\(fileURL.lastPathComponent)\"\r\nContent-Type: \(DeepgramTranscriptionProvider.contentType(for: fileURL))\r\n\r\n")
            let input = try FileHandle(forReadingFrom: fileURL)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
            try write("\r\n--\(boundary)--\r\n")
            return outputURL
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }
}

struct SpeechmaticsTranscriptResponse: Codable {
    var format: String?
    var job: Job?
    var results: [Result]

    struct Job: Codable { var id: String? }
    struct Result: Codable {
        var alternatives: [Alternative]
        var startTime: Double
        var endTime: Double
        var type: String
        var attachesTo: String?
        var isEOS: Bool?
        enum CodingKeys: String, CodingKey {
            case alternatives, type
            case startTime = "start_time"
            case endTime = "end_time"
            case attachesTo = "attaches_to"
            case isEOS = "is_eos"
        }
    }
    struct Alternative: Codable {
        var confidence: Double?
        var content: String
        var language: String?
        var speaker: String?
    }
}

private struct SpeechmaticsCreateJobResponse: Codable { var id: String; var status: String? }
struct SpeechmaticsJobStatusResponse: Codable {
    var job: Job
    struct Job: Codable {
        var id: String
        var status: String
        var errors: [JobError]?
        var tracking: Tracking?
        var config: Config?
    }
    struct Tracking: Codable { var reference: String? }
    struct Config: Codable { var tracking: Tracking? }
    struct JobError: Codable { var message: String }
}
enum SpeechmaticsJobIdentity {
    static func matches(jobID: String, returnedJobID: String, reference: String?,
                        expectedFingerprint: String) -> Bool {
        jobID == returnedJobID && !expectedFingerprint.isEmpty && reference == expectedFingerprint
    }
}

enum SpeechmaticsJobLifecycle {
    /// Statuses Speechmatics never advances past. `expired` belongs here with
    /// `rejected` and `deleted`: the transcript is gone from the provider, so
    /// polling the job until the timeout only delays the failure that lets the
    /// recording be transcribed again. `verifyExistingJob` already refuses the
    /// same three statuses.
    static let terminalFailureStatuses: Set<String> = ["rejected", "deleted", "expired"]

    static func isTerminalFailure(_ status: String) -> Bool {
        terminalFailureStatuses.contains(status)
    }
}

/// What a Speechmatics failure leaves behind for the next attempt.
enum SpeechmaticsTerminalJobRelease {
    /// True when the provider can never answer for this job again. Keeping a
    /// dead job ID pins the recording to Speechmatics for good: every Retry
    /// re-polls the same deleted job, and switching to on-device transcription
    /// is ignored because an accepted job ID outranks the engine preference.
    static func releasesJobID(_ error: SpeechmaticsError, hasJobID: Bool) -> Bool {
        guard hasJobID else { return false }
        switch error {
        case .rejected: return true
        case .actionRequired(let status, _): return status == 404 || status == 410
        default: return false
        }
    }

    /// The fingerprint the next attempt runs under. Releasing a dead job means
    /// the next attempt creates a *new* paid job, and the released job's
    /// fingerprint is already settled as `completed` in the spend ledger, where
    /// it would absorb the new reservation and hide the second charge from the
    /// monthly guard.
    static func nextFingerprint(_ current: String, releasingJobID: Bool,
                                attemptID: UUID = UUID()) -> String {
        guard releasingJobID else { return current }
        return SpeechmaticsManualRetryFingerprint.make(previous: current, attemptID: attemptID) ?? current
    }
}

enum SpeechmaticsManualRetryFingerprint {
    static func make(previous: String, attemptID: UUID) -> String? {
        guard previous.hasPrefix("speechmatics|") else { return nil }
        return "\(previous)|confirmed-new-attempt|\(attemptID.uuidString.lowercased())"
    }
}

enum SpeechmaticsRecoveryAuthorization {
    /// A checkpoint whose submission fingerprint was never persisted: the
    /// coordinator writes `false` before entering the provider and `true` only
    /// after the exact fingerprint is on disk, immediately before the POST. So
    /// this proves no Speechmatics job carries this recording's reference, and
    /// the next upload is a first attempt rather than a repeat. `nil` is legacy
    /// data written before the marker existed and stays refused.
    static func provesNoSubmission(_ checkpoint: CloudTranscriptionJob?) -> Bool {
        checkpoint?.providerJobID == nil && checkpoint?.speechmaticsSubmissionMayHaveBeenSent == false
    }

    static func canStartNewAttempt(confirmed: Bool, finished: Bool, hasAudio: Bool,
                                   isProcessing: Bool, jobStatus: TranscriptionJobStatus,
                                   checkpoint: CloudTranscriptionJob?) -> Bool {
        confirmed && finished && hasAudio && !isProcessing && jobStatus == .ambiguousBilling
            && checkpoint?.provider == .speechmatics && checkpoint?.providerJobID == nil
            && checkpoint?.providerRegion.flatMap(SpeechmaticsRegion.init(rawValue:)) != nil
            // A recording interrupted before its fingerprint was persisted has
            // no "speechmatics|…" fingerprint to show, and refusing it for that
            // left the audio with no way back into any engine.
            && (checkpoint?.requestFingerprint.hasPrefix("speechmatics|") == true
                || provesNoSubmission(checkpoint))
    }

    static func canAssociateExistingJob(jobStatus: TranscriptionJobStatus,
                                        checkpoint: CloudTranscriptionJob?) -> Bool {
        jobStatus == .ambiguousBilling && checkpoint?.provider == .speechmatics
            && checkpoint?.providerJobID == nil
            && checkpoint?.providerRegion.flatMap(SpeechmaticsRegion.init(rawValue:)) != nil
            && checkpoint?.requestFingerprint.hasPrefix("speechmatics|") == true
    }
}
private struct SpeechmaticsErrorEnvelope: Codable { var message: String?; var error: String? }
