import Foundation

final class Stub: URLProtocol {
    static var paths = [String]()
    static var rejectKey = false
    static var failStatus = false
    static var loseCreateResponse = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        Self.paths.append(url.path)
        if request.httpMethod == "POST" && Self.loseCreateResponse {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        if request.httpMethod != "POST" && Self.failStatus {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let body: String
        let status: Int
        if request.httpMethod == "POST" {
            body = #"{"id":"fixture"}"#; status = Self.rejectKey ? 401 : 201
        } else if url.path.hasSuffix("/transcript") {
            body = #"{"results":[{"type":"word","alternatives":[{"content":"Hola"}]},{"type":"punctuation","alternatives":[{"content":","}]},{"type":"word","alternatives":[{"content":"hello"}]}]}"#; status = 200
        } else {
            body = #"{"job":{"status":"done"}}"#; status = 200
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main struct SpeechCheck {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        let session = URLSession(configuration: config)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("recording.m4a")
        try Data("synthetic".utf8).write(to: file)
        let blocked = try? await Transcription.run(file: file, key: "fixture", region: .eu1, trainingDisabled: false, session: session)
        precondition(blocked == nil && Stub.paths.isEmpty)
        Stub.failStatus = true
        let interrupted = try? await Transcription.run(file: file, key: "fixture", region: .eu1, trainingDisabled: true, session: session)
        precondition(interrupted == nil && Stub.paths.count == 2)
        Stub.failStatus = false
        let wrongRegion = try? await Transcription.run(file: file, key: "fixture", region: .us1, trainingDisabled: true, session: session)
        precondition(wrongRegion == nil && Stub.paths.count == 2)
        let text = try await Transcription.run(file: file, key: "fixture", region: .eu1, trainingDisabled: true, session: session)
        precondition(text == "Hola, hello" && Stub.paths.filter { $0 == "/v2/jobs" }.count == 1)
        let unknown = dir.appendingPathComponent("uncertain.m4a")
        try Data("synthetic".utf8).write(to: unknown)
        Stub.loseCreateResponse = true
        _ = try? await Transcription.run(file: unknown, key: "fixture", region: .eu1, trainingDisabled: true, session: session)
        let count = Stub.paths.count
        Stub.loseCreateResponse = false
        let retry = try? await Transcription.run(file: unknown, key: "fixture", region: .eu1, trainingDisabled: true, session: session)
        precondition(retry == nil && Stub.paths.count == count)
        let rejected = dir.appendingPathComponent("rejected.m4a")
        try Data("synthetic".utf8).write(to: rejected)
        Stub.rejectKey = true
        let denied = try? await Transcription.run(file: rejected, key: "bad", region: .eu1, trainingDisabled: true, session: session)
        precondition(denied == nil)
        Stub.rejectKey = false
        let corrected = try await Transcription.run(file: rejected, key: "fixture", region: .eu1, trainingDisabled: true, session: session)
        precondition(corrected == text)
        let original = try Data(contentsOf: file)
        precondition(original == Data("synthetic".utf8))
        print("Speech OK: consent, resume, region boundary, uncertain submission and audio preservation")
    }
}
