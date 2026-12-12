import Foundation

final class Stub: URLProtocol {
    static var paths = [String]()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        Self.paths.append(url.path)
        let body: String
        switch Self.paths.count {
        case 1:
            precondition(request.httpMethod == "POST")
            body = #"{"id":"fixture"}"#
        case 2: body = #"{"job":{"status":"done"}}"#
        case 3: body = #"{"results":[{"type":"word","alternatives":[{"content":"Hola"}]},{"type":"punctuation","alternatives":[{"content":","}]},{"type":"word","alternatives":[{"content":"hello"}]}]}"#
        default: fatalError("Unexpected request")
        }
        let response = HTTPURLResponse(url: url, statusCode: Self.paths.count == 1 ? 201 : 200, httpVersion: nil, headerFields: nil)!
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
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("synthetic".utf8).write(to: file)
        let blocked = try? await Transcription.run(file: file, key: "fixture", region: .eu1, trainingDisabled: false, session: session)
        precondition(blocked == nil && Stub.paths.isEmpty)
        let text = try await Transcription.run(file: file, key: "fixture", region: .eu1, trainingDisabled: true, session: session)
        precondition(text == "Hola, hello" && Stub.paths.last == "/v2/jobs/fixture/transcript")
        print("Speech OK: blocked before consent, mock upload, job, bilingual text and punctuation")
    }
}
