import Foundation
import Security

/// User initiated Speechmatics transcription for the iPhone app.
/// Call `run` only after the user has chosen to send this audio for cloud
/// processing. The key is sent in the Authorization header and is never logged.
enum Transcription {
    private static let keychainService = "app.halle.iphone.speechmatics"
    private static let keychainAccount = "api-key"
    enum Region: String, Codable { case us1, eu1 }

    // A marker is written before creating a billable job. If the response is
    // lost, its outcome is unknowable and another POST must not be attempted.
    private struct PendingJob: Codable {
        let region: Region
        let id: String?
    }

    private static func pendingURL(for file: URL) -> URL {
        file.deletingPathExtension().appendingPathExtension("speechmatics-job.json")
    }

    private struct CreatedJob: Decodable {
        let id: String
    }

    private struct JobStatus: Decodable {
        let job: Job
        struct Job: Decodable { let status: String }
    }

    private struct TranscriptResponse: Decodable {
        let results: [Result]
        struct Result: Decodable {
            let type: String
            let alternatives: [Alternative]?
        }
        struct Alternative: Decodable { let content: String }
    }

    private enum TranscriptionError: LocalizedError {
        case invalidResponse
        case httpStatus(Int)
        case rejected(String)
        case timedOut
        case unknownJob
        case regionMismatch

        var errorDescription: String? {
            switch self {
            case .invalidResponse: return "No pudimos leer la respuesta de Speechmatics."
            case .httpStatus(let code): return "Speechmatics rechazó la solicitud (HTTP \(code))."
            case .rejected(let status): return "Speechmatics no pudo procesar esta grabación (\(status))."
            case .timedOut: return "Speechmatics sigue procesando la grabación. Vuelve a intentarlo más tarde."
            case .unknownJob: return "No se pudo confirmar si Speechmatics creó el trabajo. Revisa tu cuenta antes de volver a enviar este audio para evitar un cobro duplicado."
            case .regionMismatch: return "Selecciona la región usada al enviar este audio por primera vez."
            }
        }
    }

    /// Uploads one audio file for automatic Spanish and English transcription.
    /// This method performs network requests; invoke it only in response to the
    /// user's explicit transcription action.
    static func run(file: URL, key: String, region: Region, trainingDisabled: Bool, session: URLSession = .shared) async throws -> String {
        guard trainingDisabled else { throw CocoaError(.userCancelled) }
        let endpoint = URL(string: "https://\(region.rawValue).asr.api.speechmatics.com/v2/jobs/")!
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw TranscriptionError.httpStatus(401) }

        let pending = pendingURL(for: file)
        let jobID: String
        if FileManager.default.fileExists(atPath: pending.path) {
            // Corrupt or incomplete state also fails closed: it may represent a
            // successful POST whose response could not be saved.
            guard let data = try? Data(contentsOf: pending),
                  let saved = try? JSONDecoder().decode(PendingJob.self, from: data) else {
                throw TranscriptionError.unknownJob
            }
            guard saved.region == region else { throw TranscriptionError.regionMismatch }
            guard let id = saved.id, !id.isEmpty else { throw TranscriptionError.unknownJob }
            jobID = id
        } else {
            let boundary = "Speechmatics-\(UUID().uuidString)"
            let config: [String: Any] = [
                "type": "transcription",
                "transcription_config": [
                    "model": "melia-1",
                    "language": "multi",
                    "diarization": "speaker"
                ]
            ]
            let configData = try JSONSerialization.data(withJSONObject: config)
            var body = Data()
            body.appendUTF8("--\(boundary)\r\nContent-Disposition: form-data; name=\"config\"\r\nContent-Type: application/json\r\n\r\n")
            body.append(configData)
            body.appendUTF8("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"data_file\"; filename=\"audio.m4a\"\r\nContent-Type: \(Self.contentType(for: file))\r\n\r\n")
            let upload = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: upload) }
            try body.write(to: upload, options: .atomic)
            let source = try FileHandle(forReadingFrom: file)
            let target = try FileHandle(forWritingTo: upload)
            try target.seekToEnd()
            while let chunk = try source.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                try target.write(contentsOf: chunk)
            }
            try target.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
            try source.close()
            try target.close()

            var createURL = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
            createURL.queryItems = [URLQueryItem(name: "wait", value: "0"),
                                    URLQueryItem(name: "format", value: "json-v2")]
            var request = URLRequest(url: createURL.url!)
            request.httpMethod = "POST"
            request.timeoutInterval = 120
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

            try JSONEncoder().encode(PendingJob(region: region, id: nil)).write(to: pending, options: .withoutOverwriting)
            let (createdData, createdResponse) = try await session.upload(for: request, fromFile: upload)
            guard let createdHTTP = createdResponse as? HTTPURLResponse else {
                throw TranscriptionError.invalidResponse
            }
            guard createdHTTP.statusCode == 201 else {
                // A definitive rejection is safe to retry after correcting credentials or the request.
                if [400, 401, 403, 413, 415, 422].contains(createdHTTP.statusCode) {
                    try FileManager.default.removeItem(at: pending)
                    throw TranscriptionError.httpStatus(createdHTTP.statusCode)
                }
                throw TranscriptionError.unknownJob
            }
            guard let job = try? JSONDecoder().decode(CreatedJob.self, from: createdData), !job.id.isEmpty else {
                throw TranscriptionError.invalidResponse
            }
            try JSONEncoder().encode(PendingJob(region: region, id: job.id)).write(to: pending, options: .atomic)
            jobID = job.id
        }

        let jobURL = endpoint.appendingPathComponent(jobID)
        let deadline = Date().addingTimeInterval(60 * 60)
        while Date() < deadline {
            try Task.checkCancellation()
            var statusComponents = URLComponents(url: jobURL, resolvingAgainstBaseURL: false)!
            statusComponents.queryItems = [URLQueryItem(name: "wait", value: "30")]
            var statusRequest = URLRequest(url: statusComponents.url!)
            statusRequest.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
            statusRequest.timeoutInterval = 60
            let (statusData, statusResponse) = try await session.data(for: statusRequest)
            guard let statusHTTP = statusResponse as? HTTPURLResponse else {
                throw TranscriptionError.invalidResponse
            }
            guard (200..<300).contains(statusHTTP.statusCode) else {
                throw TranscriptionError.httpStatus(statusHTTP.statusCode)
            }
            guard let status = try? JSONDecoder().decode(JobStatus.self, from: statusData) else {
                throw TranscriptionError.invalidResponse
            }
            if status.job.status == "done" { break }
            if ["rejected", "deleted", "expired"].contains(status.job.status) {
                throw TranscriptionError.rejected(status.job.status)
            }
            if Date() >= deadline { throw TranscriptionError.timedOut }
            try await Task.sleep(nanoseconds: 3_000_000_000)
        }
        guard Date() < deadline else { throw TranscriptionError.timedOut }

        var transcriptComponents = URLComponents(
            url: jobURL.appendingPathComponent("transcript"), resolvingAgainstBaseURL: false)!
        transcriptComponents.queryItems = [URLQueryItem(name: "format", value: "json-v2")]
        var transcriptRequest = URLRequest(url: transcriptComponents.url!)
        transcriptRequest.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        transcriptRequest.timeoutInterval = 120
        let (transcriptData, transcriptResponse) = try await session.data(for: transcriptRequest)
        guard let transcriptHTTP = transcriptResponse as? HTTPURLResponse else {
            throw TranscriptionError.invalidResponse
        }
        guard (200..<300).contains(transcriptHTTP.statusCode) else {
            throw TranscriptionError.httpStatus(transcriptHTTP.statusCode)
        }
        guard let transcript = try? JSONDecoder().decode(TranscriptResponse.self, from: transcriptData) else {
            throw TranscriptionError.invalidResponse
        }
        var text = ""
        for result in transcript.results {
            guard let token = result.alternatives?.first?.content else { continue }
            if result.type == "word" { text += (text.isEmpty ? "" : " ") + token }
            if result.type == "punctuation" { text += token }
        }
        guard !text.isEmpty else { throw TranscriptionError.invalidResponse }
        return text
    }

    /// Saves the API key in this device's Keychain. An empty or whitespace-only
    /// value removes the saved key.
    static func saveKey(_ key: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        if value.isEmpty {
            let status = SecItemDelete(identity as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError.status(status)
            }
            return
        }

        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var newItem = identity
            attributes.forEach { newItem[$0.key] = $0.value }
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.status(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainError.status(status)
        }
    }

    /// Returns the saved API key, or an empty string when no key is stored.
    static func loadKey() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else { return "" }
        return key
    }

    private enum KeychainError: Error { case status(OSStatus) }

    private static func contentType(for file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "wav": return "audio/wav"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "mp4": return "video/mp4"
        case "ogg": return "audio/ogg"
        case "flac": return "audio/flac"
        default: return "application/octet-stream"
        }
    }
}

private extension Data {
    mutating func appendUTF8(_ string: String) { append(contentsOf: string.utf8) }
}
