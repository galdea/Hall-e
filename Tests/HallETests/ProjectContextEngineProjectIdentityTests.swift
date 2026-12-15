import Foundation
import Testing
@testable import HallE

/// A 409 `name_taken` reply carries whichever project already holds the name.
/// Adopting it would move a confirmed finding or segment into someone else's
/// project, so only a reply for the requested project id may be assigned to.
@Suite("ProjectContextEngine · cloud project identity")
struct ProjectContextEngineProjectIdentityTests {
    private func record(_ id: String, deleted: Bool = false) -> AccountProjectRecord {
        AccountProjectRecord(id: id, name: "Obra", revision: 1, deleted: deleted, archived: false)
    }

    @Test func acceptsCreatedOrExistingRecordWithSameID() throws {
        #expect(try ProjectContextEngineClient.acceptedCloudProjectID(
            status: 200, errorCode: nil, record: record("proj-a"), candidateCloudId: "proj-a") == "proj-a")
        // A replayed create answers name_taken with this very project: same identity.
        #expect(try ProjectContextEngineClient.acceptedCloudProjectID(
            status: 409, errorCode: "name_taken", record: record("proj-a"), candidateCloudId: "proj-a") == "proj-a")
        #expect(try ProjectContextEngineClient.acceptedCloudProjectID(
            status: 409, errorCode: "revision_conflict", record: record("proj-a"), candidateCloudId: " proj-a ") == "proj-a")
    }

    @Test func rejectsNameTakenByAnotherProject() {
        #expect(throws: ProjectContextClientError.apiError(status: 409, code: "project_identity_conflict")) {
            try ProjectContextEngineClient.acceptedCloudProjectID(
                status: 409, errorCode: "name_taken", record: record("proj-other"), candidateCloudId: "proj-a")
        }
        #expect(throws: ProjectContextClientError.apiError(status: 409, code: "project_identity_conflict")) {
            try ProjectContextEngineClient.acceptedCloudProjectID(
                status: 409, errorCode: "revision_conflict", record: record("proj-other"), candidateCloudId: "proj-a")
        }
        #expect(throws: ProjectContextClientError.apiError(status: 200, code: "project_identity_conflict")) {
            try ProjectContextEngineClient.acceptedCloudProjectID(
                status: 200, errorCode: nil, record: record("proj-other"), candidateCloudId: "proj-a")
        }
    }

    @Test func idsMatchIgnoringCase() throws {
        #expect(try ProjectContextEngineClient.acceptedCloudProjectID(
            status: 409, errorCode: "name_taken", record: record("Proj-A"), candidateCloudId: "proj-a") == "Proj-A")
    }

    @Test func rejectsDeletedOrMissingRecordAndOtherErrors() {
        #expect(throws: ProjectContextClientError.apiError(status: 409, code: "name_taken")) {
            try ProjectContextEngineClient.acceptedCloudProjectID(
                status: 409, errorCode: "name_taken", record: record("proj-a", deleted: true), candidateCloudId: "proj-a")
        }
        #expect(throws: ProjectContextClientError.apiError(status: 409, code: "name_taken")) {
            try ProjectContextEngineClient.acceptedCloudProjectID(
                status: 409, errorCode: "name_taken", record: nil, candidateCloudId: "proj-a")
        }
        #expect(throws: ProjectContextClientError.apiError(status: 200, code: "project_not_found")) {
            try ProjectContextEngineClient.acceptedCloudProjectID(
                status: 200, errorCode: nil, record: nil, candidateCloudId: "proj-a")
        }
        #expect(throws: ProjectContextClientError.apiError(status: 403, code: "forbidden")) {
            try ProjectContextEngineClient.acceptedCloudProjectID(
                status: 403, errorCode: "forbidden", record: nil, candidateCloudId: "proj-a")
        }
    }

    @Test func conflictHasReadableCopy() {
        let message = ProjectContextClientError.apiError(status: 409, code: "project_identity_conflict").errorDescription ?? ""
        #expect(!message.contains("HTTP"))
        #expect(!message.isEmpty)
    }

    @Test func ensureCloudProjectExistsDoesNotAdoptAnotherProjectOnNameTaken() async throws {
        let host = "identity-\(UUID().uuidString.lowercased()).example.invalid"
        ProjectIdentityFixtureHTTP.register(host: host) { _ in
            (409, try JSONSerialization.data(withJSONObject: [
                "error": "name_taken",
                "project": ["id": "someone-elses", "name": "Obra", "revision": 3, "deleted": false, "archived": false],
            ]))
        }
        defer { ProjectIdentityFixtureHTTP.unregister(host: host) }
        await #expect(throws: ProjectContextClientError.apiError(status: 409, code: "project_identity_conflict")) {
            try await ProjectContextEngineClient.ensureCloudProjectExists(
                origin: URL(string: "https://\(host)")!,
                bearerToken: "test-token",
                candidateCloudId: "mine",
                projectName: "Obra",
                session: ProjectIdentityFixtureHTTP.makeSession()
            )
        }
    }
}

private final class ProjectIdentityFixtureHTTP: URLProtocol {
    private static let lock = NSLock()
    private static var handlers: [String: (URLRequest) throws -> (Int, Data)] = [:]

    static func register(host: String, handler: @escaping (URLRequest) throws -> (Int, Data)) {
        lock.withLock { handlers[host] = handler }
    }

    static func unregister(host: String) {
        _ = lock.withLock { handlers.removeValue(forKey: host) }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProjectIdentityFixtureHTTP.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return lock.withLock { handlers[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let handler = Self.lock.withLock({ Self.handlers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
