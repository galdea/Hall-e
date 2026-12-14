import Foundation

final class MockAccountProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))!
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
@main struct AccountCheck {
    static func main() async throws {
        precondition(PhoneAPI.validatedOrigin("https://example.test") != nil)
        for bad in ["", "http://example.test", "https://user@example.test", "https://example.test/path", "https://example.test?x=1"] { precondition(PhoneAPI.validatedOrigin(bad) == nil) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAccountProtocol.self]
        let api = PhoneAPI(origin: URL(string: "https://example.test")!, configuration: config)
        MockAccountProtocol.handler = { request in
            precondition(request.url?.absoluteString == "https://example.test/account/v1/auth/browser/start")
            precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
            precondition(request.httpMethod == "POST")
            precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            return (200, Data("{\"url\":\"https://accounts.google.com/o/oauth2/v2/auth\",\"pollToken\":\"synthetic\"}".utf8))
        }
        _ = try await api.request("POST", "auth/browser/start", body: ["provider": "google", "link": false])
        MockAccountProtocol.handler = { request in
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
            precondition(request.url?.path == "/account/v1/meetings")
            return (200, Data("{\"meetings\":[]}".utf8))
        }
        _ = try await api.request("GET", "meetings", token: "synthetic-token")
        MockAccountProtocol.handler = { request in
            let c = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            precondition(c.path == "/account/v1/meetings")
            precondition(c.queryItems == [URLQueryItem(name: "transcripts", value: "lazy")])
            return (200, Data("{\"meetings\":[]}".utf8))
        }
        _ = try await api.request("GET", "meetings", token: "synthetic-token", query: [URLQueryItem(name: "transcripts", value: "lazy")])
        MockAccountProtocol.handler = { request in
            let c = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            precondition(c.path == "/account/v1/context/projects/project-id/meetings/shared/meeting-id")
            precondition(c.queryItems == [URLQueryItem(name: "ownerUserId", value: "owner-id")])
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
            return (200, Data("{\"meeting\":{\"transcriptText\":\"example\"}}".utf8))
        }
        _ = try await api.request("GET", "context/projects/project-id/meetings/shared/meeting-id", token: "synthetic-token", query: [URLQueryItem(name: "ownerUserId", value: "owner-id")])
        MockAccountProtocol.handler = { _ in (401, Data()) }
        do { _ = try await api.request("GET", "meetings", token: "invalid"); fatalError("Expected failure") } catch let error as PhoneHTTPError { precondition(error.status == 401) }
        MockAccountProtocol.handler = { request in
            precondition(request.httpMethod == "POST")
            precondition(request.url?.path == "/account/v1/account/delete")
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
            let bodyData: Data
            if let direct = request.httpBody { bodyData = direct }
            else {
                guard let stream = request.httpBodyStream else { fatalError("Expected request body") }
                stream.open()
                defer { stream.close() }
                var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count >= 0 else { fatalError("Body stream failed") }
                    if count == 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
                bodyData = data
            }
            let body = try JSONSerialization.jsonObject(with: bodyData) as! [String: String]
            precondition(body["confirmation"] == "DELETE")
            return (202, Data("{\"status\":\"deleting\"}".utf8))
        }
        try await api.deleteAccount(token: "synthetic-token", confirmation: " DELETE ")
        do { try await api.deleteAccount(token: "synthetic-token", confirmation: "wrong"); fatalError("Expected confirmation failure") }
        catch let error as CocoaError { precondition(error.code == .userCancelled) }
        MockAccountProtocol.handler = { _ in (200, Data("{\"status\":\"deleting\"}".utf8)) }
        do { try await api.deleteAccount(token: "synthetic-token", confirmation: "DELETE"); fatalError("Expected status failure") }
        catch let error as PhoneHTTPError { precondition(error.status == 200) }
        MockAccountProtocol.handler = { _ in (202, Data("{\"status\":\"other\"}".utf8)) }
        do { try await api.deleteAccount(token: "synthetic-token", confirmation: "DELETE"); fatalError("Expected reply failure") }
        catch is PhoneHTTPError { }
        MockAccountProtocol.handler = { _ in (403, Data()) }
        do { try await api.deleteAccount(token: "synthetic-token", confirmation: "DELETE"); fatalError("Expected server refusal") }
        catch let error as PhoneHTTPError { precondition(error.status == 403) }
        print("Account request checks passed")
    }
}
