import Foundation

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
struct PhoneHTTPError: LocalizedError {
    let status: Int
    let errorCode: String?
    init(status: Int, errorCode: String? = nil) {
        self.status = status
        self.errorCode = errorCode
    }
    var errorDescription: String? { status == 401 ? "Tu sesión venció. Vuelve a iniciar sesión." : "No se pudo completar la solicitud. Revisa tu conexión o vuelve a intentarlo." }
}

struct PhoneProjectContextProject: Decodable {
    let id: String
    let name: String
    let org: String?
    let role: String?
    let historicalScope: String?
}
struct PhoneProjectContextCounts: Decodable {
    let blocked: Int?
    let openTasks: Int?
    let completedTasks: Int?
    let activeDecisions: Int?
    let unverifiedClaims: Int?
    let ideas: Int?
    let pendingReview: Int?
    let meetings: Int?
    let emails: Int?
}
struct PhoneProjectContextCapabilities: Decodable {
    let read: Bool?
    let write: Bool?
    let export: Bool?
}
struct PhoneProjectContextSource: Decodable {
    let type: String?
    let id: String?
    let segmentId: String?
    let occurredAt: String?
    let quote: String?
}
struct PhoneProjectContextTask: Decodable, Identifiable {
    let id: String
    let title: String
    let status: String?
    let priority: String?
    let ownerPersonId: String?
    let ownerName: String?
    let dueDate: String?
    let initiativeTag: String?
    let dependsOn: [String]?
    let blocks: [String]?
    let githubIssueUrl: String?
    let updatedAt: String?
    let source: PhoneProjectContextSource?

    var ownerId: String? { ownerPersonId }

    private enum CodingKeys: String, CodingKey {
        case id, title, status, priority, ownerPersonId, ownerId, ownerName
        case dueDate, initiativeTag, dependsOn, blocks, githubIssueUrl, updatedAt, source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        priority = try c.decodeIfPresent(String.self, forKey: .priority)
        ownerPersonId = try c.decodeIfPresent(String.self, forKey: .ownerPersonId)
            ?? c.decodeIfPresent(String.self, forKey: .ownerId)
        ownerName = try c.decodeIfPresent(String.self, forKey: .ownerName)
        dueDate = try c.decodeIfPresent(String.self, forKey: .dueDate)
        initiativeTag = try c.decodeIfPresent(String.self, forKey: .initiativeTag)
        dependsOn = try c.decodeIfPresent([String].self, forKey: .dependsOn)
        blocks = try c.decodeIfPresent([String].self, forKey: .blocks)
        githubIssueUrl = try c.decodeIfPresent(String.self, forKey: .githubIssueUrl)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        source = try c.decodeIfPresent(PhoneProjectContextSource.self, forKey: .source)
    }
}
struct PhoneProjectContextIdea: Decodable, Identifiable {
    let id: String
    let title: String
    let notes: String?
    let status: String?
    let initiativeTag: String?
    let updatedAt: String?
    let source: PhoneProjectContextSource?
}
struct PhoneProjectContextMeeting: Decodable, Identifiable {
    let id: String
    let title: String
    let date: String?
    let source: String?
    let initiatives: [String]?
}
struct PhoneProjectContextEmail: Decodable, Identifiable {
    let id: String
    let subject: String?
    let summary: String?
    let date: String?
    let untrusted: Bool?
}
struct PhoneProjectContextEntity: Decodable, Identifiable {
    let id: String
    let kind: String?
    let artifactKind: String?
    let claimStatus: String?
    let title: String
    let bodyMd: String?
    let supersedesId: String?
    let supersedesItemId: String?
    let addressesId: String?
    let addressesItemId: String?
    let verifiedByIds: [String]?
    let repoFullName: String?
    let sourceRef: String?
    let excerptQuote: String?
    let untrusted: Bool?
    let untrustedEvidence: Bool?
    let source: PhoneProjectContextSource?
}
struct PhoneProjectContextEntities: Decodable {
    let tasks: [PhoneProjectContextTask]?
    let decisions: [PhoneProjectContextEntity]?
    let ideas: [PhoneProjectContextIdea]?
    let evidence: [PhoneProjectContextEntity]?
    let interviews: [PhoneProjectContextEntity]?
    let meetings: [PhoneProjectContextMeeting]?
    let emails: [PhoneProjectContextEmail]?
}
struct PhoneProjectContextBundle: Decodable {
    let schema: String?
    let project: PhoneProjectContextProject?
    let projectId: String?
    let projectName: String?
    let ownerUserId: String?
    let role: String?
    let historicalScope: String?
    let publicationsCount: Int?
    let implementationVerified: Bool?
    let counts: PhoneProjectContextCounts?
    let capabilities: PhoneProjectContextCapabilities?
    let entities: PhoneProjectContextEntities?
    let technical_evidence: [PhoneProjectContextEntity]?
    let technical_decisions: [PhoneProjectContextEntity]?
    let stakeholder_interviews: [PhoneProjectContextEntity]?
    let contextMarkdown: String?
    let tasksMarkdown: String?
    let decisionsMarkdown: String?
    let projectMarkdown: String?
    let truncated: [String: Int]?

    var resolvedProjectId: String { projectId ?? project?.id ?? "" }
    var resolvedProjectName: String { projectName ?? project?.name ?? "" }
    var resolvedRole: String { role ?? project?.role ?? "guest" }
    var resolvedHistoricalScope: String { historicalScope ?? project?.historicalScope ?? "from_join" }
    var canExport: Bool { capabilities?.export ?? (resolvedRole != "guest") }
    var taskItems: [PhoneProjectContextTask] { entities?.tasks ?? [] }
    var evidenceItems: [PhoneProjectContextEntity] { entities?.evidence ?? technical_evidence ?? [] }
    var decisionItems: [PhoneProjectContextEntity] { entities?.decisions ?? technical_decisions ?? [] }
    var ideaItems: [PhoneProjectContextIdea] { entities?.ideas ?? [] }
    var interviewItems: [PhoneProjectContextEntity] { entities?.interviews ?? stakeholder_interviews ?? [] }
    var meetingItems: [PhoneProjectContextMeeting] { entities?.meetings ?? [] }
    var emailItems: [PhoneProjectContextEmail] { entities?.emails ?? [] }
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
        guard (200..<300).contains(http.statusCode) else {
            let errorCode = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw PhoneHTTPError(status: http.statusCode, errorCode: errorCode)
        }
        if let expectedStatus, http.statusCode != expectedStatus { throw PhoneHTTPError(status: http.statusCode) }
        return data
    }
    func projectBundle(token: String, projectId: String, ownerUserId: String? = nil) async throws -> PhoneProjectContextBundle {
        var query: [URLQueryItem] = []
        if let ownerUserId, !ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        let data = try await request("GET", "context/projects/\(projectId)/bundle", token: token, query: query)
        return try JSONDecoder().decode(PhoneProjectContextBundle.self, from: data)
    }
    func deleteAccount(token: String, confirmation: String) async throws {
        guard confirmation.trimmingCharacters(in: .whitespacesAndNewlines) == "DELETE" else { throw CocoaError(.userCancelled) }
        struct Reply: Decodable { let status: String }
        let data = try await request("POST", "account/delete", token: token, body: ["confirmation": "DELETE"], expectedStatus: 202)
        guard try JSONDecoder().decode(Reply.self, from: data).status == "deleting" else { throw PhoneHTTPError(status: 0) }
    }
}
