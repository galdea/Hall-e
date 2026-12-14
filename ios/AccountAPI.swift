import Foundation

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
struct PhoneHTTPError: LocalizedError {
    let status: Int
    var errorDescription: String? { status == 401 ? "Tu sesión venció. Vuelve a iniciar sesión." : "No se pudo completar la solicitud. Revisa tu conexión o vuelve a intentarlo." }
}
struct PhoneAPI {
    let origin: URL
    var configuration: URLSessionConfiguration = .ephemeral
    static func validatedOrigin(_ value: String) -> URL? {
        guard let c = URLComponents(string: value), c.scheme == "https", c.host?.isEmpty == false,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.path.isEmpty || c.path == "/", let url = c.url else { return nil }
        return url
    }
    func request(_ method: String, _ path: String, token: String? = nil, body: [String: Any]? = nil, query: [URLQueryItem] = [], expectedStatus: Int? = nil) async throws -> Data {
        var components = URLComponents(url: origin.appendingPathComponent("account/v1/" + path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PhoneHTTPError(status: 0) }
        guard (200..<300).contains(http.statusCode) else { throw PhoneHTTPError(status: http.statusCode) }
        if let expectedStatus, http.statusCode != expectedStatus { throw PhoneHTTPError(status: http.statusCode) }
        return data
    }
    func deleteAccount(token: String, confirmation: String) async throws {
        guard confirmation.trimmingCharacters(in: .whitespacesAndNewlines) == "DELETE" else { throw CocoaError(.userCancelled) }
        struct Reply: Decodable { let status: String }
        let data = try await request("POST", "account/delete", token: token, body: ["confirmation": "DELETE"], expectedStatus: 202)
        guard try JSONDecoder().decode(Reply.self, from: data).status == "deleting" else { throw PhoneHTTPError(status: 0) }
    }
}
