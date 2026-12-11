import Foundation
import Testing
@testable import HallE

private final class SharedWithMeFixtureHTTP: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "shared-with-me.example.invalid"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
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

private func fixtureSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [SharedWithMeFixtureHTTP.self]
    return URLSession(configuration: config)
}

private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

private func project(_ id: String = "p-1", owner: String = "u-nico", name: String = "Atlas",
                     status: String = "active", role: String = "member") -> SharedWithMeProject {
    SharedWithMeProject(projectId: id, projectName: name, ownerUserId: owner, sharedByEmail: "nico@imba.example",
                        sharedByName: "Nico", role: role, status: status, historicalScope: "from_join")
}

private func inEnglish<T>(_ body: () -> T) -> T { PublicUICopy.$languageOverride.withValue("en", operation: body) }
private func inSpanish<T>(_ body: () -> T) -> T { PublicUICopy.$languageOverride.withValue("es", operation: body) }

/// A library whose two reads and whose account are scripted by the test.
@MainActor
private final class Harness {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swm-" + UUID().uuidString)
    var account: String? = "cuenta-a"
    var list: () async throws -> [SharedWithMeProject] = { [] }
    var bundle: (SharedWithMeProject) async throws -> SharedWithMeBundle = { _ in .init(contextMarkdown: "# Atlas") }
    var listCalls = 0
    var bundleCalls: [String] = []
    var clock = Date(timeIntervalSince1970: 1_800_000_000)

    func store(for account: String) -> SharedWithMeCacheStore {
        SharedWithMeCacheStore(file: root.appendingPathComponent(account + ".shared-with-me.json"))
    }

    func library() -> SharedWithMeLibrary {
        SharedWithMeLibrary(services: SharedWithMeServices(
            accountKey: { self.account },
            store: { self.account.map(self.store(for:)) },
            list: { self.listCalls += 1; return try await self.list() },
            bundle: { project in self.bundleCalls.append(project.id); return try await self.bundle(project) },
            now: { self.clock }
        ))
    }

    func tearDown() { try? FileManager.default.removeItem(at: root) }
}

@Suite("Shared with me · decoding and copy")
struct SharedWithMeDecodingTests {
    @Test func membershipsDecodeAndSkipWhatCannotBeTrusted() throws {
        let data = json(["ok": true, "memberships": [
            ["projectId": "p-1", "projectName": "Atlas", "ownerUserId": "u-nico", "sharedByEmail": "nico@imba.example",
             "sharedByName": NSNull(), "role": "member", "status": "active", "historicalScope": "from_join", "updatedAt": "x"],
            ["projectId": "p-2", "ownerUserId": "u-dani", "status": "pending_approval"],
            ["projectId": "p-1", "ownerUserId": "u-nico", "status": "active"],            // repeated
            ["projectId": "../../projects/mine", "ownerUserId": "u-x", "status": "active"], // not an id
            ["projectId": "p-3", "ownerUserId": "u/x", "status": "active"],                 // not an id
            ["projectId": "p-4", "ownerUserId": "u-x", "status": "revoked"],                // not a membership to show
            ["projectId": "p-5", "ownerUserId": "u-x"],                                     // no status
            ["projectId": 7, "ownerUserId": "u-x", "status": "active"],                     // wrong type
            "nonsense",
        ]])
        let listed = try JSONDecoder().decode(SharedWithMeMembershipsResponse.self, from: data).memberships
        #expect(listed.map(\.id) == ["u-nico/p-1", "u-dani/p-2"])
        #expect(listed[0].sharedByName == nil && listed[0].isWaitingForApproval == false)
        #expect(listed[1].projectName == "" && listed[1].role == "member" && listed[1].isWaitingForApproval)
    }

    @Test func aGuestBundleWithoutDocumentsDecodes() throws {
        let guest = try JSONDecoder().decode(SharedWithMeBundle.self, from: json([
            "ok": true, "projectId": "p-1", "projectName": "Atlas", "ownerUserId": "u-nico", "role": "guest",
            "historicalScope": "explicit_subset", "publicationsCount": 2,
        ]))
        #expect(guest.documents.isEmpty && guest.publicationsCount == 2 && guest.fetchedAt == nil)
        let member = try JSONDecoder().decode(SharedWithMeBundle.self, from: json([
            "projectId": "p-1", "contextMarkdown": "# Atlas", "tasksMarkdown": "  \n", "decisionsMarkdown": "- a",
        ]))
        #expect(member.documents == [.context, .decisions])
        #expect(member.text(.tasks) == nil && member.text(.project) == nil)
    }

    @Test func identityIsTheOwnerAndTheProjectTogether() {
        #expect(project("p-1", owner: "u-a").id != project("p-1", owner: "u-b").id)
        #expect(WorkspaceSelection.sharedProject("p-1") != WorkspaceSelection.project("p-1"))
    }

    @Test func namesFromTheServiceAreOnePlainLineAndSayWhoShares() {
        let hostile = project(name: "Atlas\n\u{202E}[clic](https://malo.example)")
        #expect(hostile.displayName == "Atlas [clic](https://malo.example)")
        #expect(inSpanish { project(name: "  ").displayName } == "Proyecto sin nombre")
        #expect(inSpanish { project().sharedByLine } == "Compartido por Nico (nico@imba.example)")
        #expect(inEnglish { project().sharedByLine } == "Shared by Nico (nico@imba.example)")
        var nameless = project()
        nameless.sharedByName = "jefa@banco.example"
        #expect(inSpanish { nameless.sharedByLine } == "Compartido por nico@imba.example")
    }

    @Test func markdownFromOthersIsShownAsItsCharacters() {
        let lines = SharedMarkdownLines.parse("# Atlas\n\n## Tareas  \n- [ver](https://malo.example) ![x](y)\n#sin espacio\n\u{202E}oculto\u{0007}")
        #expect(lines.map(\.kind) == [.heading(1), .blank, .heading(2), .text, .text, .text])
        #expect(lines[0].text == "Atlas" && lines[2].text == "Tareas")
        #expect(lines[3].text == "- [ver](https://malo.example) ![x](y)")
        #expect(lines[4].text == "#sin espacio")
        #expect(lines[5].text == "oculto")
        #expect(SharedMarkdownLines.parse(String(repeating: "a\n", count: 10), limit: 3).count == 3)
    }

    @Test @MainActor func everyStateHasWordsInBothLanguages() {
        let problems: [SharedWithMeProblem] = [.offline, .busy, .sessionExpired, .featureOff, .other("x")]
        for problem in problems {
            let english = inEnglish { problem.message }, spanish = inSpanish { problem.message }
            #expect(!english.isEmpty && !spanish.isEmpty && english != spanish, "\(problem)")
            #expect(inEnglish { SharedWithMeCopy.savedCopyNotice(problem, savedAt: nil) }
                != inSpanish { SharedWithMeCopy.savedCopyNotice(problem, savedAt: nil) })
        }
        let pairs: [(String, String)] = [
            (inEnglish { SharedWithMeCopy.sectionTitle }, inSpanish { SharedWithMeCopy.sectionTitle }),
            (inEnglish { SharedWithMeCopy.readOnly }, inSpanish { SharedWithMeCopy.readOnly }),
            (inEnglish { SharedWithMeCopy.waitingBadge }, inSpanish { SharedWithMeCopy.waitingBadge }),
            (inEnglish { SharedWithMeCopy.waitingDetail }, inSpanish { SharedWithMeCopy.waitingDetail }),
            (inEnglish { SharedWithMeCopy.loading }, inSpanish { SharedWithMeCopy.loading }),
            (inEnglish { SharedWithMeCopy.noLongerHere }, inSpanish { SharedWithMeCopy.noLongerHere }),
            (inEnglish { SharedWithMeCopy.guestNoDocuments }, inSpanish { SharedWithMeCopy.guestNoDocuments }),
            (inEnglish { SharedWithMeCopy.neverAudio }, inSpanish { SharedWithMeCopy.neverAudio }),
            (inEnglish { SharedWithMeCopy.accessRemoved(project()) }, inSpanish { SharedWithMeCopy.accessRemoved(project()) }),
            (inEnglish { project(role: "guest").roleLabel }, inSpanish { project(role: "guest").roleLabel }),
            (inEnglish { project(role: "admin").roleLabel }, inSpanish { project(role: "admin").roleLabel }),
            (inEnglish { project().roleLabel }, inSpanish { project().roleLabel }),
        ]
        for (english, spanish) in pairs { #expect(!english.isEmpty && !spanish.isEmpty && english != spanish, "\(english)") }
        for document in SharedWithMeBundle.Document.allCases {
            #expect(!inEnglish { document.title }.isEmpty && !inSpanish { document.title }.isEmpty)
        }
        let removed = inSpanish { SharedWithMeCopy.accessRemoved(project()) }
        #expect(removed.contains("Atlas") && removed.contains("Tus proyectos propios no cambiaron"))
        #expect(SharedWithMeProblem(URLError(.notConnectedToInternet)) == .offline)
        #expect(SharedWithMeProblem(ProjectContextClientError.apiError(status: 401, code: "unauthorized")) == .sessionExpired)
        #expect(SharedWithMeProblem(ProjectContextClientError.apiError(status: 403, code: "shared_projects_disabled")) == .featureOff)
        #expect(SharedWithMeProblem(ProjectContextClientError.apiError(status: 503, code: "x")) == .busy)
        #expect(SharedWithMeProblem(ProjectContextClientError.apiError(status: 429, code: "rate_limited")) == .busy)
    }
}

@Suite("Shared with me · library states")
@MainActor
struct SharedWithMeLibraryTests {
    @Test func afterJoiningTheProjectIsListedOpenedAndKeptForTheNextLaunch() async {
        let harness = Harness(); defer { harness.tearDown() }
        harness.list = { [project(), project("p-2", owner: "u-dani", name: "Otro", status: "pending_approval")] }
        let library = harness.library()
        #expect(library.listState == .idle)
        await library.refresh(force: true)
        #expect(library.listState == .current)
        #expect(library.projects.map(\.id) == ["u-nico/p-1", "u-dani/p-2"])
        await library.open("u-nico/p-1")
        #expect(library.content["u-nico/p-1"] == .loaded(.init(contextMarkdown: "# Atlas", fetchedAt: harness.clock)))

        // The app is opened again with no network: it is still there, with a notice.
        harness.list = { throw URLError(.notConnectedToInternet) }
        harness.bundle = { _ in throw URLError(.notConnectedToInternet) }
        let relaunched = harness.library()
        await relaunched.refresh(force: true)
        #expect(relaunched.projects.map(\.id) == ["u-nico/p-1", "u-dani/p-2"])
        #expect(relaunched.listState == .savedCopy(.offline))
        await relaunched.open("u-nico/p-1")
        #expect(relaunched.content["u-nico/p-1"]
            == .savedCopy(.init(contextMarkdown: "# Atlas", fetchedAt: harness.clock), .offline))
    }

    @Test func waitingForApprovalIsShownAndItsContentIsNeverAskedFor() async {
        let harness = Harness(); defer { harness.tearDown() }
        harness.list = { [project(status: "pending_approval")] }
        let library = harness.library()
        await library.refresh(force: true)
        await library.open("u-nico/p-1")
        #expect(library.content["u-nico/p-1"] == .waitingForApproval)
        #expect(harness.bundleCalls.isEmpty)
        // Approved: the next list says active and the documents can be read.
        harness.list = { [project()] }
        await library.refresh(force: true)
        #expect(library.content["u-nico/p-1"] == nil)
        await library.open("u-nico/p-1")
        #expect(harness.bundleCalls == ["u-nico/p-1"])
        // The service says "pending" on the read itself: shown as waiting, not as an error.
        harness.bundle = { _ in throw ProjectContextClientError.apiError(status: 403, code: "membership_pending_approval") }
        await library.open("u-nico/p-1")
        #expect(library.content["u-nico/p-1"] == .waitingForApproval)
        #expect(library.project(id: "u-nico/p-1")?.isWaitingForApproval == true)
    }

    @Test func aProjectLeavesOnlyWhenTheServiceSaysSoAndSaysItClearly() async {
        let harness = Harness(); defer { harness.tearDown() }
        harness.list = { [project(), project("p-2", owner: "u-dani", name: "Otro")] }
        let library = harness.library()
        await library.refresh(force: true)
        await library.open("u-nico/p-1")

        // A list that could not be read removes nothing.
        for failure: Error in [URLError(.timedOut), ProjectContextClientError.apiError(status: 503, code: "x"),
                               ProjectContextClientError.invalidResponse] {
            harness.list = { throw failure }
            await library.refresh(force: true)
            #expect(library.projects.count == 2 && library.removed.isEmpty)
        }

        // A list the service answered without it: gone, with a notice, and gone from the file.
        harness.list = { [project("p-2", owner: "u-dani", name: "Otro")] }
        await library.refresh(force: true)
        #expect(library.projects.map(\.id) == ["u-dani/p-2"])
        #expect(library.removed.map(\.id) == ["u-nico/p-1"])
        #expect(library.content["u-nico/p-1"] == nil)
        let saved = harness.store(for: "cuenta-a").load()
        #expect(saved.projects.map(\.id) == ["u-dani/p-2"] && saved.bundles["u-nico/p-1"] == nil)

        // Removed while reading it: same outcome.
        harness.bundle = { _ in throw ProjectContextClientError.membershipRevoked(projectId: "", purgeCaches: true) }
        await library.open("u-dani/p-2")
        #expect(library.projects.isEmpty)
        #expect(library.removed.map(\.id) == ["u-nico/p-1", "u-dani/p-2"])
        #expect(harness.store(for: "cuenta-a").load().projects.isEmpty)
        library.dismissRemoved(project())
        #expect(library.removed.map(\.id) == ["u-dani/p-2"])
    }

    @Test func aProjectThatNoLongerExistsAlsoLeaves() async {
        let harness = Harness(); defer { harness.tearDown() }
        harness.list = { [project()] }
        harness.bundle = { _ in throw ProjectContextClientError.apiError(status: 404, code: "not_found") }
        let library = harness.library()
        await library.refresh(force: true)
        await library.open("u-nico/p-1")
        #expect(library.projects.isEmpty && library.removed.count == 1)
    }

    @Test func withoutASavedCopyAnErrorIsShownNotAnEmptyList() async {
        let harness = Harness(); defer { harness.tearDown() }
        harness.list = { throw URLError(.notConnectedToInternet) }
        let library = harness.library()
        await library.refresh(force: true)
        #expect(library.listState == .failed(.offline) && library.projects.isEmpty)
        harness.list = { [project()] }
        harness.bundle = { _ in throw ProjectContextClientError.apiError(status: 500, code: "boom") }
        await library.refresh(force: true)
        await library.open("u-nico/p-1")
        #expect(library.content["u-nico/p-1"] == .failed(.busy))
    }

    @Test func anEndedSessionOrTheFeatureOffHidesWhatWasSaved() async {
        for (error, problem) in [
            (ProjectContextClientError.apiError(status: 401, code: "unauthorized"), SharedWithMeProblem.sessionExpired),
            (ProjectContextClientError.apiError(status: 403, code: "shared_projects_disabled"), .featureOff),
        ] {
            let harness = Harness(); defer { harness.tearDown() }
            harness.list = { [project()] }
            let library = harness.library()
            await library.refresh(force: true)
            await library.open("u-nico/p-1")
            harness.list = { throw error }
            await library.refresh(force: true)
            #expect(library.projects.isEmpty && library.content.isEmpty)
            #expect(library.listState == .failed(problem))
            #expect(library.removed.isEmpty)
            // Nor does it wait on disk for the next launch.
            #expect(!FileManager.default.fileExists(atPath: harness.store(for: "cuenta-a").file.path))
        }
    }

    @Test func signedOutOrSwitchedAccountShowsNothingOfTheOtherAccount() async {
        let harness = Harness(); defer { harness.tearDown() }
        harness.list = { [project()] }
        let library = harness.library()
        await library.refresh(force: true)
        #expect(library.projects.count == 1)

        harness.account = nil
        await library.refresh(force: true)
        #expect(library.projects.isEmpty && library.listState == .idle && harness.listCalls == 1)

        harness.account = "cuenta-b"
        harness.list = { [] }
        await library.refresh(force: true)
        #expect(library.projects.isEmpty && library.removed.isEmpty)
        #expect(harness.store(for: "cuenta-a").load().projects.count == 1)   // a's file is a's
        #expect(harness.store(for: "cuenta-b").load().projects.isEmpty)
    }

    @Test func anAnswerThatArrivesAfterTheAccountChangedIsDropped() async {
        let harness = Harness(); defer { harness.tearDown() }
        let library = harness.library()
        harness.list = {
            harness.account = "cuenta-b"                     // the person switches while the read is in flight
            await library.refresh(force: true)               // b's own (empty) list
            return [project()]                               // a's answer arrives late
        }
        var first = true
        let aList = harness.list
        harness.list = { if first { first = false; return try await aList() } else { return [] } }
        await library.refresh(force: true)
        #expect(library.projects.isEmpty)
        #expect(harness.store(for: "cuenta-b").load().projects.isEmpty)
    }

    /// The session changes during a read and nothing tells the library before the answer lands:
    /// the answer is neither shown nor written into the new account's file.
    @Test func aLateAnswerIsNeverWrittenIntoAnotherAccountsFile() async {
        let harness = Harness(); defer { harness.tearDown() }
        harness.list = { harness.account = "cuenta-b"; return [project()] }
        let library = harness.library()
        await library.refresh(force: true)
        #expect(library.projects.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: harness.store(for: "cuenta-b").file.path))
        #expect(!FileManager.default.fileExists(atPath: harness.store(for: "cuenta-a").file.path))

        // The same while a project is being read.
        harness.account = "cuenta-a"
        harness.list = { [project()] }
        await library.refresh(force: true)
        harness.bundle = { _ in harness.account = "cuenta-b"; return .init(contextMarkdown: "# de A") }
        await library.open("u-nico/p-1")
        #expect(library.projects.isEmpty && library.content.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: harness.store(for: "cuenta-b").file.path))
        #expect(harness.store(for: "cuenta-a").load().bundles.isEmpty)

        // And signed out mid-read.
        harness.account = "cuenta-a"
        await library.refresh(force: true)
        harness.bundle = { _ in harness.account = nil; return .init(contextMarkdown: "# de A") }
        await library.open("u-nico/p-1")
        #expect(library.projects.isEmpty)
        #expect(harness.store(for: "cuenta-a").load().bundles.isEmpty)
    }

    @Test func refreshingIsThrottledUnlessForced() async {
        let harness = Harness(); defer { harness.tearDown() }
        let library = harness.library()
        await library.refresh()
        await library.refresh()
        #expect(harness.listCalls == 1)
        harness.clock += 301
        await library.refresh()
        await library.refresh(force: true)
        #expect(harness.listCalls == 3)
        // A read that failed is tried again at the next chance, not five minutes later.
        harness.list = { throw URLError(.timedOut) }
        await library.refresh(force: true)
        await library.refresh()
        #expect(harness.listCalls == 5)
    }
}

/// The separation the brief asks to be demonstrated: a shared project only ever causes reads of two
/// routes, and nothing of the person's own projects is written, deleted or uploaded because of it.
@Suite("Shared with me · never reaches the person's own projects", .serialized)
@MainActor
struct SharedWithMeSeparationTests {
    private let origin = URL(string: "https://shared-with-me.example.invalid")!

    @Test func aSharedProjectOnlyCausesReadsAndLeavesOwnProjectFilesUntouched() async throws {
        // The person's own data, beside the account caches: a project directory and its mirror.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swm-own-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let aliases = root.appendingPathComponent("aliases.json")
        let own = AliasStore(fileURL: aliases, seed: [Project(id: "atlas", name: "Atlas", aliases: [])])
        own.save()
        let mirror = root.appendingPathComponent("Projects/Atlas", isDirectory: true)
        try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
        try "mío".write(to: mirror.appendingPathComponent("CONTEXT.md"), atomically: true, encoding: .utf8)
        func ownFiles() throws -> [String: Data] {
            var files: [String: Data] = [:]
            for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! {
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                if !isDirectory.boolValue, !url.lastPathComponent.hasSuffix(".shared-with-me.json") {
                    files[url.resolvingSymlinksInPath().path.replacingOccurrences(of: root.resolvingSymlinksInPath().path, with: "")] = try Data(contentsOf: url)
                }
            }
            return files
        }
        let before = try ownFiles()
        #expect(before.keys.contains("/aliases.json") && before.keys.contains("/Projects/Atlas/CONTEXT.md"))

        // Someone else's project with the very id and name of the person's own one.
        var requests: [(method: String, path: String, query: String?, body: Bool)] = []
        var removedOnServer = false
        SharedWithMeFixtureHTTP.handler = { request in
            requests.append((request.httpMethod ?? "", request.url!.path, request.url!.query,
                             request.httpBody != nil || request.httpBodyStream != nil))
            if request.url!.path.hasSuffix("/memberships/mine") {
                return (200, json(["ok": true, "memberships": removedOnServer ? [] : [[
                    "projectId": "atlas", "projectName": "Atlas", "ownerUserId": "u-nico",
                    "sharedByEmail": "nico@imba.example", "role": "member", "status": "active",
                ]]]))
            }
            if removedOnServer {
                // A hostile or confused answer that asks for a purge and names the own project.
                return (403, json(["ok": false, "error": "membership_revoked", "purgeCaches": true, "projectId": "atlas"]))
            }
            return (200, json(["projectId": "atlas", "projectName": "Atlas", "ownerUserId": "u-nico",
                               "contextMarkdown": "# De Nico", "tasksMarkdown": "- x", "decisionsMarkdown": ""]))
        }
        defer { SharedWithMeFixtureHTTP.handler = nil }
        let session = fixtureSession()
        let store = SharedWithMeCacheStore(root: root, origin: origin, userId: "u-me")
        let library = SharedWithMeLibrary(services: SharedWithMeServices(
            accountKey: { "cuenta" },
            store: { store },
            list: { try await ProjectContextEngineClient.myMemberships(origin: self.origin, bearerToken: "s", session: session) },
            bundle: { try await ProjectContextEngineClient.sharedWithMeBundle(origin: self.origin, bearerToken: "s",
                                                                              project: $0, session: session) }
        ))

        await library.refresh(force: true)
        await library.open("u-nico/atlas")
        if case .loaded(let bundle) = library.content["u-nico/atlas"] {
            #expect(bundle.contextMarkdown == "# De Nico")
        } else { Issue.record("the shared project should have opened") }
        #expect(FileManager.default.fileExists(atPath: store.file.path))
        #expect(try ownFiles() == before)

        // Removed from it, first seen on the read of the project, then on the list.
        removedOnServer = true
        await library.open("u-nico/atlas")
        await library.refresh(force: true)
        #expect(library.projects.isEmpty && library.removed.map(\.id) == ["u-nico/atlas"])

        // Every request was a read with no body, of exactly the two member routes.
        #expect(requests.count == 4)
        for request in requests {
            #expect(request.method == "GET")
            #expect(request.body == false)
            #expect(request.path == "/account/v1/context/memberships/mine"
                || request.path == "/account/v1/context/projects/atlas/bundle")
        }
        #expect(requests.filter { $0.path.hasSuffix("/bundle") }.allSatisfy { $0.query == "ownerUserId=u-nico" })

        // The person's own project, its directory entry and its mirrored notes are byte for byte the same.
        #expect(try ownFiles() == before)
        #expect(AliasStore(fileURL: aliases, seed: []).projects.map(\.id) == ["atlas"])
    }

    /// The shared-with-me code does not name the stores, queues or writers of the person's own projects.
    @Test func theSharedWithMeSourcesDoNotNameOwnProjectWriters() throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/HallE/Workspace")
        let forbidden = ["AliasStore", "writeLocalBundle", "sharedProjectRevocationHandler", "purgeSharedProjectCaches",
                         "projectSync", "ProjectEditorView", "localProjectsDirectory", "\"POST\"", "\"PUT\"", "\"DELETE\"",
                         "\"PATCH\""]
        for name in ["SharedWithMe.swift", "SharedWithMeViews.swift"] {
            let source = try String(contentsOf: workspace.appendingPathComponent(name), encoding: .utf8)
            for word in forbidden { #expect(!source.contains(word), "\(name) mentions \(word)") }
        }
    }
}
