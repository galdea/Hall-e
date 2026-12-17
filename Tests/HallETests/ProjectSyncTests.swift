import Foundation
import SwiftUI
import Testing
@testable import HallE

// MARK: - A fake account service, transcribed from coordinator/src/account-projects.mjs

/// `projectName` from `coordinator/src/account-meetings.mjs`, transcribed rather than approximated.
/// Both details matter, because a fake that refuses what the service accepts hides a client bug:
/// JavaScript's `trim` takes U+FEFF and leaves U+0085, which is the opposite of Swift's
/// `.whitespacesAndNewlines`; and the service rejects only C0 and DEL, where Swift's
/// `.controlCharacters` would also reject the C1 range and every format character.
private func projectName(_ value: String) -> String? {
    let jsWhitespace: (Unicode.Scalar) -> Bool = { scalar in
        switch scalar.value {
        case 0x09...0x0d, 0x20, 0xa0, 0x1680, 0x2000...0x200a,
             0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff: true
        default: false
        }
    }
    var scalars = Array(value.unicodeScalars)
    while let first = scalars.first, jsWhitespace(first) { scalars.removeFirst() }
    while let last = scalars.last, jsWhitespace(last) { scalars.removeLast() }
    let name = String(String.UnicodeScalarView(scalars))
    guard !name.isEmpty, name.utf16.count <= 120,
          !scalars.contains(where: { $0.value <= 0x1f || $0.value == 0x7f }) else { return nil }
    return name
}

/// URLProtocol answers on its own loading thread, so every access goes through one recursive lock:
/// a `beforeWrite` hook writes to the same service from inside a write.
private final class FakeProjectService: @unchecked Sendable {
    struct Row {
        var id: String
        var name: String?
        var revision: Int
        var deleted: Bool
        var archived: Bool
        var key: String?
    }

    private let lock = NSRecursiveLock()
    private var storage: [Row] = []
    /// Meetings still linked to a project, which is what makes a delete `project_in_use`.
    private var linkedMeetings: [String: Int] = [:]
    private var version = String(repeating: "a", count: 32)
    private var feature = true
    private var writes: [(id: String, body: [String: Any])] = []
    private var reads = 0
    private var beforeWrite: (() -> Void)?
    private var offline = false
    var invitationFeature = false
    private var invitationEmails: [String] = []
    var invitedEmails: [String] { locked { invitationEmails } }

    /// The registry is unreachable while the rest of the service answers, which is what a flaky
    /// network looks like to the Mac: the agenda syncs and the project queue waits.
    var projectsOffline: Bool {
        get { locked { offline } }
        set { locked { offline = newValue } }
    }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    var rows: [Row] { locked { storage } }
    var projectWrites: [(id: String, body: [String: Any])] { locked { writes } }
    var projectReads: Int { locked { reads } }
    var projectSync: Bool {
        get { locked { feature } }
        set { locked { feature = newValue } }
    }

    func link(_ id: String, meetings: Int) { locked { linkedMeetings[id] = meetings } }

    /// Lets a test answer one request as another device would have, mid-flight.
    func onNextWrite(_ block: (() -> Void)?) { locked { beforeWrite = block } }

    private func bump() {
        version = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    func record(_ row: Row) -> [String: Any] {
        ["id": row.id, "name": (row.deleted ? nil : row.name) ?? NSNull(), "revision": row.revision,
         "deleted": row.deleted, "archived": row.archived]
    }

    @discardableResult
    func seed(_ name: String, id: String = UUID().uuidString.lowercased(), archived: Bool = false) -> Row {
        locked {
            let row = Row(id: id, name: name, revision: 1, deleted: false, archived: archived,
                          key: ProjectNameKey.key(name))
            storage.append(row)
            bump()
            return row
        }
    }

    func list(since: String?) -> (Int, [String: Any]) {
        locked {
            reads += 1
            if let since, since == version { return (200, ["unchanged": true, "version": version]) }
            return (200, ["version": version, "projects": storage.sorted { $0.id < $1.id }.map(record)])
        }
    }

    @discardableResult
    func put(_ id: String, _ body: [String: Any]) -> (Int, [String: Any]) {
        locked { write(id, body) }
    }

    private func write(_ id: String, _ body: [String: Any]) -> (Int, [String: Any]) {
        writes.append((id, body))
        beforeWrite?()
        let invalid: (Int, [String: Any]) = (400, ["error": "invalid_project"])
        guard let base = body["baseRevision"] as? Int, base >= 0 else { return invalid }
        if let flag = body["deleted"], !(flag is Bool) { return invalid }
        if let flag = body["archived"], !(flag is Bool) { return invalid }
        let deleted = (body["deleted"] as? Bool) == true
        if deleted && base == 0 { return invalid }
        let archived = body["archived"] as? Bool
        var name: String?
        var key: String?
        if !deleted {
            if let raw = body["name"] {
                guard let text = raw as? String, let trimmed = projectName(text) else { return invalid }
                let normalised = ProjectNameKey.key(trimmed)
                guard !normalised.isEmpty else { return invalid }
                name = trimmed
                key = normalised
            } else {
                guard base != 0, archived != nil else { return invalid }
            }
        }

        if base == 0 {
            if let before = storage.first(where: { $0.id == id }) {
                let conflicted = before.deleted || before.key != key
                return (409, ["error": conflicted ? "revision_conflict" : "name_taken", "project": record(before)])
            }
            if let holder = storage.first(where: { !$0.deleted && $0.key == key }) {
                return (409, ["error": "name_taken", "project": record(holder)])
            }
            let row = Row(id: id, name: name, revision: 1, deleted: false, archived: archived == true, key: key)
            storage.append(row)
            bump()
            return (200, ["project": record(row)])
        }

        guard let index = storage.firstIndex(where: { $0.id == id }) else { return (404, ["error": "not_found"]) }
        let before = storage[index]
        if before.revision != base || before.deleted {
            return (409, ["error": "revision_conflict", "project": record(before)])
        }
        if deleted {
            let linked = linkedMeetings[id] ?? 0
            if linked > 0 { return (409, ["error": "project_in_use", "meetings": linked]) }
            storage[index].deleted = true
            storage[index].name = nil
            storage[index].key = nil
            storage[index].revision += 1
            bump()
            return (200, ["project": record(storage[index])])
        }
        let nextKey = key ?? before.key
        if let holder = storage.first(where: { !$0.deleted && $0.key == nextKey && $0.id != id }) {
            return (409, ["error": "name_taken", "project": record(holder)])
        }
        if let name { storage[index].name = name }
        storage[index].key = nextKey
        storage[index].archived = archived ?? before.archived
        storage[index].revision += 1
        bump()
        return (200, ["project": record(storage[index])])
    }

    func reply(_ request: URLRequest, body: [String: Any]) throws -> (Int, Data) {
        let path = request.url!.path
        func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        if path.hasSuffix("/auth/email/start") { return (200, try json(["challengeId": "c1"])) }
        if path.hasSuffix("/auth/email/verify") {
            return (200, try json(["userId": "fake-user", "token": "fake-token", "expiresAt": 4_102_444_800_000]))
        }
        if path.hasSuffix("/auth/session") {
            return (200, try json(["userId": "fake-user", "features": ["accountDeletion": false, "lazyTranscripts": false,
                                                "projectSync": projectSync, "sharedProjects": invitationFeature,
                                                "idempotentInvitations": invitationFeature]]))
        }
        if path.contains("/context/projects/"), path.hasSuffix("/memberships"), request.httpMethod == "GET" {
            let id = String(path.split(separator: "/").dropLast().last!)
            return (200, try json(["projectId": id, "ownerUserId": "fake-user", "role": "owner",
                                   "historicalScope": "full_project", "memberships": [], "pendingInvitationEmails": invitedEmails]))
        }
        if path.contains("/context/projects/"), path.hasSuffix("/invitations"), request.httpMethod == "POST" {
            let id = String(path.split(separator: "/").dropLast().last!)
            let email = body["targetEmail"] as? String ?? ""
            locked { invitationEmails.append(email) }
            return (201, try json(["ok": true, "invitationId": UUID().uuidString, "token": "synthetic",
                                   "ownerUserId": "fake-user", "projectId": id, "targetEmail": email,
                                   "role": "member", "historicalScope": "from_join", "explicitItemIds": [],
                                   "requiresApproval": false, "expiresAt": 4_102_444_800_000.0]))
        }
        if path.hasSuffix("/meetings"), request.httpMethod == "GET" {
            return (200, try json(["version": String(repeating: "b", count: 32), "meetings": []]))
        }
        if path.contains("/projects"), projectsOffline {
            return (503, try json(["error": "unavailable"]))
        }
        if path.hasSuffix("/projects"), request.httpMethod == "GET" {
            let since = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "since" }?.value
            let (status, payload) = list(since: since)
            return (status, try json(payload))
        }
        if path.contains("/projects/"), request.httpMethod == "PUT" {
            let (status, payload) = put(String(path.split(separator: "/").last!), body)
            return (status, try json(payload))
        }
        return (404, Data())
    }
}

private final class ProjectFixtureHTTP: URLProtocol {
    nonisolated(unsafe) static var reply: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "projects.example.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let reply = Self.reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        do {
            let (status, data) = try reply(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private func requestBody(_ request: URLRequest) -> [String: Any] {
    let data: Data
    if let direct = request.httpBody { data = direct }
    else if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&chunk, maxLength: chunk.count)
            if read <= 0 { break }
            buffer.append(chunk, count: read)
        }
        data = buffer
    } else { return [:] }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}

/// A signed-in Mac with its own `aliases.json`, cache root and receipt folder. Nothing reaches the
/// network, the Keychain or the owner's real project directory.
@MainActor private final class ProjectFixture {
    let root: URL
    let suite: String
    let prefs: UserDefaults
    let service: FakeProjectService
    let origin: URL
    private var vault: String?
    private var sessions: [URLSession] = []
    private(set) var store: AliasStore
    private(set) var model: AccountAgendaModel

    init(projects: [Project], service: FakeProjectService, projectSync: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "test.halle.projects." + UUID().uuidString
        prefs = UserDefaults(suiteName: suite)!
        self.service = service
        service.projectSync = projectSync
        origin = try AccountAPI.origin("https://projects.example.invalid")
        store = AliasStore(fileURL: root.appendingPathComponent("aliases.json"), seed: projects)
        model = AccountAgendaModel()
        ProjectFixtureHTTP.reply = { [service] request in
            let body = requestBody(request)
            return try service.reply(request, body: body)
        }
        model = build(directory: store)
    }

    /// A fresh model and directory over the same files: what a relaunch sees.
    func restart() -> AccountAgendaModel {
        store = AliasStore(fileURL: root.appendingPathComponent("aliases.json"), seed: [])
        model = build(directory: store)
        return model
    }

    func build(directory: AliasStore?) -> AccountAgendaModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProjectFixtureHTTP.self]
        let session = URLSession(configuration: config)
        sessions.append(session)
        let built = AccountAgendaModel(
            preferences: prefs, cacheRoot: { self.root.appendingPathComponent("PrivateAgenda", isDirectory: true) },
            loadVault: { self.vault }, saveVault: { self.vault = $0 },
            transport: session, openURL: { _ in true }, packagedOrigin: nil,
            directory: directory,
            receipts: ProjectSyncReceiptStore(root: root.appendingPathComponent("Receipts", isDirectory: true)))
        built.endpoint = origin.absoluteString
        return built
    }

    func signIn(_ target: AccountAgendaModel? = nil) async {
        let model = target ?? self.model
        model.email = "a@example.invalid"
        await model.run { try await model.startEmail() }
        model.code = "12345678"
        await model.run { try await model.finishEmail() }
    }

    func sync(_ target: AccountAgendaModel? = nil) async {
        let model = target ?? self.model
        await model.run { try await model.synchronize() }
    }

    var projects: [Project] { store.projects.sorted { $0.id < $1.id } }
    func project(named name: String) -> Project? { store.projects.first { $0.name == name } }

    /// The id the account derives from a Mac slug before any pair exists, which is what an older
    /// build wrote when a meeting carried the project.
    func derivedID(_ slug: String) throws -> String {
        let account = try #require(model.account)
        return AccountCalendarCache.importID(source: "local-project:" + slug, origin: account.origin,
                                             userId: account.credentials.userId)
    }

    /// Rewrites `aliases.json` the way a user editing that file does, and reloads the directory.
    /// `AliasStore` keeps every former display name as an alias, so this is the only way a name
    /// the Mac already resolves can be freed again.
    func removeFromDirectory(_ id: String) throws {
        let remaining = store.projects.filter { $0.id != id }
        try JSONEncoder().encode(remaining).write(to: root.appendingPathComponent("aliases.json"),
                                                  options: [.atomic])
        store.reload()
    }

    func tearDown() {
        for session in sessions { session.invalidateAndCancel() }
        sessions.removeAll()
        try? FileManager.default.removeItem(at: root)
        prefs.removePersistentDomain(forName: suite)
        ProjectFixtureHTTP.reply = nil
    }
}

private func project(_ id: String, _ name: String, archived: Bool = false) -> Project {
    Project(id: id, name: name, aliases: [ProjectAlias(name, .projectName, .strong)], isArchived: archived)
}

private func record(_ id: String, _ name: String?, revision: Int = 1,
                    deleted: Bool = false, archived: Bool = false) -> AccountProjectRecord {
    .init(id: id, name: name, revision: revision, deleted: deleted, archived: archived)
}

// MARK: - Tests

@Suite("Mac project sync", .serialized)
struct ProjectSyncTests {

    @Test @MainActor func existingProjectLinkIsScopedAndDoesNotInviteOrReconcile() async throws {
        let service = FakeProjectService()
        service.invitationFeature = true
        let mac = try ProjectFixture(projects: [project("legacy", "Private"), project("imba", "Imba")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        let account = try #require(mac.model.account)
        let existing = try #require(mac.project(named: "Imba"))
        let id = mac.model.sharedProjectAccountID(for: existing)
        try await mac.model.connectExistingProject(existing, account: account)
        try await mac.model.connectExistingProject(existing, account: account)
        #expect(service.projectWrites.map(\.id) == [id])
        #expect(service.invitedEmails.isEmpty)
        #expect(mac.model.projectSyncState.pair(forSlug: "imba")?.accountId == id)
        #expect(mac.model.projectSyncState.pair(forSlug: "legacy") == nil)
        #expect(mac.model.projectSyncState.reconciledAt == nil)
    }

    @Test @MainActor func explicitNewProjectInvitationsDoNotReconcileLegacyProjects() async throws {
        let service = FakeProjectService()
        service.invitationFeature = true
        let mac = try ProjectFixture(projects: [project("legacy", "Legacy private")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        let account = try #require(mac.model.account)
        let scope = try #require(mac.model.partition)
        #expect(mac.model.features.sharedProjects && mac.model.features.idempotentInvitations)
        #expect(mac.model.projectSyncState.reconciledAt == nil)
        let id = UUID().uuidString.lowercased()
        let draft = ProjectCreationInviteDraft(scope: scope, ownerUserID: account.credentials.userId,
            project: Project(id: "new-private-slug", name: "New Atlas", aliases: []), accountProjectID: id,
            peopleIDs: [], mailPeople: [], repositories: [], recipients: [.init(email: "alex@example.test")])
        let drafts = ProjectCreationInviteStore(root: mac.root.appendingPathComponent("drafts"))
        try drafts.create(draft)
        let result = try await mac.model.createAndInvite(draft, account: account, store: drafts)
        #expect(result.isComplete)
        #expect(service.projectWrites.map(\.id) == [id])
        #expect(service.invitedEmails == ["alex@example.test"])
        #expect(service.rows.map(\.id) == [id])
        #expect(mac.model.projectSyncState.reconciledAt == nil)
        #expect(mac.model.projectSyncState.pair(forSlug: "new-private-slug")?.accountId == id)
        #expect(mac.project(named: "Legacy private") != nil)
    }

    // MARK: Name key

    @Test func normalisedNameKeyMatchesEverySharedVector() throws {
        struct Table: Decodable {
            struct Vector: Decodable { let name: String; let key: String; let why: String }
            let vectors: [Vector]
        }
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = repository.appendingPathComponent("docs/project-name-vectors.json")
        let table = try JSONDecoder().decode(Table.self, from: Data(contentsOf: file))
        #expect(table.vectors.count >= 20)
        for vector in table.vectors {
            #expect(ProjectNameKey.key(vector.name) == vector.key, "\(vector.why): \(vector.name.debugDescription)")
        }
        // The key is what the uniqueness rule compares, so equal keys must mean one project.
        #expect(ProjectNameKey.key("Café") == ProjectNameKey.key("  cafe "))
        // Final sigma: JavaScript's toLowerCase applies the rule and Swift's lowercased() does not.
        #expect(ProjectNameKey.key("ΟΔΟΣ") == "οδος")
        #expect(ProjectNameKey.key("Σ ΑΣ") == "σ ας")
    }

    // MARK: Reconciliation, as a pure plan

    @Test func planAdoptsByNameKeyAndCreatesWhatIsMissingOnEitherSide() throws {
        let local = [project("obra", "Obra"), project("cafe", "Cafe"), project("solo-local", "Cantera")]
        let records = [record("id-obra", "Obra"), record("id-cafe", "Café"), record("id-remote", "Puerto")]
        let plan = ProjectReconciliation.plan(local: local, records: records, pairs: [], referenced: [],
                                              derivedId: { "derived-" + $0.id })
        #expect(plan.collisions.isEmpty)
        // Identical and accent-differing names both adopt; nothing is merged by anything but the key.
        #expect(plan.steps.contains(.adoptExisting(localSlug: "obra", accountId: "id-obra",
                                                   name: "Obra", localArchived: false)))
        #expect(plan.steps.contains(.adoptExisting(localSlug: "cafe", accountId: "id-cafe",
                                                   name: "Café", localArchived: false)))
        // Remote-only becomes a Mac project; local-only is pushed at the derived id.
        #expect(plan.steps.contains(.createLocally(accountId: "id-remote", name: "Puerto",
                                                   displayName: "Puerto", archived: false)))
        #expect(plan.steps.contains(.createOnService(localSlug: "solo-local", accountId: "derived-solo-local",
                                                     name: "Cantera", archived: false)))
        #expect(plan.steps.count == 4)
    }

    @Test func planBlocksEverythingWhileTwoMacProjectsNormaliseToOneKey() throws {
        let local = [project("obra", "Obra"), project("obra-2", "obra"), project("otro", "Cantera")]
        let plan = ProjectReconciliation.plan(local: local, records: [record("id-obra", "OBRA")],
                                              pairs: [], referenced: [], derivedId: { "derived-" + $0.id })
        #expect(plan.isBlocked)
        #expect(plan.collisions == [["obra", "obra-2"]])
        // Neither colliding project is adopted or pushed; the one that does not collide still is.
        #expect(!plan.steps.contains { step in
            if case .adoptExisting = step { return true } else { return false }
        })
        #expect(plan.steps.contains(.createOnService(localSlug: "otro", accountId: "derived-otro",
                                                     name: "Cantera", archived: false)))
    }

    @Test func planArchivesAnIncomingTombstoneAndNeverRemovesAMacProject() throws {
        let pair = ProjectPair(accountId: "id-obra", localSlug: "obra", name: "Obra", archived: false, revision: 3)
        let plan = ProjectReconciliation.plan(local: [project("obra", "Obra")],
                                              records: [record("id-obra", nil, revision: 4, deleted: true)],
                                              pairs: [pair], referenced: [], derivedId: { "derived-" + $0.id })
        #expect(plan.steps == [.archiveLocally(localSlug: "obra", accountId: "id-obra", name: "Obra")])
    }

    @Test func planKeepsArchivedStateAndPushesAnArchivedProjectOnlyWhenAMeetingUsesIt() throws {
        // Archived on the service, still live on this Mac: the project either device uses stays live.
        let adopting = ProjectReconciliation.plan(local: [project("obra", "Obra")],
                                                  records: [record("id-obra", "Obra", archived: true)],
                                                  pairs: [], referenced: [], derivedId: { "derived-" + $0.id })
        #expect(adopting.steps == [.adoptExisting(localSlug: "obra", accountId: "id-obra",
                                                  name: "Obra", localArchived: false)])
        // A service project nobody has locally keeps its archived flag when it is copied in.
        let copying = ProjectReconciliation.plan(local: [], records: [record("id-x", "Puerto", archived: true)],
                                                 pairs: [], referenced: [], derivedId: { "derived-" + $0.id })
        #expect(copying.steps == [.createLocally(accountId: "id-x", name: "Puerto",
                                                 displayName: "Puerto", archived: true)])
        // An archived Mac project is not pushed…
        let archived = [project("viejo", "Viejo", archived: true)]
        #expect(ProjectReconciliation.plan(local: archived, records: [], pairs: [], referenced: [],
                                           derivedId: { "derived-" + $0.id }).steps.isEmpty)
        // …unless an account meeting already references it.
        #expect(ProjectReconciliation.plan(local: archived, records: [], pairs: [],
                                           referenced: ["derived-viejo"], derivedId: { "derived-" + $0.id })
            .steps == [.createOnService(localSlug: "viejo", accountId: "derived-viejo",
                                        name: "Viejo", archived: true)])
    }

    @Test func planGivesAnIncomingDuplicateNameALocalOnlySuffix() throws {
        let pair = ProjectPair(accountId: "id-mine", localSlug: "obra", name: "Obra", archived: false, revision: 1)
        let plan = ProjectReconciliation.plan(
            local: [project("obra", "Obra")],
            records: [record("id-mine", "Obra"), record("id-theirs", "obra")],
            pairs: [pair], referenced: [], derivedId: { "derived-" + $0.id })
        #expect(plan.steps == [.createLocally(accountId: "id-theirs", name: "obra",
                                              displayName: "obra (2)", archived: false)])
    }

    @Test func editsAreTheDifferenceBetweenTheDirectoryAndTheAgreedState() throws {
        let pairs = [ProjectPair(accountId: "id-a", localSlug: "a", name: "Obra", archived: false, revision: 4),
                     ProjectPair(accountId: "id-b", localSlug: "b", name: "Cantera", archived: false, revision: 2),
                     ProjectPair(accountId: "id-c", localSlug: "c", name: "Puerto", archived: true, revision: 7)]
        let local = [project("a", "Obra nueva"), project("b", "Cantera", archived: true), project("c", "Puerto", archived: true)]
        let edits = ProjectReconciliation.edits(local: local, pairs: pairs, queued: [])
        #expect(edits.count == 2)
        #expect(edits[0].localSlug == "a" && edits[0].name == "Obra nueva" && edits[0].archived == nil)
        #expect(edits[0].baseRevision == 4)
        #expect(edits[1].localSlug == "b" && edits[1].name == nil && edits[1].archived == true)
        // A project that already has a queued change is left for that change to settle.
        #expect(ProjectReconciliation.edits(local: local, pairs: pairs, queued: ["a", "b"]).isEmpty)
    }

    // MARK: Reading one PUT answer

    @Test func everyRegistryAnswerIsClassifiedAgainstWhatThisMacIntended() throws {
        let create = ProjectMutation(accountId: "mine", localSlug: "obra", baseRevision: 0, name: "Obra")
        // A replayed create is answered with the record this Mac already owns: it landed.
        #expect(ProjectWriteOutcome.read(status: 409, error: "name_taken", record: record("mine", "Obra"),
                                         meetings: nil, for: create) == .acknowledged(record("mine", "Obra")))
        // Another project holds the name: adopt it instead of minting a second one.
        #expect(ProjectWriteOutcome.read(status: 409, error: "name_taken", record: record("theirs", "obra"),
                                         meetings: nil, for: create) == .adopt(record("theirs", "obra")))
        // The derived id is a live label an older build minted: bind rather than loop.
        #expect(ProjectWriteOutcome.read(status: 409, error: "revision_conflict", record: record("mine", "Otra"),
                                         meetings: nil, for: create) == .bind(record("mine", "Otra")))
        // The derived id is a tombstone and is never resurrected.
        #expect(ProjectWriteOutcome.read(status: 409, error: "revision_conflict",
                                         record: record("mine", nil, revision: 2, deleted: true),
                                         meetings: nil, for: create) == .retryWithNewID)
        // A live row with no name is a service-side desync, not something to bind to.
        #expect(ProjectWriteOutcome.read(status: 409, error: "revision_conflict", record: record("mine", nil),
                                         meetings: nil, for: create) == .parked(.rejected, record("mine", nil)))

        let rename = ProjectMutation(accountId: "mine", localSlug: "obra", baseRevision: 2, name: "Obra nueva")
        // The server row already carries this rename, so the earlier attempt landed.
        #expect(ProjectWriteOutcome.read(status: 409, error: "revision_conflict",
                                         record: record("mine", "Obra nueva", revision: 3), meetings: nil, for: rename)
                == .acknowledged(record("mine", "Obra nueva", revision: 3)))
        // It carries something else, so another device wrote in between: park, never clear.
        #expect(ProjectWriteOutcome.read(status: 409, error: "revision_conflict",
                                         record: record("mine", "Obra del sur", revision: 3), meetings: nil, for: rename)
                == .parked(.revisionConflict, record("mine", "Obra del sur", revision: 3)))
        #expect(ProjectWriteOutcome.read(status: 409, error: "name_taken", record: record("theirs", "Obra nueva"),
                                         meetings: nil, for: rename) == .parked(.nameTaken, record("theirs", "Obra nueva")))

        let remove = ProjectMutation(accountId: "mine", localSlug: "obra", baseRevision: 2, deleted: true)
        #expect(ProjectWriteOutcome.read(status: 409, error: "project_in_use", record: nil, meetings: 3, for: remove)
                == .parked(.inUse, nil, meetings: 3))
        #expect(ProjectWriteOutcome.read(status: 409, error: "revision_conflict",
                                         record: record("mine", nil, revision: 3, deleted: true), meetings: nil, for: remove)
                == .acknowledged(record("mine", nil, revision: 3, deleted: true)))
        // The meeting queue's rule: a client error parks, everything else waits for the next sync.
        #expect(ProjectWriteOutcome.read(status: 400, error: "invalid_project", record: nil, meetings: nil, for: rename)
                == .parked(.rejected, nil))
        for status in [408, 425, 429, 500, 503] {
            #expect(ProjectWriteOutcome.read(status: status, error: nil, record: nil, meetings: nil, for: rename)
                    == .retryLater)
        }
    }

    // MARK: End to end against the fake registry

    @MainActor @Test func firstSyncAdoptsCreatesAndPushesOnlyAfterItIsConfirmed() async throws {
        let service = FakeProjectService()
        let remote = service.seed("Café")
        let puerto = service.seed("Puerto")
        let fixture = try ProjectFixture(projects: [project("cafe", "Cafe"), project("cantera", "Cantera")],
                                         service: service)
        defer { fixture.tearDown() }
        await fixture.signIn()
        await fixture.sync()

        // Nothing is written and nothing is pushed before the user confirms.
        #expect(fixture.model.projectSyncStatus == .needsReconciliation)
        #expect(service.projectWrites.isEmpty)
        #expect(fixture.projects.map(\.id) == ["cafe", "cantera"])
        let preview = fixture.model.projectPlan()
        #expect(preview.steps.count == 3)

        await fixture.model.confirmProjectReconciliation()
        // Adopted by the name key, keeping the service's spelling and the old one as an alias.
        let adopted = try #require(fixture.store.projects.first { $0.id == "cafe" })
        #expect(adopted.name == "Café")
        #expect(adopted.aliases.contains { $0.kind == .projectName && $0.text == "Cafe" })
        #expect(fixture.model.projectSyncState.pair(forSlug: "cafe")?.accountId == remote.id)
        // The service project nobody had locally became a Mac project.
        let created = try #require(fixture.project(named: "Puerto"))
        #expect(fixture.model.projectSyncState.pair(forSlug: created.id)?.accountId == puerto.id)
        // Only the unmatched Mac project was pushed, at the id the account derives from the slug.
        #expect(service.projectWrites.count == 1)
        let account = try #require(fixture.model.account)
        let derived = AccountCalendarCache.importID(source: "local-project:cantera", origin: account.origin,
                                                    userId: account.credentials.userId)
        #expect(service.projectWrites.first?.id == derived)
        #expect(service.rows.contains { $0.id == derived && $0.name == "Cantera" })
        #expect(fixture.model.projectSyncStatus == .synced(fixture.model.projectSyncState.syncedAt
            .map { Date(timeIntervalSince1970: $0) }))
        // Exercise the actual signed-in SwiftUI view, including a real undo receipt.
        #expect(fixture.model.undoableAdoptions.map(\.accountId) == [remote.id])
        let view = NSHostingView(rootView: ProjectSyncStatusView(model: fixture.model, onRefresh: {}))
        let width = view.fittingSize.width
        #expect(width > 0 && width <= 32)
        // The receipt names both identifiers for every project the first run touched.
        let receipt = fixture.model.projectReceipts
        #expect(Set(receipt.map(\.outcome)) == [.adoptedExisting, .createdLocally, .createdOnService])
    }

    @MainActor @Test func aSecondDeviceCreatingTheSameNameConvergesOnOneProject() async throws {
        let service = FakeProjectService()
        let first = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { first.tearDown() }
        await first.signIn()
        await first.sync()
        await first.model.confirmProjectReconciliation()
        let winner = try #require(service.rows.first)

        // A second Mac, unaware of the first, pushes the same name spelled differently.
        let second = try ProjectFixture(projects: [project("obra-local", "  OBRA  ")], service: service)
        defer { second.tearDown() }
        await second.signIn()
        await second.sync()
        await second.model.confirmProjectReconciliation()

        #expect(service.rows.count == 1)
        #expect(second.model.projectSyncState.pair(forSlug: "obra-local")?.accountId == winner.id)
        // The adopted spelling is the service's, and the second Mac queued nothing further.
        #expect(second.project(named: "Obra")?.id == "obra-local")
        #expect(second.model.projectSyncState.queue.isEmpty)
        #expect(second.model.projectReceipts.contains { $0.outcome == .adoptedExisting && $0.accountId == winner.id })
    }

    @MainActor @Test func aLocalRenameTravelsAndASecondDeviceSeesItOnTheNextSync() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let id = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)

        // A rename made anywhere in the app is picked up from the directory on the next sync.
        var renamed = try #require(mac.store.projects.first { $0.id == "obra" })
        renamed.name = "Obra del Puerto"
        try mac.store.updateThrowing(renamed)
        await mac.sync()
        #expect(service.rows.first { $0.id == id }?.name == "Obra del Puerto")
        #expect(mac.model.projectSyncState.queue.isEmpty)

        // The same project renamed and archived on the service arrives on the Mac.
        _ = service.put(id, ["baseRevision": 2, "name": "Obra del Sur", "archived": true])
        await mac.sync()
        let incoming = try #require(mac.store.projects.first { $0.id == "obra" })
        #expect(incoming.name == "Obra del Sur")
        #expect(incoming.isArchived)
        #expect(mac.model.projectSyncState.queue.isEmpty)
        // An archive made on the service must not come back as a local un-archive.
        await mac.sync()
        #expect(service.rows.first { $0.id == id }?.revision == 3)
    }

    @MainActor @Test func twoMacProjectsSharingOneKeyPushNothingUntilTheUserSeparatesThem() async throws {
        let service = FakeProjectService()
        // `AliasStore` refuses two projects with one display name, but "Café" and "Cafe" are two
        // names, and they are one key. Adopting either would merge the pair, so nothing moves.
        let mac = try ProjectFixture(projects: [project("cafe", "Café"), project("cafe-2", "Cafe")],
                                     service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        #expect(mac.model.projectPlan().collisions == [["cafe", "cafe-2"]])

        await mac.model.confirmProjectReconciliation()
        #expect(service.projectWrites.isEmpty)
        #expect(service.rows.isEmpty)
        #expect(mac.model.projectSyncState.pairs.isEmpty)
        #expect(mac.model.projectSyncState.reconciledAt == nil)
        // A sync of its own must not slip past the step that refused.
        await mac.sync()
        #expect(service.projectWrites.isEmpty)
        #expect(mac.model.projectSyncState.pairs.isEmpty)

        // Separating them by hand is what unblocks it, and then both travel as two projects.
        var renamed = try #require(mac.store.projects.first { $0.id == "cafe-2" })
        renamed.name = "Cantera"
        try mac.store.updateThrowing(renamed)
        await mac.model.confirmProjectReconciliation()
        #expect(mac.model.projectSyncState.reconciledAt != nil)
        #expect(service.rows.count == 2)
        #expect(Set(service.rows.compactMap(\.name)) == ["Café", "Cantera"])
        let ids = Set(mac.model.projectSyncState.pairs.map(\.accountId))
        #expect(ids.count == 2)
    }

    @MainActor @Test func aProjectAddedAfterTheFirstSyncNeverMergesIntoAPairedOne() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("cafe", "Café")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let paired = try #require(mac.model.projectSyncState.pair(forSlug: "cafe")?.accountId)
        #expect(service.rows.count == 1)

        // A second project whose key matches one already bound. Pushing it would be answered with
        // `name_taken` carrying the bound record, and adopting that is exactly the silent merge
        // ADR 0009 section 1 says reconciliation must catch before anything is pushed.
        try mac.store.updateThrowing(project("cafe-2", "Cafe"))
        await mac.sync()
        #expect(service.rows.count == 1)
        #expect(mac.model.projectSyncState.pairs.count == 1)
        #expect(mac.model.projectSyncState.pair(forSlug: "cafe-2") == nil)
        #expect(mac.model.projectSyncState.pair(forSlug: "cafe")?.accountId == paired)
        // The map stays one-to-one, which is the property a merge would break.
        let slugsPerAccount = Dictionary(grouping: mac.model.projectSyncState.pairs, by: \.accountId)
        #expect(slugsPerAccount.allSatisfy { $0.value.count == 1 })
        #expect(mac.model.projectSyncStatus == .needsAttention(1))

        // Renaming it to something free lets it travel as its own project.
        var renamed = try #require(mac.store.projects.first { $0.id == "cafe-2" })
        renamed.name = "Cantera"
        try mac.store.updateThrowing(renamed)
        await mac.sync()
        #expect(service.rows.count == 2)
        #expect(mac.model.projectSyncState.pair(forSlug: "cafe-2")?.accountId != paired)
    }

    @MainActor @Test func anUnchangedAccountCostsOneCheapRoundTripAndKeepsTheRegistry() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        await mac.sync()
        let version = try #require(mac.model.projectSyncState.version)
        let records = mac.model.projectSyncState.records
        #expect(!records.isEmpty)

        // ADR 0009 section 5: `since=` is a gate, not a cursor. The answer carries no projects, so
        // a client that read a missing list as an empty one would unbind every pair here.
        let before = service.projectReads
        await mac.sync()
        await mac.sync()
        #expect(service.projectReads == before + 2)
        #expect(mac.model.projectSyncState.version == version)
        #expect(mac.model.projectSyncState.records == records)
        #expect(mac.model.projectSyncState.pairs.count == 1)
        #expect(mac.model.projectSyncState.queue.isEmpty)
        #expect(mac.store.projects.first { $0.id == "obra" }?.name == "Obra")

        // A write on the service bumps the version, so the next sync is answered with the list.
        let id = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)
        _ = service.put(id, ["baseRevision": 1, "name": "Obra del Mar"])
        await mac.sync()
        #expect(mac.model.projectSyncState.version != version)
        #expect(mac.store.projects.first { $0.id == "obra" }?.name == "Obra del Mar")
    }

    @MainActor @Test func anUnchangedAnswerForAVersionTheMacNeverSentIsRefused() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let version = try #require(mac.model.projectSyncState.version)
        let records = mac.model.projectSyncState.records
        let syncedAt = mac.model.projectSyncState.syncedAt

        // A rename is waiting, so the answer decides whether this sync pushes anything at all.
        var renamed = try #require(mac.store.projects.first { $0.id == "obra" })
        renamed.name = "Obra del Mar"
        try mac.store.updateThrowing(renamed)

        // "Unchanged since something you never asked about" is not an answer this Mac can act on:
        // the registry it holds is not the one the service is talking about, so the rest of the
        // sync would be reasoning from a list it cannot vouch for. It stops instead of pushing.
        let writes = service.projectWrites.count
        ProjectFixtureHTTP.reply = { request in
            if request.url!.path.hasSuffix("/projects"), request.httpMethod == "GET" {
                return (200, try JSONSerialization.data(
                    withJSONObject: ["unchanged": true, "version": String(repeating: "z", count: 32)]))
            }
            return try service.reply(request, body: requestBody(request))
        }
        await mac.sync()
        #expect(service.projectWrites.count == writes)
        #expect(mac.model.projectSyncState.version == version)
        #expect(mac.model.projectSyncState.records == records)
        #expect(mac.model.projectSyncState.syncedAt == syncedAt)
        #expect(mac.model.projectSyncState.pairs.count == 1)

        // The service answering properly again lets the waiting rename through.
        ProjectFixtureHTTP.reply = { [service] request in
            try service.reply(request, body: requestBody(request))
        }
        await mac.sync()
        let id = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)
        #expect(service.rows.first { $0.id == id }?.name == "Obra del Mar")
        #expect(mac.model.projectSyncState.queue.isEmpty)
    }

    @MainActor @Test func theOfflineQueueSurvivesARestartAndReplaysIdempotently() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let id = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)

        // The registry is unreachable: the rename is queued on disk and nothing is sent.
        service.projectsOffline = true
        var renamed = try #require(mac.store.projects.first { $0.id == "obra" })
        renamed.name = "Obra nueva"
        try mac.store.updateThrowing(renamed)
        await mac.sync()
        #expect(mac.model.projectSyncState.pending.count == 1)
        #expect(mac.model.projectSyncStatus == .pending(1))
        #expect(service.rows.first { $0.id == id }?.name == "Obra")

        // A relaunch reads the queue back and sends it once the service answers again.
        service.projectsOffline = false
        let restarted = mac.restart()
        await mac.sync(restarted)
        #expect(restarted.projectSyncState.queue.isEmpty)
        #expect(service.rows.first { $0.id == id }?.name == "Obra nueva")
        #expect(service.rows.first { $0.id == id }?.revision == 2)

        // Replaying the very same change is answered with the server row and clears the entry: the
        // revision no longer matches, and nothing is written twice.
        var state = restarted.projectSyncState
        state.queue.append(.init(accountId: id, localSlug: "obra", baseRevision: 1, name: "Obra nueva"))
        try restarted.saveProjects(state)
        await mac.sync(restarted)
        #expect(restarted.projectSyncState.queue.isEmpty)
        #expect(service.rows.first { $0.id == id }?.revision == 2)
    }

    @MainActor @Test func aRenameRaceParksTheLoserWithTheServerRowAndLosesNeitherName() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let id = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)

        // The other device renames between this Mac reading the revision and writing its own.
        service.onNextWrite { [service] in
            service.onNextWrite(nil)
            _ = service.put(id, ["baseRevision": 1, "name": "Obra del Sur"])
        }
        var renamed = try #require(mac.store.projects.first { $0.id == "obra" })
        renamed.name = "Obra del Norte"
        try mac.store.updateThrowing(renamed)
        await mac.sync()

        let parked = try #require(mac.model.projectConflicts.first)
        #expect(parked.note == .revisionConflict)
        #expect(parked.name == "Obra del Norte")
        #expect(mac.model.projectSyncStatus == .needsAttention(1))
        // Neither name is lost: the service's is in the records, this Mac's is in the parked change.
        #expect(mac.model.projectSyncState.records.first { $0.id == id }?.name == "Obra del Sur")

        // Taking the service's version applies it locally and clears the conflict.
        try mac.model.resolveProjectConflict(parked, keepServer: true)
        #expect(mac.model.projectConflicts.isEmpty)
        #expect(mac.store.projects.first { $0.id == "obra" }?.name == "Obra del Sur")
        #expect(mac.model.projectSyncState.pair(forSlug: "obra")?.revision == 2)
    }

    @MainActor @Test func aParkedChangeCanBeSentAgainRebasedOnTheServerRow() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let id = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)
        service.onNextWrite { [service] in
            service.onNextWrite(nil)
            _ = service.put(id, ["baseRevision": 1, "name": "Obra del Sur"])
        }
        var renamed = try #require(mac.store.projects.first { $0.id == "obra" })
        renamed.name = "Obra del Norte"
        try mac.store.updateThrowing(renamed)
        await mac.sync()

        let parked = try #require(mac.model.projectConflicts.first)
        try mac.model.resolveProjectConflict(parked, keepServer: false)
        await mac.sync()
        #expect(mac.model.projectConflicts.isEmpty)
        #expect(service.rows.first { $0.id == id }?.name == "Obra del Norte")
        #expect(service.rows.first { $0.id == id }?.revision == 3)
    }

    @MainActor @Test func onlyAnEmptyProjectCanBeDeletedAndTheMacArchivesRatherThanErases() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let id = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)
        let obra = try #require(mac.store.projects.first { $0.id == "obra" })

        // A meeting the service knows about but this Mac's cache does not: the service refuses.
        service.link(id, meetings: 2)
        try mac.model.deleteProject(obra)
        await mac.sync()
        let parked = try #require(mac.model.projectConflicts.first)
        #expect(parked.note == .inUse)
        #expect(parked.meetings == 2)
        #expect(service.rows.first { $0.id == id }?.deleted == false)
        #expect(mac.store.projects.contains { $0.id == "obra" && !$0.isArchived })

        // Reassigned elsewhere, the delete goes through; the Mac archives and keeps its history.
        service.link(id, meetings: 0)
        try mac.model.resolveProjectConflict(parked, keepServer: false)
        await mac.sync()
        #expect(service.rows.first { $0.id == id }?.deleted == true)
        #expect(mac.store.projects.contains { $0.id == "obra" && $0.isArchived })
        #expect(mac.model.projectSyncState.pair(forSlug: "obra") == nil)
        #expect(mac.model.projectConflicts.isEmpty)
    }

    @MainActor @Test func aProjectDeletedOnAnotherDeviceArchivesTheMacCopyAndUnbindsIt() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let id = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)

        _ = service.put(id, ["baseRevision": 1, "deleted": true])
        await mac.sync()
        #expect(mac.store.projects.contains { $0.id == "obra" && $0.isArchived })
        #expect(mac.model.projectSyncState.pair(forSlug: "obra") == nil)
        // An archived, unbound project is never pushed back, so the tombstone stands.
        await mac.sync()
        #expect(service.rows.count == 1)
        #expect(service.rows.first?.deleted == true)
    }

    @MainActor @Test func replayingTheReceiptRevertsAnAdoption() async throws {
        let service = FakeProjectService()
        _ = service.seed("Obra")
        let mac = try ProjectFixture(projects: [project("obra", "obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let entry = try #require(mac.model.projectReceipts.first { $0.outcome == .adoptedExisting })

        try mac.model.revertProjectAdoption(entry)
        // The pair is gone, the adopted copy is archived and a new project stands in its place.
        #expect(mac.model.projectSyncState.pair(forSlug: "obra") == nil)
        #expect(mac.store.projects.contains { $0.id == "obra" && $0.isArchived })
        let replacement = try #require(mac.store.projects.first { !$0.isArchived })
        #expect(replacement.name == "Obra (2)")
        #expect(mac.model.projectReceipts.first { $0.id == entry.id }?.revertedAt != nil)

        // The next sync must not simply adopt the same record again.
        await mac.sync()
        #expect(mac.model.projectSyncState.pair(forSlug: replacement.id)?.accountId != entry.accountId)
        #expect(service.rows.count == 2)
    }

    @MainActor @Test func nothingHappensWithoutAnAccountOrWithoutTheServiceFeature() async throws {
        // No account: no request, no directory write.
        let service = FakeProjectService()
        _ = service.seed("Puerto")
        let signedOut = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { signedOut.tearDown() }
        await signedOut.sync()
        #expect(signedOut.model.projectSyncStatus == .off)
        #expect(service.projectReads == 0)
        #expect(signedOut.projects.map(\.id) == ["obra"])

        // Signed in, but the service does not offer the registry.
        let oldService = FakeProjectService()
        _ = oldService.seed("Puerto")
        let old = try ProjectFixture(projects: [project("obra", "Obra")], service: oldService, projectSync: false)
        defer { old.tearDown() }
        await old.signIn()
        await old.sync()
        #expect(old.model.projectSyncStatus == .off)
        #expect(oldService.projectReads == 0)
        #expect(old.projects.map(\.id) == ["obra"])

        // Signed in on a registry service, but with no project directory wired in.
        let headless = FakeProjectService()
        _ = headless.seed("Puerto")
        let blind = try ProjectFixture(projects: [project("obra", "Obra")], service: headless)
        defer { blind.tearDown() }
        let model = blind.build(directory: nil)
        await blind.signIn(model)
        await blind.sync(model)
        #expect(model.projectSyncStatus == .off)
        #expect(headless.projectReads == 0)
    }

    @MainActor @Test func anAdoptedProjectRepointsAMeetingEditStillWaitingToSync() async throws {
        let service = FakeProjectService()
        let remote = service.seed("Obra")
        let mac = try ProjectFixture(projects: [project("obra", "obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        let account = try #require(mac.model.account)
        let derived = AccountCalendarCache.importID(source: "local-project:obra", origin: account.origin,
                                                    userId: account.credentials.userId)
        var meeting = AccountMeeting.draft(title: "Taller sintético")
        meeting.project = AccountProject(id: derived, name: "obra")
        try mac.model.enqueue(meeting)

        await mac.model.confirmProjectReconciliation()
        // The queued meeting edit now names the record this Mac adopted, not the derived id.
        #expect(mac.model.cache.pending.first?.meeting.project?.id == remote.id)
        #expect(AccountProject.accountID(for: try #require(mac.store.projects.first), map: mac.model.projectSyncState.pairs,
                                         account: account) == remote.id)
    }

    // MARK: Stored shapes

    @Test func anAliasesFileAndACacheWrittenBeforeProjectSyncStillDecode() throws {
        // `aliases.json` is untouched by this work: an existing file must open exactly as before.
        let legacy = Data("""
        [{"id":"obra","name":"Obra","isArchived":false,\
        "aliases":[{"text":"Obra","kind":"projectName","strength":"strong"}]}]
        """.utf8)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("aliases.json")
        try legacy.write(to: file)
        let store = AliasStore(fileURL: file, seed: [])
        #expect(store.projects.map(\.id) == ["obra"])
        #expect(store.projects.first?.isArchived == false)

        // An account cache written before the project map existed opens with no project state.
        let cacheFile = root.appendingPathComponent("cache.json")
        try Data("""
        {"meetings":[],"pending":[],"version":"\(String(repeating: "c", count: 32))"}
        """.utf8).write(to: cacheFile)
        let cache = try AccountCalendarCache.load(from: cacheFile)
        #expect(cache.projectSync == nil)
        #expect(cache.version == String(repeating: "c", count: 32))

        // And a project state written by an older build of this feature still opens.
        let partial = try JSONDecoder().decode(AccountProjectSyncState.self, from: Data(#"{"pairs":[]}"#.utf8))
        #expect(partial.records.isEmpty && partial.queue.isEmpty && partial.reconciledAt == nil)
    }

    @Test func theReceiptStoreKeepsOneFilePerAccountPartition() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectSyncReceiptStore(root: root)
        let entry = ProjectSyncReceiptEntry(at: 1, outcome: .adoptedExisting, accountId: "id",
                                            localSlug: "obra", name: "Obra")
        try store.append([entry], partition: "one")
        try store.append([entry], partition: "two")
        #expect(store.load(partition: "one").count == 1)
        #expect(store.load(partition: "two").count == 1)
        #expect(store.load(partition: "three").isEmpty)
    }

    // MARK: Archived projects, derived ids and held names

    @Test func anArchivedMacProjectStillAdoptsAndTheLiveOneIsPreferred() throws {
        // ADR 0009 section 1: a name used last year comes back as that project rather than a
        // second copy. Only the *push* is restricted to live and referenced projects.
        let archivedOnly = ProjectReconciliation.plan(local: [project("viejo", "Obra", archived: true)],
                                                      records: [record("id-obra", "Obra")], pairs: [],
                                                      referenced: [], derivedId: { "derived-" + $0.id })
        #expect(archivedOnly.steps == [.adoptExisting(localSlug: "viejo", accountId: "id-obra",
                                                      name: "Obra", localArchived: false)])

        // A live and an archived Mac project under one key: the live one adopts, and the pair is
        // not a blocking collision, because the archived one is not pushed.
        let both = ProjectReconciliation.plan(
            local: [project("viejo", "Obra", archived: true), project("obra", "obra")],
            records: [record("id-obra", "Obra")], pairs: [], referenced: [],
            derivedId: { "derived-" + $0.id })
        #expect(both.collisions.isEmpty)
        #expect(both.steps == [.adoptExisting(localSlug: "obra", accountId: "id-obra",
                                              name: "Obra", localArchived: false)])

        // A project the receipt detached is never adopted again, however well the name matches.
        let detached = ProjectReconciliation.plan(local: [project("viejo", "Obra", archived: true)],
                                                  records: [record("id-obra", "Obra")], pairs: [],
                                                  referenced: [], detached: ["viejo"],
                                                  derivedId: { "derived-" + $0.id })
        #expect(detached.steps == [.createLocally(accountId: "id-obra", name: "Obra",
                                                  displayName: "Obra (2)", archived: false)])
    }

    @MainActor @Test func aLabelAnOlderBuildMintedIsBoundAndTheMacNameTravels() async throws {
        // A meeting write by an older build created the project at the id this Mac derives from
        // the slug, and the project was renamed here afterwards. The record is this Mac's own.
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        let derived = try mac.derivedID("obra")
        _ = service.seed("Etiqueta vieja", id: derived)
        await mac.sync()

        // The preview binds rather than copying the old label in as a second Mac project.
        #expect(mac.model.projectPlan().steps == [.bindDerived(localSlug: "obra", accountId: derived,
                                                               name: "Etiqueta vieja")])
        await mac.model.confirmProjectReconciliation()
        #expect(mac.projects.map(\.id) == ["obra"])
        #expect(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId == derived)
        // Nothing was adopted from another device, so there is no receipt line to undo.
        #expect(!mac.model.projectReceipts.contains { $0.outcome == .adoptedExisting })
        // The Mac name travelled as an ordinary rename on the same pass.
        #expect(service.rows.count == 1)
        #expect(service.rows.first?.name == "Obra")
        #expect(mac.model.projectSyncState.queue.isEmpty)
    }

    @MainActor @Test func aDerivedIdAnotherProjectAdoptedIsNeverTakenFromIt() async throws {
        // Two Mac projects, and the record sitting at one's derived id carries the other's name.
        // Adopting by name must win, and the first project must not steal that pair.
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("alfa", "Alfa"), project("beta", "Beta")],
                                     service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        let derived = try mac.derivedID("alfa")
        _ = service.seed("Beta", id: derived)
        await mac.sync()
        await mac.model.confirmProjectReconciliation()

        let state = mac.model.projectSyncState
        #expect(state.pair(forSlug: "beta")?.accountId == derived)
        let alfa = try #require(state.pair(forSlug: "alfa"))
        #expect(alfa.accountId != derived)
        // Two records, one per project, and neither Mac project lost its name.
        #expect(service.rows.count == 2)
        #expect(service.rows.first { $0.id == derived }?.name == "Beta")
        #expect(service.rows.first { $0.id == alfa.accountId }?.name == "Alfa")
        #expect(mac.project(named: "Alfa")?.id == "alfa")
        #expect(mac.project(named: "Beta")?.id == "beta")
        #expect(state.queue.isEmpty)
    }

    @MainActor @Test func aNameTheMacCannotShowIsHeldWhileArchivedStillTravels() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra"), project("cantera", "Cantera")],
                                     service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let obraID = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)
        let canteraID = try #require(mac.model.projectSyncState.pair(forSlug: "cantera")?.accountId)

        // Renaming on the service frees the key, but the Mac keeps "Obra" as a project-name alias.
        _ = service.put(obraID, ["baseRevision": 1, "name": "Obra del Sur"])
        await mac.sync()
        #expect(mac.store.projects.first { $0.id == "obra" }?.name == "Obra del Sur")

        // The other device now calls its project "Obra", which this Mac cannot display.
        _ = service.put(canteraID, ["baseRevision": 1, "name": "Obra"])
        await mac.sync()
        #expect(mac.store.projects.first { $0.id == "cantera" }?.name == "Cantera")
        #expect(mac.model.projectsHoldingALocalName.map(\.localSlug) == ["cantera"])
        #expect(mac.model.projectsHoldingALocalName.first?.name == "Obra")
        #expect(mac.model.projectSyncStatus == .needsAttention(1))
        // The Mac's own name is never pushed back while it is holding one.
        #expect(service.rows.first { $0.id == canteraID }?.name == "Obra")
        #expect(service.rows.first { $0.id == canteraID }?.revision == 2)

        // `archived` is shared and must land even while the name is refused.
        _ = service.put(canteraID, ["baseRevision": 2, "archived": true])
        await mac.sync()
        let held = try #require(mac.store.projects.first { $0.id == "cantera" })
        #expect(held.isArchived)
        #expect(held.name == "Cantera")
        #expect(mac.model.projectSyncState.pair(forSlug: "cantera")?.archived == true)

        // A still-standing hold writes nothing further, so the poll does not churn the directory.
        let before = try Data(contentsOf: mac.root.appendingPathComponent("aliases.json"))
        await mac.sync()
        #expect(try Data(contentsOf: mac.root.appendingPathComponent("aliases.json")) == before)

        // Renaming the held project is the way out of the hold, and the chosen name travels.
        // `AliasStore` keeps every former name as an alias, so the name that refused it never
        // comes free on its own and the Mac has to be able to leave it behind.
        var chosen = try #require(mac.store.projects.first { $0.id == "cantera" })
        chosen.name = "Obra del Norte"
        try mac.store.updateThrowing(chosen)
        await mac.sync()
        #expect(service.rows.first { $0.id == canteraID }?.name == "Obra del Norte")
        #expect(mac.model.projectsHoldingALocalName.isEmpty)
        #expect(mac.store.projects.first { $0.id == "cantera" }?.name == "Obra del Norte")
        #expect(mac.model.projectSyncState.queue.isEmpty)
    }

    @MainActor @Test func aHeldNameLandsByItselfOnceNothingElseResolvesToIt() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra"), project("cantera", "Cantera")],
                                     service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let obraID = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)
        let canteraID = try #require(mac.model.projectSyncState.pair(forSlug: "cantera")?.accountId)
        _ = service.put(obraID, ["baseRevision": 1, "name": "Obra del Sur"])
        await mac.sync()
        _ = service.put(canteraID, ["baseRevision": 1, "name": "Obra"])
        await mac.sync()
        #expect(mac.model.projectsHoldingALocalName.map(\.localSlug) == ["cantera"])

        // The other project leaves `aliases.json` — the file is the user's to edit — and the
        // account name is taken without waiting for any further change on either side.
        try mac.removeFromDirectory("obra")
        await mac.sync()
        #expect(mac.store.projects.first { $0.id == "cantera" }?.name == "Obra")
        #expect(mac.model.projectsHoldingALocalName.isEmpty)
        #expect(mac.model.projectSyncStatus != .needsAttention(1))
        // Taking the account's name is not an edit, so nothing is pushed back.
        #expect(service.rows.first { $0.id == canteraID }?.revision == 2)
    }

    @MainActor @Test func tryingARenameAgainAfterADeleteCreatesANewProject() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let id = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)

        service.projectsOffline = true
        var renamed = try #require(mac.store.projects.first { $0.id == "obra" })
        renamed.name = "Obra nueva"
        try mac.store.updateThrowing(renamed)
        await mac.sync()
        _ = service.put(id, ["baseRevision": 1, "deleted": true])
        service.projectsOffline = false
        await mac.sync()
        let parked = try #require(mac.model.projectConflicts.first)
        #expect(parked.note == .deletedOnService)

        // ADR 0009 section 3: the delete won, so trying again recreates the project at a new id
        // rather than resurrecting the tombstone, and brings it back from the archive.
        try mac.model.resolveProjectConflict(parked, keepServer: false)
        await mac.sync()
        #expect(mac.model.projectConflicts.isEmpty)
        #expect(mac.model.projectSyncState.queue.isEmpty)
        let revived = try #require(mac.store.projects.first { $0.id == "obra" })
        #expect(revived.name == "Obra nueva")
        #expect(!revived.isArchived)
        let pair = try #require(mac.model.projectSyncState.pair(forSlug: "obra"))
        #expect(pair.accountId != id)
        #expect(service.rows.first { $0.id == id }?.deleted == true)
        #expect(service.rows.first { $0.id == pair.accountId }?.name == "Obra nueva")
        #expect(service.rows.count == 2)
    }

    // MARK: An incoming tombstone against a queued change

    @MainActor @Test func aTombstoneParksAQueuedRenameAndSettlesAQueuedDelete() async throws {
        let service = FakeProjectService()
        let mac = try ProjectFixture(projects: [project("obra", "Obra"), project("cantera", "Cantera")],
                                     service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let obraID = try #require(mac.model.projectSyncState.pair(forSlug: "obra")?.accountId)
        let canteraID = try #require(mac.model.projectSyncState.pair(forSlug: "cantera")?.accountId)

        // Offline: a rename on one project and a delete on the other wait on disk.
        service.projectsOffline = true
        var renamed = try #require(mac.store.projects.first { $0.id == "obra" })
        renamed.name = "Obra nueva"
        try mac.store.updateThrowing(renamed)
        try mac.model.deleteProject(try #require(mac.store.projects.first { $0.id == "cantera" }))
        await mac.sync()
        #expect(mac.model.projectSyncState.pending.count == 2)

        // Meanwhile the other device deletes both.
        _ = service.put(obraID, ["baseRevision": 1, "deleted": true])
        _ = service.put(canteraID, ["baseRevision": 1, "deleted": true])
        service.projectsOffline = false
        await mac.sync()

        // The rename is parked, not dropped: the user keeps what they typed and is told why.
        let parked = try #require(mac.model.projectConflicts.first { $0.localSlug == "obra" })
        #expect(parked.note == .deletedOnService)
        #expect(parked.name == "Obra nueva")
        // The delete asked for exactly this, so the tombstone settles it.
        #expect(!mac.model.projectConflicts.contains { $0.localSlug == "cantera" })
        #expect(mac.model.projectSyncState.queue.map(\.localSlug) == ["obra"])
        // Both Mac projects are archived and unbound, and neither was removed.
        #expect(mac.projects.map(\.id) == ["cantera", "obra"])
        #expect(mac.projects.filter(\.isArchived).count == 2)
        #expect(mac.model.projectSyncState.pairs.isEmpty)
        #expect(service.rows.filter(\.deleted).count == 2)
    }

    @MainActor @Test func aRevertedAdoptionStaysDetachedAcrossARestart() async throws {
        let service = FakeProjectService()
        _ = service.seed("Obra")
        let mac = try ProjectFixture(projects: [project("obra", "obra")], service: service)
        defer { mac.tearDown() }
        await mac.signIn()
        await mac.sync()
        await mac.model.confirmProjectReconciliation()
        let entry = try #require(mac.model.projectReceipts.first { $0.outcome == .adoptedExisting })
        try mac.model.revertProjectAdoption(entry)
        #expect(mac.model.projectSyncState.detached == ["obra"])

        // A relaunch reads the detached list back, so the archived copy is not adopted again and
        // the replacement keeps the record the undo gave it.
        let restarted = mac.restart()
        await mac.sync(restarted)
        #expect(restarted.projectSyncState.detached == ["obra"])
        #expect(restarted.projectSyncState.pair(forSlug: "obra") == nil)
        #expect(mac.store.projects.first { $0.id == "obra" }?.isArchived == true)
        #expect(service.rows.count == 2)
        let replacement = try #require(mac.store.projects.first { !$0.isArchived })
        #expect(restarted.projectSyncState.pair(forSlug: replacement.id)?.accountId != entry.accountId)
    }
}
