import Foundation

struct MacArchiveStagingRetry: Error {}

struct MacArchiveAcknowledgment: Decodable {
    let meetingId: String
    let recordingId: String
    let sha256: String
    let structuredSHA256: String?
}

/// Bound every upload request while retaining the exact sorted JSON produced by
/// MacArchivePayload. The service can then validate each complete record before commit.
struct MacArchiveParts {
    struct Part {
        let type: String
        let data: String
    }
    static let limit = 64 * 1024
    let parts: [Part]

    init?(_ payload: MacArchivePayload) {
        var result: [Part] = []
        let text = Array(payload.text.utf8)
        var start = 0
        while start < text.count {
            var end = min(start + Self.limit, text.count)
            while end < text.count && (text[end] & 0xc0) == 0x80 { end -= 1 }
            result.append(.init(type: "text", data: String(decoding: text[start..<end], as: UTF8.self)))
            start = end
        }
        let structure = Data(payload.structure.utf8)
        let bytes = Array(structure)
        guard let header = structure.range(of: Data(",\"segments\":[".utf8)), header.upperBound <= Self.limit else { return nil }
        result.append(.init(type: "head", data: String(decoding: bytes[..<header.upperBound], as: UTF8.self)))
        var cursor = header.upperBound

        // The only compound values inside either array are its record objects.
        // Commas, braces and quotes inside transcript strings remain part of the text.
        func records(_ type: String) -> Bool {
            var groupStart = cursor
            while cursor < bytes.count && bytes[cursor] != 0x5d {
                let itemStart = cursor
                if bytes[cursor] == 0x2c { cursor += 1 }
                guard cursor < bytes.count, bytes[cursor] == 0x7b else { return false }
                var depth = 0, quoted = false, escaped = false
                repeat {
                    let byte = bytes[cursor]
                    if quoted {
                        if escaped { escaped = false }
                        else if byte == 0x5c { escaped = true }
                        else if byte == 0x22 { quoted = false }
                    } else if byte == 0x22 { quoted = true }
                    else if byte == 0x7b { depth += 1 }
                    else if byte == 0x7d { depth -= 1 }
                    cursor += 1
                } while cursor < bytes.count && depth > 0
                guard depth == 0, cursor - itemStart <= Self.limit else { return false }
                if cursor - groupStart > Self.limit {
                    result.append(.init(type: type, data: String(decoding: bytes[groupStart..<itemStart], as: UTF8.self)))
                    groupStart = itemStart
                }
            }
            if groupStart < cursor {
                result.append(.init(type: type, data: String(decoding: bytes[groupStart..<cursor], as: UTF8.self)))
            }
            return cursor < bytes.count
        }

        guard records("segments") else { return nil }
        let wordsHeader = Array("],\"version\":1,\"words\":[".utf8)
        if bytes[cursor...].starts(with: wordsHeader) {
            result.append(.init(type: "words-start", data: String(decoding: wordsHeader, as: UTF8.self)))
            cursor += wordsHeader.count
            guard records("words"), bytes[cursor...].elementsEqual("]}".utf8) else { return nil }
        } else if !bytes[cursor...].elementsEqual("],\"version\":1}".utf8) { return nil }
        result.append(.init(type: "end", data: String(decoding: bytes[cursor...], as: UTF8.self)))
        parts = result
    }

    func upload(payload: MacArchivePayload, body: [String: Any], path: String, account: AccountConnection,
                api: AccountAPI, validateOwner: @MainActor () throws -> Void) async throws -> MacArchiveAcknowledgment {
        let previous = body["previous"] as? [String: String]
        let identity = [payload.digest, payload.structuredDigest, previous?["sha256"] ?? "", previous?["structuredSHA256"] ?? ""].joined(separator: ":")
        let url = path + "/uploads/" + MacArchivePayload.digest(Data(identity.utf8))
        var manifest = body
        manifest.removeValue(forKey: "transcript")
        manifest.removeValue(forKey: "structuredTranscript")
        manifest["sha256"] = payload.digest
        manifest["bytes"] = payload.text.utf8.count
        manifest["structuredSHA256"] = payload.structuredDigest
        manifest["structuredBytes"] = payload.structure.utf8.count
        manifest["parts"] = parts.count
        struct Progress: Decodable { let nextPart: Int }
        let token = account.credentials.token
        // A temporary staging collision carries no commit decision. The next begin
        // supplies the authoritative resume offset, including parts accepted by a peer.
        func send(_ method: String, _ path: String, body: [String: Any]) async throws -> Data {
            try await validateOwner()
            do { return try await api.request(method, path, token: token, body: body).1 }
            catch AccountAgendaError.response(409, let code) where
                ["archive_part_out_of_order", "archive_upload_conflict", "archive_incomplete"].contains(code) {
                throw MacArchiveStagingRetry()
            }
        }
        let initial = try await send("PUT", url, body: manifest)
        let decoder = JSONDecoder()
        if let finished = try? decoder.decode(MacArchiveAcknowledgment.self, from: initial) { return finished }
        var next = try decoder.decode(Progress.self, from: initial).nextPart
        guard (0...parts.count).contains(next) else { throw AccountAgendaError.invalidResponse }
        while next < parts.count {
            try Task.checkCancellation()
            let part = parts[next]
            let data = try await send("PUT", url + "/parts/\(next)", body: ["type": part.type, "data": part.data])
            let result = try decoder.decode(Progress.self, from: data)
            guard result.nextPart > next, result.nextPart <= parts.count else { throw AccountAgendaError.invalidResponse }
            next = result.nextPart
        }
        let committed = try await send("POST", url + "/commit", body: [:])
        return try decoder.decode(MacArchiveAcknowledgment.self, from: committed)
    }
}
