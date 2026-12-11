import Foundation
import Testing
@testable import HallE

private final class SharedProjectsFixtureHTTP: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "shared-context.example.invalid"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

private func makeFixtureSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [SharedProjectsFixtureHTTP.self]
    return URLSession(configuration: config)
}

private func readJSONBody(_ request: URLRequest) throws -> [String: Any] {
    let data: Data
    if let body = request.httpBody {
        data = body
    } else if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var acc = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buf, maxLength: buf.count)
            if count <= 0 { break }
            acc.append(buf, count: count)
        }
        data = acc
    } else {
        return [:]
    }
    return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

@Suite("Shared Projects Phase 3 & 4", .serialized)
struct SharedProjectsTests {
    private let origin = URL(string: "https://shared-context.example.invalid")!

    @Test func panelIdentityChangesForFullSessionProjectAndMeeting() throws {
        let expiry = Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000
        let credentials = AccountCredentials(userId: "user", token: "first-token", expiresAt: expiry)
        let account = AccountConnection(origin: origin, credentials: credentials)
        let base = SharedProjectPanelIdentity(account: account, projectId: "project", meetingId: "meeting")
        #expect(base.tokenFingerprint != Data(credentials.token.utf8))
        #expect(base.tokenFingerprint?.count == 32)
        var renewed = account
        renewed.credentials.expiresAt += 60_000
        #expect(base == SharedProjectPanelIdentity(account: renewed, projectId: "project", meetingId: "meeting"))
        var newToken = account
        newToken.credentials.token = "second-token"
        #expect(base != SharedProjectPanelIdentity(account: newToken, projectId: "project", meetingId: "meeting"))
        var newOrigin = account
        newOrigin.origin = URL(string: "https://another.example.invalid")!
        #expect(base != SharedProjectPanelIdentity(account: newOrigin, projectId: "project", meetingId: "meeting"))
        var newUser = account
        newUser.credentials.userId = "other-user"
        #expect(base != SharedProjectPanelIdentity(account: newUser, projectId: "project", meetingId: "meeting"))
        #expect(base != SharedProjectPanelIdentity(account: nil, projectId: "project", meetingId: "meeting"))
        #expect(base != SharedProjectPanelIdentity(account: account, projectId: "other-project", meetingId: "meeting"))
        #expect(base != SharedProjectPanelIdentity(account: account, projectId: "project", meetingId: "other-meeting"))
    }

    // MARK: - Feature flag & local beta preview toggle

    @Test func sharedProjectsFeatureDefaultsOffAndRespectsLocalBetaToggle() throws {
        let suite = "test.halle.shared-projects.flags." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let empty = try JSONDecoder().decode(AccountSessionFeatures.self, from: Data(#"{}"#.utf8))
        #expect(empty.sharedProjects == false)
        #expect(SharedProjectsFeatureGate.isUIEnabled(serverFeatures: empty, defaults: defaults) == false)

        let wrongType = try JSONDecoder().decode(AccountSessionFeatures.self, from: Data(#"{"sharedProjects":"on"}"#.utf8))
        #expect(wrongType.sharedProjects == false)

        let serverOff = try JSONDecoder().decode(AccountSessionFeatures.self, from: Data(#"{"sharedProjects":false}"#.utf8))
        #expect(SharedProjectsFeatureGate.isUIEnabled(serverFeatures: serverOff, defaults: defaults) == false)

        defaults.set(true, forKey: AppPreferences.localSharedProjectsPreviewKey)
        #expect(SharedProjectsFeatureGate.isUIEnabled(serverFeatures: serverOff, defaults: defaults) == true)

        defaults.set(false, forKey: AppPreferences.localSharedProjectsPreviewKey)
        let serverOn = try JSONDecoder().decode(AccountSessionFeatures.self, from: Data(#"{"sharedProjects":true}"#.utf8))
        #expect(SharedProjectsFeatureGate.isUIEnabled(serverFeatures: serverOn, defaults: defaults) == true)
    }

    @Test @MainActor func accountAgendaModelExposesEffectiveFlagWithLocalPreviewToggle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "test.halle.shared-projects.model." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: root)
            prefs.removePersistentDomain(forName: suite)
        }

        let model = AccountAgendaModel(
            preferences: prefs,
            cacheRoot: { root },
            photoCacheDirectory: { root.appendingPathComponent("Photos", isDirectory: true) },
            projectsDirectory: { root.appendingPathComponent("Projects", isDirectory: true) },
            loadVault: { nil },
            saveVault: { _ in },
            transport: makeFixtureSession()
        )
        #expect(model.features.sharedProjects == false)
        #expect(model.localSharedProjectsPreview == false)
        #expect(model.sharedProjectsUIEnabled == false)

        model.localSharedProjectsPreview = true
        #expect(model.sharedProjectsUIEnabled == true)
        #expect(prefs.bool(forKey: AppPreferences.localSharedProjectsPreviewKey) == true)
    }

    // MARK: - Phase 3: Cache purge on 403 membership_revoked / outbox

    @Test func cachePurgerClearsThirdPartyProjectAndRevokedSharesWhilePreservingPersonalRecordings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        let cacheRoot = root.appendingPathComponent("PrivateAgenda", isDirectory: true)
        let photoRoot = root.appendingPathComponent("PhotoCache", isDirectory: true)
        let projectsDir = root.appendingPathComponent("Projects", isDirectory: true)
        let recordingsDir = root.appendingPathComponent("Recordings", isDirectory: true)
        let userId = "user-member-1"

        // Personal recording in Recordings/ must survive intact.
        let personalRecordingFolder = recordingsDir.appendingPathComponent("SharedProjectAlpha/2026-12-10-my-recording", isDirectory: true)
        try fm.createDirectory(at: personalRecordingFolder, withIntermediateDirectories: true)
        let personalSessionFile = personalRecordingFolder.appendingPathComponent("session.json")
        let personalTranscriptFile = personalRecordingFolder.appendingPathComponent("transcript.json")
        let personalAudioFile = personalRecordingFolder.appendingPathComponent("mic.m4a")
        try Data("{\"id\":\"rec-1\"}".utf8).write(to: personalSessionFile)
        try Data("{\"text\":\"personal notes\"}".utf8).write(to: personalTranscriptFile)
        try Data("audio-bytes".utf8).write(to: personalAudioFile)

        // Materialized third-party project bundle in Projects/ must be purged.
        let bundle = ProjectLivingBundlePayload(
            projectId: "proj-shared-1",
            projectName: "Shared Client Alpha",
            contextMarkdown: "# Shared Client Alpha",
            tasksMarkdown: "- [ ] Task 1",
            decisionsMarkdown: "- Decision 1",
            projectMarkdown: "---\nproject_id: \"proj-shared-1\"\n---\n"
        )
        let projectFolder = try ProjectContextEngineClient.writeLocalBundle(bundle, root: projectsDir)
        let unrelatedProjectFolder = try ProjectContextEngineClient.writeLocalBundle(
            ProjectLivingBundlePayload(
                projectId: "proj-other",
                projectName: "Personal Project Beta",
                contextMarkdown: "# Personal",
                tasksMarkdown: "",
                decisionsMarkdown: ""
            ),
            root: projectsDir
        )

        // Transcript cache: one shared meeting recording + one personal meeting recording.
        let transcriptCache = AccountTranscriptCache(root: cacheRoot, origin: origin, userId: userId)
        try transcriptCache.save("third-party transcript", meetingId: "m-shared-1", recordingId: "r-shared-1")
        try transcriptCache.save("my own transcript", meetingId: "m-personal-1", recordingId: "r-personal-1")

        // Share links: one revoked share token + one unrelated personal share token.
        let shareStore = AccountShareLinkStore(root: cacheRoot, origin: origin, userId: userId)
        try shareStore.remember(
            URL(string: "https://shared-context.example.invalid/s/tok-revoked-abc")!,
            meetingId: "m-shared-1",
            recordingId: "r-shared-1",
            shareId: "share-revoked-1"
        )
        let personalShareURL = URL(string: "https://shared-context.example.invalid/s/tok-keep-xyz")!
        try shareStore.remember(
            personalShareURL,
            meetingId: "m-personal-1",
            recordingId: "r-personal-1",
            shareId: "share-personal-1"
        )

        // Photo cache: one shared meeting photo + one personal photo.
        let photoCache = AccountPhotoCache(root: photoRoot, origin: origin, userId: userId)
        let sharedPhoto = AccountMeetingPhoto(id: "p-shared", contentType: "image/jpeg", bytes: 4)
        let personalPhoto = AccountMeetingPhoto(id: "p-personal", contentType: "image/jpeg", bytes: 4)
        try photoCache.save(Data([1, 2, 3, 4]), meetingId: "m-shared-1", photo: sharedPhoto)
        try photoCache.save(Data([5, 6, 7, 8]), meetingId: "m-personal-1", photo: personalPhoto)

        // SharedProjectLocalCacheStore entry.
        let sharedStore = SharedProjectLocalCacheStore(root: cacheRoot, origin: origin, userId: userId)
        try sharedStore.upsert(
            SharedProjectLocalCacheEntry(
                projectId: "proj-shared-1",
                projectName: "Shared Client Alpha",
                ownerUserId: "other-owner",
                bundle: bundle
            )
        )

        var calendarCache = AccountCalendarCache(
            meetings: [
                AccountMeeting(
                    id: "m-shared-1",
                    title: "Shared sync",
                    startAt: "2026-12-10T10:00:00Z",
                    endAt: "2026-12-10T11:00:00Z",
                    revision: 1,
                    deleted: false,
                    recordings: [AccountRecording(id: "r-shared-1", status: "completed", transcript: nil, transcriptAvailable: true)],
                    project: AccountProject(id: "proj-shared-1", name: "Shared Client Alpha"),
                    photos: [sharedPhoto], ownerUserId: "other-owner"
                ),
                AccountMeeting(
                    id: "m-personal-1", title: "My own meeting", startAt: "2026-12-10T12:00:00Z",
                    endAt: "2026-12-10T13:00:00Z", revision: 1, deleted: false,
                    recordings: [AccountRecording(id: "r-personal-1", status: "completed", transcript: nil, transcriptAvailable: true)],
                    project: AccountProject(id: "proj-shared-1", name: "Shared Client Alpha"), photos: [personalPhoto]
                ),
            ],
            projectSync: {
                var s = AccountProjectSyncState()
                s.pairs = [ProjectPair(accountId: "proj-shared-1", localSlug: "shared-client-alpha", name: "Shared Client Alpha", archived: false, revision: 1)]
                s.records = [AccountProjectRecord(id: "proj-shared-1", name: "Shared Client Alpha", revision: 1, deleted: false, archived: false)]
                return s
            }()
        )

        let result = SharedProjectCachePurger.purge(
            projectId: "proj-shared-1",
            revokedShareTokens: ["tok-revoked-abc"],
            cacheRoot: cacheRoot,
            photoCacheRoot: photoRoot,
            projectsDirectory: projectsDir,
            recordingsDirectory: recordingsDir,
            origin: origin,
            userId: userId,
            calendarCache: &calendarCache
        )

        #expect(result.removedSharedCacheEntry == true)
        #expect(result.removedTranscriptCount == 1)
        #expect(result.removedShareLinkCount == 1)
        #expect(result.removedPhotoCount == 1)
        #expect(result.removedProjectSyncBindings == 2)
        #expect(!fm.fileExists(atPath: projectFolder.path))
        #expect(fm.fileExists(atPath: unrelatedProjectFolder.path))

        #expect(sharedStore.entry(for: "proj-shared-1") == nil)
        #expect(transcriptCache.load(meetingId: "m-shared-1", recordingId: "r-shared-1") == nil)
        #expect(transcriptCache.load(meetingId: "m-personal-1", recordingId: "r-personal-1") == "my own transcript")
        #expect(shareStore.url(meetingId: "m-shared-1", recordingId: "r-shared-1", shareId: "share-revoked-1") == nil)
        #expect(shareStore.url(meetingId: "m-personal-1", recordingId: "r-personal-1", shareId: "share-personal-1") == personalShareURL)
        #expect(photoCache.load(meetingId: "m-shared-1", photo: sharedPhoto) == nil)
        #expect(photoCache.load(meetingId: "m-personal-1", photo: personalPhoto) != nil)
        #expect(calendarCache.meetings.map(\.id) == ["m-personal-1"])
        #expect(calendarCache.projectSync?.pairs.isEmpty == true)

        // Personal recordings are completely untouched!
        #expect(fm.fileExists(atPath: personalSessionFile.path))
        #expect(fm.fileExists(atPath: personalTranscriptFile.path))
        #expect(fm.fileExists(atPath: personalAudioFile.path))
    }

    @Test @MainActor func http403MembershipRevokedPurgesCachesWithoutTouchingRecordings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "test.halle.shared-projects.http403." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: root)
            prefs.removePersistentDomain(forName: suite)
        }

        let cacheRoot = root.appendingPathComponent("PrivateAgenda", isDirectory: true)
        let projectsDir = root.appendingPathComponent("Projects", isDirectory: true)
        let recordingsDir = root.appendingPathComponent("Recordings", isDirectory: true)
        let personalFile = recordingsDir.appendingPathComponent("own-recording/session.json")
        try FileManager.default.createDirectory(at: personalFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"id\":\"own\"}".utf8).write(to: personalFile)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SharedProjectsFixtureHTTP.self]
        final class Box { var value: String? }
        let box = Box()
        let model = AccountAgendaModel(
            preferences: prefs,
            cacheRoot: { cacheRoot },
            photoCacheDirectory: { root.appendingPathComponent("Photos", isDirectory: true) },
            projectsDirectory: { projectsDir },
            loadVault: { box.value },
            saveVault: { box.value = $0 },
            transport: URLSession(configuration: config),
            transcriptLibrary: AccountTranscriptLibrary(root: recordingsDir)
        )
        model.endpoint = origin.absoluteString

        SharedProjectsFixtureHTTP.handler = { req in
            switch req.url?.path {
            case "/account/v1/auth/email/start":
                return (200, Data(#"{"challengeId":"c1"}"#.utf8))
            case "/account/v1/auth/email/verify":
                let exp = Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000
                return (200, Data(#"{"userId":"user-1","token":"tok-1","expiresAt":\#(exp),"email":"u1@example.invalid"}"#.utf8))
            case "/account/v1/auth/session":
                return (200, Data(#"{"userId":"user-1","features":{"sharedProjects":true}}"#.utf8))
            case "/account/v1/meetings":
                return (200, Data(#"{"meetings":[],"version":"0123456789abcdef0123456789abcdef"}"#.utf8))
            case "/account/v1/context/projects/proj-revoked/bundle":
                return (403, Data(#"{"error":"membership_revoked","purgeCaches":true,"projectId":"proj-revoked"}"#.utf8))
            default:
                return (404, Data(#"{"error":"not_found"}"#.utf8))
            }
        }

        await model.run {
            model.email = "u1@example.invalid"
            try await model.startEmail()
            model.code = "12345678"
            try await model.finishEmail()
        }

        let store = try model.sharedProjectCacheStore()
        try store.upsert(SharedProjectLocalCacheEntry(projectId: "proj-revoked", projectName: "Revoked Project"))
        // The marker Coordinator writes into the bundle header. A name alone is
        // not proof the folder belongs to the revoked shared project.
        let revokedFolder = try ProjectContextEngineClient.writeLocalBundle(
            ProjectLivingBundlePayload(
                projectId: "proj-revoked",
                projectName: "Revoked Project",
                contextMarkdown: "# R\n\n> Proyecto ID: `proj-revoked`\n",
                tasksMarkdown: "",
                decisionsMarkdown: ""
            ),
            root: projectsDir
        )
        let transcriptCache = AccountTranscriptCache(root: cacheRoot, origin: origin, userId: "user-1")
        try transcriptCache.save("cached", meetingId: "m-revoked", recordingId: "r-revoked")
        try store.upsert(
            SharedProjectLocalCacheEntry(
                projectId: "proj-revoked",
                projectName: "Revoked Project",
                thirdPartyRecordings: [SharedProjectCachedRecordingRef(meetingId: "m-revoked", recordingId: "r-revoked")]
            )
        )

        var caughtRevoked = false
        do {
            _ = try await ProjectContextEngineClient.fetchProjectBundle(
                origin: origin,
                bearerToken: "tok-1",
                projectId: "proj-revoked",
                session: model.contextTransportSession,
                onMembershipRevoked: model.sharedProjectRevocationHandler
            )
        } catch let error as ProjectContextClientError {
            if case .membershipRevoked(let pid, let purge) = error {
                caughtRevoked = (pid == "proj-revoked" && purge)
            }
        }

        #expect(caughtRevoked)
        #expect(store.entry(for: "proj-revoked") == nil)
        #expect(!FileManager.default.fileExists(atPath: revokedFolder.path))
        #expect(transcriptCache.load(meetingId: "m-revoked", recordingId: "r-revoked") == nil)
        #expect(FileManager.default.fileExists(atPath: personalFile.path))
    }

    @Test @MainActor func staleRevocationCallbackCannotPurgeAnotherAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "test.halle.shared-projects.session." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { try? FileManager.default.removeItem(at: root); prefs.removePersistentDomain(forName: suite) }
        final class Box { var vault: String?; var user = "first" }
        let box = Box()
        let model = AccountAgendaModel(preferences: prefs, cacheRoot: { root },
            photoCacheDirectory: { root.appendingPathComponent("photos") },
            projectsDirectory: { root.appendingPathComponent("projects") },
            loadVault: { box.vault }, saveVault: { box.vault = $0 }, transport: makeFixtureSession())
        model.endpoint = origin.absoluteString
        SharedProjectsFixtureHTTP.handler = { req in
            switch req.url?.path {
            case "/account/v1/auth/email/start": return (200, Data(#"{"challengeId":"c1"}"#.utf8))
            case "/account/v1/auth/email/verify":
                let exp = Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000
                return (200, Data("{\"userId\":\"\(box.user)\",\"token\":\"tok-\(box.user)\",\"expiresAt\":\(exp)}".utf8))
            case "/account/v1/auth/session": return (200, Data("{\"userId\":\"\(box.user)\",\"features\":{}}".utf8))
            case "/account/v1/meetings": return (200, Data(#"{"meetings":[],"version":"0123456789abcdef0123456789abcdef"}"#.utf8))
            default: return (404, Data(#"{"error":"not_found"}"#.utf8))
            }
        }
        func signIn() async {
            await model.run {
                model.email = "\(box.user)@example.invalid"
                try await model.startEmail()
                model.code = "12345678"
                try await model.finishEmail()
            }
        }
        await signIn()
        #expect(model.account?.credentials.userId == "first")
        let firstAccount = try #require(model.account)
        let oldHandler = model.sharedProjectRevocationHandler
        try await model.signOut()
        box.user = "second"
        await signIn()
        #expect(model.account?.credentials.userId == "second")
        let store = try model.sharedProjectCacheStore()
        try store.upsert(SharedProjectLocalCacheEntry(projectId: "same-project"))
        #expect(throws: AccountAgendaError.self) {
            try model.rememberSharedProject(projectId: "stale-project", projectName: "Stale", ownerUserId: "owner",
                                            expected: firstAccount, generation: model.sharedProjectCacheGeneration("stale-project"))
        }
        #expect(store.entry(for: "stale-project") == nil)
        await oldHandler("same-project", [])
        #expect(store.entry(for: "same-project") != nil)
        await model.sharedProjectRevocationHandler("same-project", [])
        #expect(store.entry(for: "same-project") == nil)

        let account = try #require(model.account)
        try model.rememberSharedProject(projectId: "shared-project", projectName: "Shared", ownerUserId: "owner", expected: account, generation: model.sharedProjectCacheGeneration("shared-project"))
        try model.rememberSharedProject(projectId: "own-project", projectName: "Own", ownerUserId: "second", expected: account, generation: model.sharedProjectCacheGeneration("own-project"))
        #expect(store.entry(for: "own-project") == nil)
        SharedProjectsFixtureHTTP.handler = { _ in throw URLError(.notConnectedToInternet) }
        do {
            try await model.reconcileSharedProjects(for: account)
            Issue.record("Offline reconciliation must fail and retry")
        } catch { }
        #expect(store.entry(for: "shared-project") != nil)
        for version in ["full", "narrow", "replacement"] {
            var previous = try #require(store.entry(for: "shared-project"))
            previous.bundle = ProjectLivingBundlePayload(projectId: "shared-project", projectName: "Shared",
                                                         contextMarkdown: "Restricted previous material",
                                                         tasksMarkdown: "", decisionsMarkdown: "")
            try store.upsert(previous)
            SharedProjectsFixtureHTTP.handler = { _ in
                (200, Data("""
                {"ok":true,"scopeId":"shared-project","ownerUserId":"owner","historicalScope":"explicit_subset",
                 "sinceRevision":0,"latestRevision":1,"events":[],"tombstones":[],"cacheGrantVersion":"\(version)"}
                """.utf8))
            }
            let generation = model.sharedProjectCacheGeneration("shared-project")
            try await model.reconcileSharedProjects(for: account)
            #expect(store.entry(for: "shared-project")?.bundle == nil)
            #expect(store.entry(for: "shared-project")?.cacheGrantVersion == version)
            #expect(model.sharedProjectCacheGeneration("shared-project") == generation + 1)
            try model.rememberSharedProject(projectId: "shared-project", projectName: "Current", ownerUserId: "owner",
                                            expected: account, generation: generation + 1)
            try await model.reconcileSharedProjects(for: account)
            #expect(store.entry(for: "shared-project")?.projectName == "Current")
        }
        try store.upsert(SharedProjectLocalCacheEntry(projectId: "a-failing-project", ownerUserId: "owner"))
        SharedProjectsFixtureHTTP.handler = { req in
            #expect(req.url?.query?.contains("ownerUserId=owner") == true)
            if req.url?.path.contains("a-failing-project") == true { return (503, Data()) }
            return (403, Data(#"{"error":"membership_revoked","purgeCaches":true,"projectId":"shared-project"}"#.utf8))
        }
        let staleGeneration = model.sharedProjectCacheGeneration("shared-project")
        await #expect(throws: ProjectContextClientError.self) {
            try await model.reconcileSharedProjects(for: account)
        }
        #expect(store.entry(for: "a-failing-project") != nil)
        #expect(!model.isRevalidatingSharedProject("shared-project"))
        #expect(store.entry(for: "shared-project") == nil)
        #expect(throws: AccountAgendaError.self) {
            try model.rememberSharedProject(projectId: "shared-project", projectName: "Shared", ownerUserId: "owner",
                                            expected: account, generation: staleGeneration)
        }
        #expect(store.entry(for: "shared-project") == nil)
    }

    @Test func outboxMembershipRevokedTriggersPurgeCallbackWithTokens() async throws {
        let session = makeFixtureSession()
        SharedProjectsFixtureHTTP.handler = { req in
            #expect(req.url?.path == "/account/v1/context/sync/proj-99/outbox")
            let json = #"""
            {
              "ok": true,
              "scopeId": "proj-99",
              "ownerUserId": "owner-1",
              "historicalScope": "from_join",
              "sinceRevision": 0,
              "latestRevision": 4,
              "events": [
                {
                  "id": "ev-1",
                  "event_type": "membership_revoked",
                  "payload": {
                    "projectId": "proj-99",
                    "revokedProjectId": "proj-99",
                    "memberUserId": "user-2",
                    "purgeCaches": true,
                    "revokedShareTokens": ["s-tok-1", "s-tok-2"]
                  },
                  "revision": 4,
                  "created_at": "2026-12-10T10:00:00Z"
                }
              ],
              "tombstones": []
            }
            """#
            return (200, Data(json.utf8))
        }

        actor Recorder {
            var calls: [(String, [String])] = []
            func record(_ pid: String, _ tokens: [String]) { calls.append((pid, tokens)) }
        }
        let recorder = Recorder()
        let res = try await ProjectContextEngineClient.pullOutbox(
            origin: origin,
            bearerToken: "tok",
            scopeId: "proj-99",
            sinceRevision: 0,
            currentUserId: "user-2",
            session: session
        ) { pid, tokens in
            await recorder.record(pid, tokens)
        }

        #expect(res.latestRevision == 4)
        let calls = await recorder.calls
        #expect(calls.count == 1)
        #expect(calls.first?.0 == "proj-99")
        #expect(calls.first?.1 == ["s-tok-1", "s-tok-2"])
    }

    @Test func offboardingAnotherMemberDoesNotPurgeTheActor() async throws {
        let session = makeFixtureSession()
        SharedProjectsFixtureHTTP.handler = { _ in
            (200, Data(#"{"ok":true,"projectId":"proj-1","ownerUserId":"owner","memberUserId":"other","status":"revoked","revision":1,"purgeCaches":true,"revokedShareTokens":[]}"#.utf8))
        }
        actor Recorder {
            var count = 0
            func record() { count += 1 }
        }
        let recorder = Recorder()
        _ = try await ProjectContextEngineClient.offboardMember(
            origin: origin, bearerToken: "token", projectId: "proj-1", memberUserId: "other",
            currentUserId: "owner", session: session
        ) { _, _ in await recorder.record() }
        #expect(await recorder.count == 0)
        _ = try await ProjectContextEngineClient.offboardMember(
            origin: origin, bearerToken: "token", projectId: "proj-1", memberUserId: "other",
            currentUserId: "other", session: session
        ) { _, _ in await recorder.record() }
        #expect(await recorder.count == 1)
        _ = try await ProjectContextEngineClient.revokeMembership(
            origin: origin, bearerToken: "token", projectId: "proj-1", memberUserId: "other",
            currentUserId: "owner", session: session
        ) { _, _ in await recorder.record() }
        #expect(await recorder.count == 1)
        _ = try await ProjectContextEngineClient.revokeMembership(
            origin: origin, bearerToken: "token", projectId: "proj-1", memberUserId: "other",
            currentUserId: "other", session: session
        ) { _, _ in await recorder.record() }
        #expect(await recorder.count == 2)
    }

    // MARK: - Phase 4: UUID lowercase normalization in meeting visibility

    @Test func meetingVisibilityNormalizesUUIDToLowercaseInURLAndSerializesSignal() async throws {
        let session = makeFixtureSession()
        let upperMeetingID = "A1B2C3D4-E5F6-4789-ABCD-0123456789EF"
        let lowerMeetingID = upperMeetingID.lowercased()
        var capturedPaths: [String] = []
        var capturedPutBody: [String: Any]?

        SharedProjectsFixtureHTTP.handler = { req in
            capturedPaths.append(req.url?.path ?? "")
            if req.httpMethod == "PUT" {
                capturedPutBody = try readJSONBody(req)
            }
            let payload = #"""
            {
              "ok": true,
              "ownerUserId": "user-1",
              "projectOwnerUserId": "user-1",
              "projectId": "proj-1",
              "meetingId": "\#(lowerMeetingID)",
              "visibilityMode": "private_override",
              "audienceNature": "external",
              "calendarInvitedEmails": ["client@external.example", "team@internal.example"],
              "confirmedAttendees": ["client@external.example"],
              "updatedAt": "2026-12-10T12:00:00Z"
            }
            """#
            return (200, Data(payload.utf8))
        }

        let updated = try await ProjectContextEngineClient.setMeetingVisibility(
            origin: origin,
            bearerToken: "tok",
            projectId: "proj-1",
            meetingId: upperMeetingID,
            visibilityMode: .privateOverride,
            calendarSignal: CalendarSignalPayload(
                invitedEmails: ["client@external.example", "team@internal.example"],
                confirmedAttendees: ["client@external.example"]
            ),
            session: session
        )
        let fetched = try await ProjectContextEngineClient.getMeetingVisibility(
            origin: origin,
            bearerToken: "tok",
            projectId: "proj-1",
            meetingId: upperMeetingID,
            session: session
        )

        #expect(capturedPaths == [
            "/account/v1/context/projects/proj-1/meetings/\(lowerMeetingID)/visibility",
            "/account/v1/context/projects/proj-1/meetings/\(lowerMeetingID)/visibility",
        ])
        #expect(capturedPutBody?["visibilityMode"] as? String == "private_override")
        let signal = capturedPutBody?["calendarSignal"] as? [String: Any]
        #expect((signal?["invitedEmails"] as? [String]) == ["client@external.example", "team@internal.example"])
        #expect((signal?["confirmedAttendees"] as? [String]) == ["client@external.example"])
        #expect(updated.meetingId == lowerMeetingID)
        #expect(updated.visibilityMode == .privateOverride)
        #expect(updated.audienceNature == .external)
        #expect(fetched.visibilityMode == .privateOverride)

        // Local Calendar audience signal classification.
        let internalSignal = CalendarSignalPayload(invitedEmails: ["a@corp.example", "b@corp.example"])
        #expect(internalSignal.classifyAudience(internalDomains: ["corp.example"], activeMemberEmails: []) == .internal)
        let externalSignal = CalendarSignalPayload(invitedEmails: ["a@corp.example", "guest@partner.example"])
        #expect(externalSignal.classifyAudience(internalDomains: ["corp.example"], activeMemberEmails: []) == .external)
        #expect(CalendarSignalPayload().classifyAudience(internalDomains: ["corp.example"], activeMemberEmails: []) == .unknown)
    }

    // MARK: - Phase 4: Epistemic separation, roles, historical scope & last-admin guard

    @Test func epistemicSeparationRejectsInterviewMarkedAsImplementedOrAccepted() async throws {
        let interview = EpistemicArtifactKind.stakeholderInterview
        #expect(interview.isValid(claimStatus: .observedNeed) == true)
        #expect(interview.isValid(claimStatus: .hypothesis) == true)
        #expect(interview.isValid(claimStatus: .proposed) == true)
        #expect(interview.isValid(claimStatus: .superseded) == true)
        #expect(interview.isValid(claimStatus: .accepted) == false)
        #expect(interview.isValid(claimStatus: .prOpen) == false)
        #expect(interview.isValid(claimStatus: .implementedVerified) == false)

        let session = makeFixtureSession()
        await #expect(throws: ProjectContextClientError.self) {
            _ = try await ProjectContextEngineClient.createContextItem(
                origin: origin,
                bearerToken: "tok",
                projectId: "proj-1",
                request: CreateEpistemicContextItemRequest(
                    artifactKind: .stakeholderInterview,
                    claimStatus: .implementedVerified,
                    title: "Stakeholder wants feature X",
                    sourceType: "meeting",
                    sourceId: "m1",
                    excerptQuote: "We really need X"
                ),
                session: session
            )
        }

        let json = #"""
        {
          "ok": true,
          "projectId": "proj-1",
          "ownerUserId": "owner-1",
          "role": "member",
          "historicalScope": "from_join",
          "implementationVerified": false,
          "technical_evidence": [],
          "technical_decisions": [
            {
              "id": "dec-1",
              "ownerUserId": "owner-1",
              "projectId": "proj-1",
              "artifactKind": "technical_decision",
              "claimStatus": "accepted",
              "title": "Use SQLite WAL",
              "bodyMd": "",
              "supersedesItemId": null,
              "addressesItemId": "int-1",
              "sourceType": "meeting",
              "sourceId": "m-1",
              "sourceRef": "",
              "repoFullName": "",
              "excerptQuote": "Agreed on WAL mode",
              "untrustedEvidence": false,
              "authorUserId": "owner-1",
              "occurredAt": "2026-12-10T10:00:00Z",
              "visibility": "project_shared",
              "revokedAt": null,
              "revision": 1,
              "createdAt": "2026-12-10T10:00:00Z",
              "updatedAt": "2026-12-10T10:00:00Z"
            }
          ],
          "stakeholder_interviews": [
            {
              "id": "int-1",
              "ownerUserId": "owner-1",
              "projectId": "proj-1",
              "artifactKind": "stakeholder_interview",
              "claimStatus": "observed_need",
              "title": "Faster offline sync",
              "bodyMd": "",
              "supersedesItemId": null,
              "addressesItemId": null,
              "sourceType": "meeting",
              "sourceId": "m-0",
              "sourceRef": "",
              "repoFullName": "",
              "excerptQuote": "Sync takes too long on trains",
              "untrustedEvidence": true,
              "authorUserId": "owner-1",
              "occurredAt": "2026-12-09T10:00:00Z",
              "visibility": "project_shared",
              "revokedAt": null,
              "revision": 1,
              "createdAt": "2026-12-09T10:00:00Z",
              "updatedAt": "2026-12-09T10:00:00Z",
              "isImplementationVerified": false,
              "isClosedDecision": false
            }
          ],
          "items": []
        }
        """#
        let decoded = try JSONDecoder().decode(ProjectContextItemsResponse.self, from: Data(json.utf8))
        #expect(decoded.implementationVerified == false)
        #expect(decoded.technicalEvidence.isEmpty)
        #expect(decoded.technicalDecisions.count == 1)
        #expect(decoded.stakeholderInterviews.count == 1)
        #expect(decoded.stakeholderInterviews.first?.isImplementationVerified == false)
        #expect(decoded.stakeholderInterviews.first?.isClosedDecision == false)
    }

    @Test func rolesHistoricalScopesAndLastAdminLeaveGuardWorkAsSpecified() {
        #expect(SharedProjectRole.owner.canManageMembers == true)
        #expect(SharedProjectRole.admin.canManageMembers == true)
        #expect(SharedProjectRole.member.canManageMembers == false)
        #expect(SharedProjectRole.member.canWriteContext == true)
        #expect(SharedProjectRole.guest.canWriteContext == false)
        #expect(SharedProjectRole.guest.canPublish == false)
        #expect(SharedProjectRole.guest.canExport == false)
        #expect(SharedProjectRole.assignableRoles == [.admin, .member, .guest])

        let soleAdminMembers = [
            SharedProjectMembership(
                memberUserId: "u-owner",
                memberEmail: "owner@example.invalid",
                role: .owner,
                status: .active,
                historicalScope: .fullProject,
                historyCutoffAt: nil,
                explicitItemIds: [],
                revision: 1,
                updatedAt: "2026-12-10T10:00:00Z",
                revokedAt: nil
            ),
            SharedProjectMembership(
                memberUserId: "u-member",
                memberEmail: "member@example.invalid",
                role: .member,
                status: .active,
                historicalScope: .fromJoin,
                historyCutoffAt: "2026-12-10T10:00:00Z",
                explicitItemIds: [],
                revision: 1,
                updatedAt: "2026-12-10T10:00:00Z",
                revokedAt: nil
            ),
        ]
        #expect(SharedProjectUICopy.isLastAdminBlockingLeave(currentUserId: "u-owner", memberships: soleAdminMembers) == true)
        #expect(SharedProjectUICopy.isLastAdminBlockingLeave(currentUserId: "u-member", memberships: soleAdminMembers) == false)

        var withCoAdmin = soleAdminMembers
        withCoAdmin[1].role = .admin
        #expect(SharedProjectUICopy.isLastAdminBlockingLeave(currentUserId: "u-owner", memberships: withCoAdmin) == false)
    }

    @Test func invitationAutoShareAndGitHubEvidenceHTTPRoundTrips() async throws {
        let session = makeFixtureSession()
        var seenRoutes: [String] = []

        SharedProjectsFixtureHTTP.handler = { req in
            let path = req.url?.path ?? ""
            seenRoutes.append("\(req.httpMethod ?? "GET") \(path)")
            switch path {
            case "/account/v1/context/projects/proj-1/invitations":
                let body = try readJSONBody(req)
                #expect(body["historicalScope"] as? String == "explicit_subset")
                #expect((body["explicitItemIds"] as? [String]) == ["item-a"])
                return (201, Data(#"""
                {"ok":true,"invitationId":"inv-1","token":"tok-inv","ownerUserId":"u1","projectId":"proj-1","targetEmail":"colleague@example.invalid","role":"admin","historicalScope":"explicit_subset","historyCutoffAt":null,"explicitItemIds":["item-a"],"requiresApproval":false,"expiresAt":1800000000000}
                """#.utf8))
            case "/account/v1/context/projects/proj-1/auto-share":
                return (200, Data(#"""
                {"ok":true,"projectId":"proj-1","ownerUserId":"u1","userId":"u1","autoShareProjectMeetings":true,"internalDomains":["acme.example"],"updatedAt":"2026-12-10T10:00:00Z"}
                """#.utf8))
            case "/account/v1/context/projects/proj-1/adapters/github/bindings/bind-1/share-evidence":
                return (201, Data(#"""
                {"ok":true,"bindingId":"bind-1","projectId":"proj-1","repoFullName":"acme/repo","sourceRef":"PR #12","item":{"id":"ev-12","ownerUserId":"u1","projectId":"proj-1","artifactKind":"technical_evidence","claimStatus":"implemented_verified","title":"PR #12 merged","bodyMd":"","supersedesItemId":null,"addressesItemId":null,"sourceType":"github","sourceId":"pr-12","sourceRef":"PR #12","repoFullName":"acme/repo","excerptQuote":"Merged fix","untrustedEvidence":true,"authorUserId":"u1","occurredAt":"2026-12-10T10:00:00Z","visibility":"project_shared","revokedAt":null,"revision":1,"createdAt":"2026-12-10T10:00:00Z","updatedAt":"2026-12-10T10:00:00Z"}}
                """#.utf8))
            default:
                return (404, Data(#"{"error":"not_found"}"#.utf8))
            }
        }

        let inv = try await ProjectContextEngineClient.createInvitation(
            origin: origin,
            bearerToken: "tok",
            projectId: "proj-1",
            request: SharedProjectInvitationRequest(
                targetEmail: "colleague@example.invalid",
                role: .admin,
                historicalScope: .explicitSubset,
                explicitItemIds: ["item-a"]
            ),
            session: session
        )
        #expect(inv.role == .admin)
        #expect(inv.historicalScope == .explicitSubset)
        #expect(inv.explicitItemIds == ["item-a"])

        let autoShare = try await ProjectContextEngineClient.setAutoShare(
            origin: origin,
            bearerToken: "tok",
            projectId: "proj-1",
            autoShareProjectMeetings: true,
            internalDomains: ["acme.example"],
            session: session
        )
        #expect(autoShare.autoShareProjectMeetings == true)
        #expect(autoShare.internalDomains == ["acme.example"])

        let evidence = try await ProjectContextEngineClient.shareGitHubEvidence(
            origin: origin,
            bearerToken: "tok",
            projectId: "proj-1",
            bindingId: "bind-1",
            request: ShareGitHubEvidenceRequest(sourceRef: "PR #12", title: "PR #12 merged", excerptQuote: "Merged fix"),
            session: session
        )
        #expect(evidence.item.artifactKind == .technicalEvidence)
        #expect(evidence.item.claimStatus == .implementedVerified)
        #expect(seenRoutes.count == 3)
    }
}
