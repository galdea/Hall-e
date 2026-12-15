import AppKit
import Observation

struct AccountCredentials: Codable, Equatable {
    var userId: String
    var token: String
    var expiresAt: Double  // Unix milliseconds
    var email: String? = nil
}

struct AccountConnection: Codable, Equatable {
    var origin: URL
    var credentials: AccountCredentials
    var expired: Bool { Date().timeIntervalSince1970 * 1000 >= credentials.expiresAt }
}

private struct AccountVault: Codable {
    var active: AccountConnection?
    var revocations: [AccountConnection] = []
}

@Observable @MainActor
final class AccountAgendaModel {
    static let shared = makeShared()
    fileprivate static let vaultKey = "private-agenda-sessions-v1"
    private static let optInKey = "private-agenda-initialized-v1"
    private static let originKey = "private-agenda-origin-v1"

    static func makeShared(environment: [String: String] = ProcessInfo.processInfo.environment) -> AccountAgendaModel {
        #if DEBUG
        if environment["HALLE_DEBUG_FIXTURES"] == "1" {
            // One fixed, wiped suite: never the real preferences, and no new plist per launch.
            let suite = "cl.gabriel.hall-e.debug-fixtures"
            let prefs = UserDefaults(suiteName: suite) ?? UserDefaults()
            prefs.removePersistentDomain(forName: suite)
            var inMemoryVault: String?
            let service = DebugAccountService.fixture(environment)
            return AccountAgendaModel(
                preferences: prefs,
                loadVault: { inMemoryVault },
                saveVault: { inMemoryVault = $0 },
                transport: service?.session ?? AccountAPI.session,
                packagedOrigin: service?.origin,
                protectScheduling: service != nil,
                directory: AliasStore.shared,
                receipts: Self.receiptStore,
                transcriptLibrary: service != nil && DebugFixtures.accountFlow ? AccountTranscriptLibrary(root: AppPaths.recordingsDir, database: { .shared }, transcriptsRoot: AppPaths.transcriptsDir) : nil
            )
        }
        #endif
        return AccountAgendaModel(webAuth: AccountWebAuthentication(),
                                  protectScheduling: true, directory: AliasStore.shared, receipts: Self.receiptStore,
                                  transcriptLibrary: AccountTranscriptLibrary(
                                    root: AppPaths.recordingsDir,
                                    database: { .shared },
                                    transcriptsRoot: AppPaths.transcriptsDir,
                                    vaultTranscriptsRoot: { TranscriptMarkdownMaterializer.connectedVaultTranscriptsRoot() }
                                  ),
                                  localEvents: { AppState.shared.agenda })
    }

    /// Reconciliation receipts live beside the account cache, not inside its partition, so signing
    /// out cannot erase the only record of what the first synchronisation adopted.
    static var receiptStore: ProjectSyncReceiptStore {
        .init(root: AppPaths.appSupport.appendingPathComponent("ProjectSyncReceipts", isDirectory: true))
    }

    private let protectScheduling: Bool
    // A fixture has scheduling enabled only when its owner API uses a validated, pinned loopback service.
    var permitsAutomaticRefresh: Bool { !DebugFixtures.isActive || (DebugFixtures.accountFlow && protectScheduling) }
    @ObservationIgnored private var nextAutomaticAttempt = Date.distantPast
    @ObservationIgnored private var retryDelay: TimeInterval = 20
    @ObservationIgnored private var lastMaintenance = Date.distantPast
    @ObservationIgnored private var agendaNeedsMaintenance = false
    private let preferences: UserDefaults
    private let cacheRoot: () -> URL
    private let photoCacheDirectory: () -> URL
    private let projectsDirectory: () -> URL
    private let loadVault: () async throws -> String?
    private let saveVault: (String) async throws -> Void
    private let transport: URLSession
    private let openURL: (URL) -> Bool
    /// `nil` in tests and in the debug-fixture model, which fall back to opening
    /// the system browser and typing the code — no `ASWebAuthenticationSession`
    /// is ever started off a real user's click.
    private let webAuth: AccountWebAuthenticating?
    private let stagingOrigin: URL?
    private let packagedAccountOrigin: URL?
    static let localLibraryDestinationKey = "localLibrary.requestedAccountEmail"
    /// The Mac project directory. `nil` — the default — turns project synchronisation off
    /// entirely, so a model built for anything else never reads or writes `aliases.json`.
    let directory: AliasStore?
    let receipts: ProjectSyncReceiptStore?
    let transcriptLibrary: AccountTranscriptLibrary?
    let localEvents: () -> [UnifiedEvent]

    init(preferences: UserDefaults = .standard,
         cacheRoot: @escaping () -> URL = { AppPaths.appSupport.appendingPathComponent("PrivateAgenda", isDirectory: true) },
         photoCacheDirectory: @escaping () -> URL = { AppPaths.accountPhotoCacheDir },
         projectsDirectory: @escaping () -> URL = { ProjectContextEngineClient.localProjectsDirectory },
         loadVault: @escaping () async throws -> String? = { try await KeychainStore.getAsync(account: AccountAgendaModel.vaultKey) },
         saveVault: @escaping (String) async throws -> Void = { try await KeychainStore.setAsync($0, account: AccountAgendaModel.vaultKey) },
         transport: URLSession = AccountAPI.session,
         openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         webAuth: AccountWebAuthenticating? = nil,
         packagedOrigin: String? = Bundle.main.object(forInfoDictionaryKey: "HallEAccountOrigin") as? String,
         protectScheduling: Bool = false,
         directory: AliasStore? = nil,
         receipts: ProjectSyncReceiptStore? = nil,
         transcriptLibrary: AccountTranscriptLibrary? = nil,
         localEvents: @escaping () -> [UnifiedEvent] = { [] }) {
        self.protectScheduling = protectScheduling
        self.preferences = preferences
        self.cacheRoot = cacheRoot
        self.photoCacheDirectory = photoCacheDirectory
        self.projectsDirectory = projectsDirectory
        self.localSharedProjectsPreview = preferences.bool(forKey: AppPreferences.localSharedProjectsPreviewKey)
        self.loadVault = loadVault
        self.saveVault = saveVault
        self.transport = transport
        self.openURL = openURL
        self.webAuth = webAuth
        self.directory = directory
        self.receipts = receipts
        self.transcriptLibrary = transcriptLibrary
        self.localEvents = localEvents
        self.stagingOrigin = AppPaths.isStaging ? (try? AccountAPI.origin(packagedOrigin ?? "")) : nil
        self.packagedAccountOrigin = try? AccountAPI.origin(packagedOrigin ?? "")
        // Existing accounts retain their previously verified service. Fresh installations use the bundled origin.
        let prior = preferences.bool(forKey: Self.optInKey) ? preferences.string(forKey: Self.originKey) : nil
        let preferredOrigin = prior ?? packagedOrigin ?? ""
        self.endpoint = (try? AccountAPI.origin(preferredOrigin))?.absoluteString ?? ""
        if let destination = preferences.string(forKey: Self.localLibraryDestinationKey) {
            self.endpoint = AppPaths.isStaging ? "" : (packagedAccountOrigin?.absoluteString ?? "")
            self.email = destination
        }
    }

    func api(_ origin: URL) -> AccountAPI { AccountAPI(origin: origin, session: transport) }

    /// An owner can reserve a pre-account Mac library before installing the account edition.
    /// Authentication comes from the verified session. The local instruction alone grants no access.
    var allowsLocalLibraryAdoption: Bool {
        guard partition != nil, let account else { return false }
        return Self.allowsLocalLibraryDestination(preferences.string(forKey: Self.localLibraryDestinationKey),
            verifiedEmail: account.credentials.email ?? (cacheReady ? cache.ownerEmail : nil),
            serviceMatches: !AppPaths.isStaging && packagedAccountOrigin == account.origin)
    }

    static func allowsLocalLibraryDestination(_ requested: String?, verifiedEmail: String?, serviceMatches: Bool) -> Bool {
        guard let requested else { return true }
        let expected = requested.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return serviceMatches && !expected.isEmpty && verifiedEmail?.lowercased() == expected
    }

    var usesStagingMailbox: Bool {
        guard let stagingOrigin else { return false }
        return (try? AccountAPI.origin(endpoint)) == stagingOrigin
    }

    var endpoint = ""
    var email = ""
    var code = ""
    private(set) var challenge: String?
    private(set) var busy = false
    var confirmationCode = ""
    private var browserToken: String?
    var waitingForBrowser: Bool { browserToken != nil }
    /// Which picker the pending attempt opened, so the status line and the
    /// typed-code fallback name the right provider.
    private(set) var browserProvider: AccountSignInProvider?
    /// True while `ASWebAuthenticationSession` has the attempt and may still
    /// return a callback. The typed-code field stays reachable throughout —
    /// this only decides whether the view says "termina en el navegador".
    private(set) var browserSessionOpen = false
    private(set) var message = ""
    /// What the Projects area says about project synchronisation; separate from `message` so a
    /// project failure never overwrites the agenda's own status line.
    @ObservationIgnored var archiveRetryAt = Date.distantPast
    @ObservationIgnored private var nextArchiveFeaturesAt = Date.distantPast
    /// Throttles the extra `auth/session` reads that let a Mac left running for weeks pick up a
    /// session the service slid forward. A coordinator that never slides it costs one read a day.
    @ObservationIgnored var nextSessionRenewalAt = Date.distantPast
    /// How close to its end a session has to be before it is worth asking for an extension. Matches
    /// the window the service renews in; asking earlier only means answers that change nothing.
    private static let sessionRenewalWindow: TimeInterval = 15 * 24 * 60 * 60
    var archiveLastError: String?
    var projectMessage = ""
    /// Bumped whenever synchronisation writes `aliases.json` behind the user's back. The Projects
    /// area watches it and reloads, so an adopted or incoming project appears without a relaunch.
    var directoryRevision = 0
    private(set) var cache = AccountCalendarCache()
    var transcriptRemovals: [AccountTranscriptRemoval] = []
    /// Photos chosen but not yet accepted by the service (ADR 0012 P1). Held
    /// here rather than read from the outbox in a view's body: every meeting
    /// row renders it.
    /// Written only by `reloadPendingPhotos()` in `AccountMeetingPhotos.swift`,
    /// which is the outbox's single reader; nothing else assigns to it.
    var pendingPhotos: [PendingMeetingPhoto] = []
    /// Photo ids currently being uploaded, and whether a drain is running. The
    /// agenda draws a strip per meeting and each asks for a drain, so without
    /// these one photo would go out once per visible meeting.
    @ObservationIgnored var photoUploadsInFlight: Set<String> = []
    @ObservationIgnored var drainingPhotos = false
    /// Photo ids the service has accepted but that `GET meetings` has not
    /// listed yet, per meeting. An accepted photo leaves the outbox at once and
    /// only reaches the cache at the next synchronisation; without this the
    /// 50-per-meeting count would see neither, and a drop of sixty files would
    /// be stopped by the service rather than by the app. The ids are the client
    /// UUIDs the service stores as `photo_id`, so counting the union of these,
    /// the queue and the cache cannot count one photo twice.
    @ObservationIgnored var acceptedPhotoIds: [String: Set<String>] = [:]
    var nextGoogleHoldCheck = Date.distantPast
    private(set) var cacheReady = false
    private var initialized = false
    private var vault = AccountVault()
    private var challengeOrigin: URL?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// User actions parked behind the running operation. Read-only; lets tests wait for a queued run
    /// without sleeping.
    var queuedRunCount: Int { waiters.count }
    var account: AccountConnection? { vault.active }
    var canEdit: Bool { account != nil && cacheReady }
    /// Capabilities from `GET auth/session`, fetched once per connection. An answer that names none
    /// means none; a read that failed leaves the last known ones standing until the next one works.
    private(set) var features = AccountFeatures()
    /// Local beta preview toggle (`UserDefaults`, OFF by default). Effective shared-projects UI flag
    /// is `features.sharedProjects || localSharedProjectsPreview`.
    var localSharedProjectsPreview: Bool = false {
        didSet {
            preferences.set(localSharedProjectsPreview, forKey: AppPreferences.localSharedProjectsPreviewKey)
        }
    }
    var sharedProjectsUIEnabled: Bool {
        SharedProjectsFeatureGate.isUIEnabled(
            serverEnabled: features.sharedProjects,
            localPreviewEnabled: localSharedProjectsPreview
        )
    }
    var contextTransportSession: URLSession { transport }
    /// Shares the meetings of the projects whose owner turned that on (ADR 0012 revision 4).
    @ObservationIgnored private(set) lazy var meetingSharing = ProjectMeetingSharing(services: .live(self))
    var ownerLabel: String {
        account?.credentials.email ?? cache.ownerEmail ?? PublicUICopy.text("Imba Context account", "Cuenta de Imba Context")
    }
    private var featuresFor: AccountConnection?
    /// On-demand transcript text per recording, keyed by `transcriptKey`.
    private(set) var transcriptStates: [String: AccountTranscriptState] = [:]
    private func file(_ connection: AccountConnection) -> URL {
        AccountCalendarCache.file(in: cacheRoot(), origin: connection.origin, userId: connection.credentials.userId)
    }
    /// Where per-account caches live. Exposed so the share-link store, which is
    /// a sibling file rather than a directory, can be built from outside.
    func shareLinkRoot() -> URL { cacheRoot() }

    func sharedProjectCacheStore() throws -> SharedProjectLocalCacheStore {
        guard let account else { throw AccountAgendaError.session }
        return SharedProjectLocalCacheStore(root: cacheRoot(), origin: account.origin, userId: account.credentials.userId)
    }

    private var sharedProjectCacheGenerations: [String: Int] = [:]

    func sharedProjectCacheGeneration(_ projectId: String) -> Int {
        sharedProjectCacheGenerations[projectId.lowercased(), default: 0]
    }

    /// Remember only server-confirmed shared ownership, in this account's partition.
    func rememberSharedProject(projectId: String, projectName: String?, ownerUserId: String,
                               expected account: AccountConnection, generation: Int) throws {
        guard generation == sharedProjectCacheGeneration(projectId) else { throw AccountAgendaError.session }
        guard self.account?.origin == account.origin, self.account?.credentials.userId == account.credentials.userId,
              self.account?.credentials.token == account.credentials.token else { throw AccountAgendaError.session }
        let projectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = ownerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !projectId.isEmpty, !owner.isEmpty, owner != account.credentials.userId else { return }
        let store = try sharedProjectCacheStore()
        var entry = store.entry(for: projectId) ?? SharedProjectLocalCacheEntry(projectId: projectId)
        entry.ownerUserId = owner
        if let projectName { entry.projectName = projectName }
        entry.updatedAt = .now
        try store.upsert(entry)
    }

    private var sharedProjectChecks: [String: Int] = [:]

    func isRevalidatingSharedProject(_ projectId: String) -> Bool {
        sharedProjectChecks[projectId.lowercased(), default: 0] > 0
    }

    /// Every known third-party project is checked before its current cached access is trusted.
    /// A transient failure for one project must leave other projects eligible for retirement.
    func reconcileSharedProjects(for account: AccountConnection) async throws {
        let store = SharedProjectLocalCacheStore(root: cacheRoot(), origin: account.origin,
                                                 userId: account.credentials.userId)
        let projects = store.loadAll().values.compactMap { entry -> (String, String)? in
            guard let owner = entry.ownerUserId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !owner.isEmpty, owner != account.credentials.userId else { return nil }
            return (entry.projectId, owner)
        }.sorted { $0.0 < $1.0 }
        let checking = projects.map { $0.0.lowercased() }
        for project in checking { sharedProjectChecks[project, default: 0] += 1 }
        defer {
            for project in checking {
                if sharedProjectChecks[project] == 1 { sharedProjectChecks.removeValue(forKey: project) }
                else { sharedProjectChecks[project, default: 0] -= 1 }
            }
        }
        func requireSession() throws {
            try Task.checkCancellation()
            guard self.account?.origin == account.origin, self.account?.credentials.userId == account.credentials.userId,
                  self.account?.credentials.token == account.credentials.token else { throw AccountAgendaError.session }
        }
        var firstError: Error?
        for (project, owner) in projects {
            try requireSession()
            let generation = sharedProjectCacheGeneration(project)
            do {
                let response = try await ProjectContextEngineClient.pullOutbox(
                    origin: account.origin, bearerToken: account.credentials.token, scopeId: project,
                    ownerUserId: owner, currentUserId: account.credentials.userId, session: transport,
                    onMembershipRevoked: sharedProjectRevocationHandler)
                try requireSession()
                guard generation == sharedProjectCacheGeneration(project),
                      response.scopeId.caseInsensitiveCompare(project) == .orderedSame,
                      !response.ownerUserId.isEmpty, response.ownerUserId != account.credentials.userId,
                      let version = response.cacheGrantVersion, !version.isEmpty,
                      store.entry(for: project)?.cacheGrantVersion != version else { continue }
                let name = store.entry(for: project)?.projectName
                _ = purgeSharedProjectCaches(projectId: project)
                var verified = SharedProjectLocalCacheEntry(projectId: project, projectName: name,
                                                            ownerUserId: response.ownerUserId)
                verified.cacheGrantVersion = version
                try store.upsert(verified)
            } catch ProjectContextClientError.membershipRevoked(_, let purged) where purged {
                continue
            } catch {
                try requireSession()
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    func sharedProjectAccountID(for project: Project) -> String {
        if let paired = projectSyncState.pair(forSlug: project.id)?.accountId {
            return paired
        }
        if let account {
            return AccountProject.accountID(for: project, map: projectSyncState.pairs, account: account)
        }
        return project.id
    }

    /// Purges third-party caches, `/s/*` share links, and materialized `Projects/` folders
    /// for a revoked shared project while keeping personal `Recordings/` untouched.
    @discardableResult
    func purgeSharedProjectCaches(
        projectId: String,
        revokedShareTokens: [String] = [],
        projectNameHint: String? = nil,
        additionalRecordings: [(meetingId: String, recordingId: String)] = []
    ) -> SharedProjectPurgeResult? {
        guard let account else { return nil }
        let key = projectId.lowercased()
        sharedProjectCacheGenerations[key, default: 0] += 1
        if self === AccountAgendaModel.shared {
            SharedWithMeLibrary.shared.invalidate(projectId: projectId, accountKey: SharedProjectPanelIdentity.sessionKey(account))
        }
        var nextCache = cache
        let result = SharedProjectCachePurger.purge(
            projectId: projectId,
            revokedShareTokens: revokedShareTokens,
            projectNameHint: projectNameHint,
            additionalRecordings: additionalRecordings,
            cacheRoot: cacheRoot(),
            photoCacheRoot: photoCacheRoot(),
            projectsDirectory: projectsDirectory(),
            recordingsDirectory: transcriptLibrary?.root,
            origin: account.origin,
            userId: account.credentials.userId,
            calendarCache: &nextCache
        )
        if cacheReady {
            try? update(nextCache)
        } else {
            cache = nextCache
        }
        // Drop in-memory transcript cache states for meetings whose cached files were purged.
        let purgedMeetings = Set(result.purgedMeetingIDs)
        transcriptStates = transcriptStates.filter { entry in
            guard let meetingPrefix = entry.key.split(separator: "/").first.map(String.init) else { return true }
            return !purgedMeetings.contains(meetingPrefix)
        }
        NotificationCenter.default.post(name: .halleSharedProjectCachesPurged, object: projectId)
        return result
    }

    var sharedProjectRevocationHandler: MembershipRevocationHandler {
        let origin = account?.origin
        let userId = account?.credentials.userId
        let token = account?.credentials.token
        return { [weak self] projectId, revokedShareTokens in
            guard let self, let origin, let userId, let token else { return }
            await self.handleRevocationOnMain(projectId: projectId, revokedShareTokens: revokedShareTokens,
                                              origin: origin, userId: userId, token: token)
        }
    }

    private func handleRevocationOnMain(projectId: String, revokedShareTokens: [String],
                                        origin: URL, userId: String, token: String) {
        guard account?.origin == origin, account?.credentials.userId == userId,
              account?.credentials.token == token else { return }
        _ = purgeSharedProjectCaches(projectId: projectId, revokedShareTokens: revokedShareTokens)
    }

    /// Fetched photos are re-fetchable, so by default they live in Caches,
    /// where the system may reclaim them. Injected like `cacheRoot`, so a test
    /// model never touches the real `~/Library/Caches`.
    func photoCacheRoot() -> URL { photoCacheDirectory() }

    private func transcripts(_ connection: AccountConnection) -> AccountTranscriptCache {
        AccountTranscriptCache(root: cacheRoot(), origin: connection.origin, userId: connection.credentials.userId)
    }
    private static func transcriptKey(_ meetingId: String, _ recordingId: String) -> String {
        meetingId.lowercased() + "/" + recordingId.lowercased()
    }

    func run(background: Bool = false, _ operation: () async throws -> Void) async {
        if busy {
            if background { return }
            await withCheckedContinuation { waiters.append($0) }
            if Task.isCancelled {
                releaseRunSlot()
                return
            }
        } else {
            busy = true
        }
        defer { releaseRunSlot() }
        do {
            try await initialize()
            try await operation()
        } catch is CancellationError {
            return
        } catch {
            message = error.localizedDescription
        }
    }

    private func releaseRunSlot() {
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        } else {
            busy = false
        }
    }

    private func selectEarlierProjects() {
        directory?.selectEarlierOwner(partition, expires: Date(timeIntervalSince1970: (account?.credentials.expiresAt ?? 0) / 1_000))
        directoryRevision += 1
    }

    private func initialize() async throws {
        guard !initialized else { return }
        if preferences.bool(forKey: Self.optInKey),
           let stored = try await loadVault() {
            vault = try JSONDecoder().decode(AccountVault.self, from: Data(stored.utf8))
        }
        initialized = true
        selectEarlierProjects()
        if protectScheduling {
            AppState.shared.refreshRecordings()
            _ = TranscriptMarkdownMaterializer.materializeMissingCompletedSessions()
        }
        if let account {
            endpoint = account.origin.absoluteString
            preferences.set(endpoint, forKey: Self.originKey)
            if account.expired {
                try await clearActive(queueRevocation: false)
            } else {
                try openCache(account)
                if protectScheduling && !DebugFixtures.isActive { Task { await VaultIndex.shared.reindex() } }
                if protectScheduling && !DebugFixtures.isActive { Task { await RecordingCoordinator.resumeQueuedJobsWhenIdle() } }
                if protectScheduling && !DebugFixtures.isActive && !RecordingCoordinator.isRunningUnitTests {
                    RecordingCoordinator.scheduleAutomaticImbaBrainBackfillIfNeeded()
                }
            }
        }
    }

    private func store(_ next: AccountVault) async throws {
        let encoded = String(decoding: try JSONEncoder().encode(next), as: UTF8.self)
        try await saveVault(encoded)
        preferences.set(true, forKey: Self.optInKey)
        let oldOwner = partition
        // A different session — including none — restarts every retry clock. A session the service
        // slid forward is the same connection with a later expiry, so its clocks keep running.
        func identity(_ connection: AccountConnection?) -> [String]? {
            connection.map { [$0.origin.absoluteString, $0.credentials.userId, $0.credentials.token] }
        }
        if identity(vault.active) != identity(next.active) {
            nextAutomaticAttempt = .distantPast
            archiveRetryAt = .distantPast
            nextArchiveFeaturesAt = .distantPast
            nextSessionRenewalAt = .distantPast
            retryDelay = 20
            lastMaintenance = .distantPast
            agendaNeedsMaintenance = false
        }
        vault = next
        if oldOwner != partition || account != nil { selectEarlierProjects() }
        if protectScheduling, oldOwner != partition {
            VaultAccess.stopAccessingVault()
            AppState.shared.refreshRecordings()
            guard !DebugFixtures.isActive else { return }
            if partition == nil { Task { await SyncCoordinator.shared.rebuildAfterSourceChange() } }
            else {
                Task { await SyncCoordinator.shared.syncAll() }
                Task { await VaultIndex.shared.reindex() }
                Task { await RecordingCoordinator.resumeQueuedJobsWhenIdle() }
                if !RecordingCoordinator.isRunningUnitTests {
                    RecordingCoordinator.scheduleAutomaticImbaBrainBackfillIfNeeded()
                }
            }
        }
    }

    private func openCache(_ connection: AccountConnection) throws {
        cacheReady = false
        cache = try AccountCalendarCache.load(from: file(connection))
        cacheReady = true
    }

    func update(_ next: AccountCalendarCache) throws {
        guard let account, cacheReady else { throw AccountAgendaError.session }
        try next.save(to: file(account))
        cache = next
    }

    /// The account partition the project map, the transcript cache and the receipts all key on.
    var partition: String? {
        account.flatMap { $0.expired ? nil : AccountCalendarCache.partition($0.origin, $0.credentials.userId) }
    }

    func resetChallenge() {
        challenge = nil
        challengeOrigin = nil
        code = ""
        browserToken = nil
        browserProvider = nil
        // Cancelling fires the session's completion handler; it is dropped
        // because `browserToken` no longer names the attempt it carries.
        browserSessionOpen = false
        webAuth?.cancel()
        confirmationCode = ""
    }

    private func authContext() throws -> (AccountAPI, String?) {
        let origin = try AccountAPI.origin(endpoint)
        if preferences.string(forKey: Self.localLibraryDestinationKey) != nil {
            guard !AppPaths.isStaging, packagedAccountOrigin == origin else { throw AccountAgendaError.origin }
        }
        guard account == nil || account?.origin == origin else { throw AccountAgendaError.origin }
        preferences.set(origin.absoluteString, forKey: Self.originKey)
        return (api(origin), account?.credentials.token)
    }

    func startEmail() async throws {
        struct Start: Decodable { var challengeId: String }
        let (api, token) = try authContext()
        let result = try await api.json(Start.self, "POST", "auth/email/start", token: token,
                                        body: ["email": email, "link": token != nil])
        // Cleared only once the new challenge exists: asking for another code must not throw away a
        // working one, or drop the code step while the request is in flight.
        resetChallenge()
        challenge = result.challengeId
        challengeOrigin = api.origin
        message = usesStagingMailbox
            ? PublicUICopy.text("Open Imba-Context Staging Code.command on the Mac to get the eight digits for this sign-in.",
                                "Abre Imba-Context Staging Code.command en el Mac para obtener los ocho dígitos de este inicio de sesión.")
            : PublicUICopy.text("Enter the code sent to your email.", "Introduce el código enviado a tu correo.")
    }

    func finishEmail() async throws {
        let (api, token) = try authContext()
        guard let challenge, challengeOrigin == api.origin else { throw AccountAgendaError.origin }
        let credentials = try await api.json(AccountCredentials.self, "POST", "auth/email/verify", token: token,
                                            body: ["challengeId": challenge, "code": code])
        try await connect(credentials, api.origin)
    }

    /// Opens the provider's own account picker. The authorization URL the
    /// service answers with must be that provider's exact endpoint — the
    /// service chooses the query string, never the host or the path.
    ///
    /// `returnTo: "mac"` asks the callback page for the `halle-auth://return`
    /// redirect. When `ASWebAuthenticationSession` is available the callback
    /// finishes the sign-in with no typing; when it is not — tests, the debug
    /// fixture model — the system browser opens and the typed code still works,
    /// which is also the path a cancelled or blocked session falls back to.
    func startBrowserSignIn(_ provider: AccountSignInProvider) async throws {
        struct Start: Decodable { var url: URL; var pollToken: String }
        resetChallenge()
        let (api, token) = try authContext()
        let start = try await api.json(Start.self, "POST", "auth/browser/start", token: token,
                                       body: ["link": token != nil, "provider": provider.rawValue, "returnTo": "mac"])
        guard provider.accepts(start.url) else { throw AccountAgendaError.browser }
        browserToken = start.pollToken
        browserProvider = provider
        challengeOrigin = api.origin
        let attempt = start.pollToken
        let opened = webAuth?.start(url: start.url, callbackScheme: AccountBrowserCallback.scheme) { [weak self] callback in
            self?.browserCallback(callback, attempt: attempt)
        } ?? false
        if opened {
            browserSessionOpen = true
        } else if !openURL(start.url) {
            // Neither a session nor a browser: nothing was shown, so there is
            // no code to ask for and no attempt worth keeping.
            resetChallenge()
            throw AccountAgendaError.browser
        }
        // The view says what is happening; `message` stays for failures, or the
        // same sentence would appear twice under the controls.
        message = ""
    }

    /// The session ended. A callback that carries this attempt's `ref` finishes
    /// the sign-in by itself; anything else — a cancelled window, a blocked
    /// session, a callback for another attempt — keeps the attempt and leaves
    /// the typed code as the way through.
    private func browserCallback(_ callback: URL?, attempt: String) {
        guard browserToken == attempt else { return }
        browserSessionOpen = false
        guard let callback, let code = AccountBrowserCallback.code(from: callback, pollToken: attempt) else {
            // No callback: the window was dismissed, the session was blocked —
            // or the user pressed "no" on the provider's page, which shows a
            // plain page and never redirects. The service knows which, and
            // answers `finish` without a code: 403 `…_denied` when it was
            // refused, 202 while the attempt is still open. Asking once costs
            // one request and spares the user hunting for a code that was
            // never shown.
            Task { await run { try await self.probeBrowserAttempt(attempt) } }
            return
        }
        confirmationCode = code
        Task { await run { try await self.finishGoogle() } }
    }

    /// One `finish` with no confirmation code, to learn whether the attempt was
    /// denied. Anything other than a refusal leaves the attempt — and the typed
    /// code — exactly as they were.
    private func probeBrowserAttempt(_ attempt: String) async throws {
        let (api, token) = try authContext()
        guard api.origin == challengeOrigin, browserToken == attempt else { return }
        do {
            _ = try await api.request("POST", "auth/browser/finish", token: token, body: ["pollToken": attempt])
        } catch AccountAgendaError.response(let status, let code) {
            guard browserToken == attempt else { return }
            // A denied, expired or exhausted attempt is over; there is nothing
            // left to type. Every other answer keeps the attempt alive.
            if [403, 409, 410].contains(status) { resetChallenge() }
            if [403, 409, 410].contains(status) { throw AccountAgendaError.response(status, code) }
        }
    }

    func finishGoogle() async throws {
        let (api, token) = try authContext()
        guard api.origin == challengeOrigin, let browserToken, confirmationCode.range(of: "^[0-9]{8}$", options: .regularExpression) != nil
        else { throw AccountAgendaError.invalidResponse }
        do {
            let (status, data) = try await api.request("POST", "auth/browser/finish", token: token,
                                                      body: ["pollToken": browserToken, "confirmationCode": confirmationCode])
            if status == 202 {
                message = PublicUICopy.text("Finish signing in in your browser, then confirm here.", "Termina el inicio de sesión en el navegador y confirma aquí.")
                return
            }
            guard status == 200 else { throw AccountAgendaError.invalidResponse }
            try await connect(try JSONDecoder().decode(AccountCredentials.self, from: data), api.origin)
        } catch AccountAgendaError.response(let status, let code) {
            // 401 is two different answers: `invalid_confirmation` leaves the
            // attempt alive for another try, while `…_exchange_failed` means
            // the provider's own step failed and this attempt is finished.
            if [403, 409, 410].contains(status) || code.hasSuffix("_exchange_failed") { resetChallenge() }
            throw AccountAgendaError.response(status, code)
        }
    }

    private func connect(_ creds: AccountCredentials, _ origin: URL) async throws {
        guard !creds.userId.isEmpty, !creds.token.isEmpty, creds.expiresAt > Date().timeIntervalSince1970 * 1000,
              account == nil || (account?.origin == origin && account?.credentials.userId == creds.userId)
        else { throw AccountAgendaError.invalidResponse }
        var next = vault
        if let previous = next.active, previous.credentials.token != creds.token {
            next.revocations.append(previous)
        }
        let connection = AccountConnection(origin: origin, credentials: creds)
        next.active = connection
        try await store(next)
        resetChallenge()
        email = ""
        endpoint = origin.absoluteString
        cache = .init()
        transcriptStates = [:]
        try openCache(connection)
        message = ""
        try await synchronize()
    }

    func signOut() async throws {
        try await clearActive(queueRevocation: true)
        await retryRevocations()
        message = vault.revocations.isEmpty ? "" : PublicUICopy.text("Signed out on this Mac. The session in your account is not closed yet; Imba Context will retry.", "Sesión cerrada en este Mac. La sesión en tu cuenta aún no se cierra; Imba Context lo volverá a intentar.")
    }

    /// Signs this Mac out of the active account. The calendar cache file stays on disk so queued
    /// offline edits survive a later sign-in; fetched transcript text is removed because it can be
    /// fetched again and should not outlive the session on this Mac.
    private func clearActive(queueRevocation: Bool) async throws {
        var next = vault
        let old = next.active
        if let old, queueRevocation && !old.expired { next.revocations.append(old) }
        next.active = nil
        try await store(next)
        if let old { purgeLocalCopies(of: old) }
        resetSignedOutState()
    }

    /// Everything this Mac kept for one account that can be fetched again, or
    /// that must not outlive the session. One place, so a store added later is
    /// dropped on sign-out, on a `401`, and on account deletion alike.
    private func purgeLocalCopies(of connection: AccountConnection) {
        transcripts(connection).removeAll()
        // Share URLs are bearer capabilities: anyone holding one can read the
        // transcript, so nothing keeps them on a Mac that is no longer signed
        // in to the account that made them.
        AccountShareLinkStore(root: cacheRoot(), origin: connection.origin,
                              userId: connection.credentials.userId).removeAll()
        AccountPhotoCache(root: photoCacheRoot(), origin: connection.origin,
                          userId: connection.credentials.userId).removeAll()
        AccountPhotoOutbox(root: cacheRoot(), origin: connection.origin,
                           userId: connection.credentials.userId).removeAll()
        SharedProjectLocalCacheStore(root: cacheRoot(), origin: connection.origin,
                                     userId: connection.credentials.userId).removeAll()
        // Other people's projects this account could read: gone with the session.
        SharedWithMeCacheStore(root: cacheRoot(), origin: connection.origin,
                               userId: connection.credentials.userId).removeAll()
        acceptedPhotoIds = [:]
    }

    private func resetSignedOutState() {
        cache = .init()
        cacheReady = false
        nextGoogleHoldCheck = .distantPast
        transcriptRemovals = []
        pendingPhotos = []
        features = .init()
        featuresFor = nil
        transcriptStates = [:]
        resetChallenge()
        email = ""
        projectMessage = ""
        archiveLastError = nil
    }

    /// Permanently deletes the signed-in account on the service (ADR 0007). Only a `202` changes
    /// anything here: then this account's calendar cache, fetched transcripts and stored session are
    /// removed and the Mac returns to the signed-out state. The deleted session is not revoked again.
    /// Recordings and transcripts in the Mac library are untouched.
    func deleteAccount(confirmation: String) async throws {
        guard confirmation.trimmingCharacters(in: .whitespacesAndNewlines) == "DELETE" else {
            throw AccountAgendaError.deletionConfirmation
        }
        guard let account, !account.expired else { throw AccountAgendaError.session }
        let status: Int
        do {
            status = try await api(account.origin).request("POST", "account/delete", token: account.credentials.token,
                                                           body: ["confirmation": "DELETE"]).0
        } catch AccountAgendaError.response(let status, let code) {
            throw AccountAgendaError.deletionFailed(status, code)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is URLError {
            throw AccountAgendaError.deletionFailed(0, "network")
        }
        guard status == 202 else { throw AccountAgendaError.deletionFailed(status, "unexpected_status") }
        try? ProjectCreationInviteStore().remove(scope: AccountCalendarCache.partition(account.origin, account.credentials.userId))
        try? FileManager.default.removeItem(at: file(account))
        purgeLocalCopies(of: account)
        var next = vault
        // Every session of this user is already revoked by the server; queued revocations for it would only fail.
        next.revocations.removeAll { $0.origin == account.origin && $0.credentials.userId == account.credentials.userId }
        if next.active == account { next.active = nil }
        try await store(next)
        resetSignedOutState()
        message = PublicUICopy.text("The account was deleted. Recordings on this Mac were kept.",
                                    "La cuenta se eliminó. Las grabaciones de este Mac se conservaron.")
    }

    private func retryRevocations() async {
        for old in vault.revocations {
            if !old.expired {
                do { _ = try await api(old.origin).request("POST", "auth/logout", token: old.credentials.token, body: [:]) }
                catch AccountAgendaError.response(401, _) { /* already revoked */ }
                catch { continue }
            }
            var next = vault
            next.revocations.removeAll { $0 == old }
            try? await store(next)
        }
    }

    /// What to show for a recording's transcript right now. Inline text wins; otherwise the result of
    /// the last `loadTranscript` call for this recording, or `.idle` before one.
    func transcriptState(meetingId: String, recording: AccountRecording, structured: Bool = false) -> AccountTranscriptState {
        if !structured, let inline = recording.inlineTranscript { return .loaded(inline) }
        return transcriptStates[Self.transcriptKey(meetingId, recording.transcriptCacheID(structured: structured))] ?? .idle
    }

    /// Fetches a recording's transcript when it is not in the agenda: first from this account's
    /// on-disk transcript cache, then from `GET meetings/:id/recordings/:rid/transcript`, which is
    /// then cached. Errors become a `.failed` state for that recording only. A `force` reload skips
    /// an earlier result held in memory (for a retry after an error).
    @discardableResult
    func loadTranscript(meetingId: String, recording: AccountRecording, force: Bool = false, structured: Bool = false) async -> AccountTranscriptState {
        if !structured, let inline = recording.inlineTranscript { return .loaded(inline) }
        let cacheID = recording.transcriptCacheID(structured: structured)
        let key = Self.transcriptKey(meetingId, cacheID)
        let digest = structured ? recording.structuredSHA256 : recording.sha256
        guard let account, !account.expired, cacheReady else {
            return .failed(AccountAgendaError.session.localizedDescription)
        }
        func stillCurrent() -> Bool {
            self.account == account && self.cacheReady && !account.expired && self.cache.meetings.contains { meeting in
                meeting.id == meetingId && !meeting.deleted && meeting.recordings.contains {
                    $0.id == recording.id && $0.transcriptCacheID(structured: structured) == cacheID
                }
            }
        }
        switch transcriptStates[key] {
        case .loading?: return .loading
        case .loaded(let text)? where !force: return .loaded(text)
        default: break
        }
        guard structured ? (recording.source == "mac-archive" && digest != nil) : recording.transcriptIsRemote else {
            let state = AccountTranscriptState.failed(Self.transcriptUnavailable)
            transcriptStates[key] = state
            return state
        }
        guard stillCurrent() else { return .idle }
        let store = transcripts(account)
        if let text = store.load(meetingId: meetingId, recordingId: cacheID),
           digest.map({ MacArchivePayload.digest(Data(text.utf8)) == $0 }) ?? true {
            transcriptStates[key] = .loaded(text)
            return .loaded(text)
        }
        transcriptStates[key] = .loading
        let state: AccountTranscriptState
        do {
            let resource = structured ? "transcript-structure" : "transcript"
            let (_, data) = try await api(account.origin).request(
                "GET", "meetings/\(meetingId)/recordings/\(recording.id)/\(resource)", token: account.credentials.token)
            guard !structured || data.count <= 8 * 1024 * 1024,
                  digest.map({ MacArchivePayload.digest(data) == $0 }) ?? true,
                  let text = String(data: data, encoding: .utf8) else { throw AccountAgendaError.invalidResponse }
            // Sign-out, account switch or a sync that dropped the recording while this was in flight wins.
            guard stillCurrent() else {
                if self.account == account { transcriptStates[key] = nil }
                return .idle
            }
            try? store.save(text, meetingId: meetingId, recordingId: cacheID)
            state = .loaded(text)
        } catch AccountAgendaError.response(404, _) {
            state = .failed(Self.transcriptUnavailable)
        } catch is CancellationError {
            if self.account == account { transcriptStates[key] = nil }
            return .idle
        } catch {
            state = .failed(PublicUICopy.text("The transcript could not be loaded.", "No se pudo cargar la transcripción.")
                            + " " + error.localizedDescription)
        }
        guard stillCurrent() else { return .idle }
        transcriptStates[key] = state
        return state
    }

    private static var transcriptUnavailable: String {
        PublicUICopy.text("This transcript is not available.", "Esta transcripción no está disponible.")
    }

    /// Drops cached transcript text for recordings that left the agenda or now carry their text inline.
    private func evictTranscripts(_ account: AccountConnection, keeping meetings: [AccountMeeting]) {
        var remote: [(meetingId: String, recordingId: String)] = []
        for meeting in meetings where !meeting.deleted {
            for recording in meeting.recordings {
                if recording.transcriptIsRemote { remote.append((meeting.id, recording.transcriptCacheID())) }
                if recording.source == "mac-archive", recording.structuredSHA256 != nil {
                    remote.append((meeting.id, recording.transcriptCacheID(structured: true)))
                }
            }
        }
        transcripts(account).retain(remote)
        let keys = Set(remote.map { Self.transcriptKey($0.meetingId, $0.recordingId) })
        transcriptStates = transcriptStates.filter { keys.contains($0.key) }
        // Photos the service no longer lists — deleted here or on the phone —
        // must not keep their bytes in the cache (ADR 0012 P1).
        let photos = cache.meetings.filter { !$0.deleted }
            .flatMap { meeting in meeting.attachedPhotos.map { (meetingId: meeting.id, photo: $0) } }
        AccountPhotoCache(root: photoCacheRoot(), origin: account.origin,
                          userId: account.credentials.userId).retain(photos)
    }

    /// Reads `features` from `GET auth/session` once per connection, and adopts the `expiresAt` the
    /// service returns when it has slid this session forward. A `401` ends the session like any other
    /// request, and a definite answer without usable features means no optional features. Rate limits,
    /// service errors, unreadable bodies and transport failures leave the capabilities unknown and the
    /// last known ones in place, so one bad minute cannot disable optional features until relaunch.
    /// Returns the connection to carry on with: the same one, or the one with the longer session.
    @discardableResult
    private func refreshFeatures(_ account: AccountConnection, api: AccountAPI) async throws -> AccountConnection {
        struct Session: Decodable {
            var features: AccountFeatures?
            var email: String?
            var userId: String?
            var expiresAt: Double?
        }
        var current = account
        do {
            let session = try await api.json(Session.self, "GET", "auth/session", token: account.credentials.token)
            guard self.account == account, session.userId == nil || session.userId == account.credentials.userId else { throw AccountAgendaError.session }
            if let email = session.email, cacheReady, email != cache.ownerEmail {
                var next = cache
                next.ownerEmail = email
                try update(next)
            }
            if let extended = session.expiresAt { current = await adoptSessionExpiry(extended, of: account) }
            features = session.features ?? .init()
            featuresFor = current
        } catch AccountAgendaError.response(401, let code) {
            throw AccountAgendaError.response(401, code)
        } catch AccountAgendaError.response(let status, _) where status == 429 || status >= 500 {
            // A busy or broken service says nothing about this account: ask again on the next sync.
        } catch AccountAgendaError.response {
            features = .init()
            featuresFor = account
        } catch is DecodingError {
            // An unreadable body is as uninformative as no answer at all.
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Transport failure: unknown, not "none".
        }
        return current
    }

    /// The service slides a long session forward as it nears its end and returns the new expiry from
    /// `GET auth/session`. Adopting it in place is what keeps this Mac signed in: the origin, user and
    /// token are unchanged, so nothing is revoked and no cache is reopened. An earlier or equal expiry
    /// and a failed write both leave the stored session exactly as it was.
    private func adoptSessionExpiry(_ expiresAt: Double, of account: AccountConnection) async -> AccountConnection {
        guard self.account == account, expiresAt > account.credentials.expiresAt else { return account }
        var next = vault
        next.active?.credentials.expiresAt = expiresAt
        guard let extended = next.active else { return account }
        do { try await store(next) } catch { return account }
        return extended
    }

    func completedMacTranscriptDidChange() async {
        guard cache.macTranscriptArchive?.enabled == true else { return }
        agendaNeedsMaintenance = true
        await automaticRefresh(maintenance: true, foreground: true)
    }

    /// Queues a delivery confirmation receipt when immediate `POST .../delivered`
    /// could not finish after cloud transcription, so the next sync confirms
    /// delivery and completes post-sync local audio cleanup.
    func enqueuePendingDelivery(_ key: TranscriptDeliveryKey) {
        guard key.valid, account != nil, cacheReady else { return }
        guard !(cache.pendingDeliveries ?? []).contains(key) else { return }
        var next = cache
        next.pendingDeliveries = (next.pendingDeliveries ?? []) + [key]
        try? update(next)
        agendaNeedsMaintenance = true
    }

    /// Wakes background sync immediately (Mac wake from sleep, network restore,
    /// app activation, or popover open) so phone recordings materialize as ready
    /// `.md` files on Mac within moments without manual refresh.
    func wakeAndSyncNow() async {
        guard permitsAutomaticRefresh else { return }
        nextAutomaticAttempt = .distantPast
        agendaNeedsMaintenance = true
        await automaticRefresh(maintenance: true, foreground: true)
    }

    func periodicSync(workspaceIsForeground: @MainActor () -> Bool) async {
        await run(background: true) { }
        while !Task.isCancelled {
            await automaticRefresh(maintenance: true, foreground: workspaceIsForeground())
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
        }
    }

    /// Fast foreground reads share the mutation queue. Background ticks skip a busy owner instead of
    /// piling up behind sign-in, writes or a slow server. A failed poll retains the last good snapshot.
    func automaticRefresh(maintenance: Bool, foreground: Bool, now: Date = .now) async {
        guard preferences.bool(forKey: Self.optInKey), now >= nextAutomaticAttempt,
              maintenance || foreground else { return }
        await run(background: true) {
            let owner = self.account
            do {
                if maintenance {
                    let pending = (self.cache.macTranscriptArchive?.enabled == true && (self.cache.macTranscriptArchive?.pending ?? 0) > 0) || !self.vault.revocations.isEmpty || self.cache.pending.contains { !$0.conflict } ||
                        self.cache.recordingDeletes?.isEmpty == false || self.cache.pendingDeliveries?.isEmpty == false ||
                        self.cache.pendingGoogleBookings?.isEmpty == false || self.cache.projectSync?.queue.isEmpty == false
                    guard !foreground || pending || self.agendaNeedsMaintenance || now.timeIntervalSince(self.lastMaintenance) >= 120 else { return }
                    try await self.synchronize()
                    self.lastMaintenance = now
                    self.agendaNeedsMaintenance = false
                } else {
                    guard let owner else { return }
                    guard !owner.expired else { throw AccountAgendaError.response(401, "session_expired") }
                    guard self.cacheReady else { return }
                    let changed = try await self.readAgenda(from: owner, lazy: self.cache.lazyTranscripts ?? false, since: self.cache.version)
                    if changed {
                        self.agendaNeedsMaintenance = true
                        // Immediately pull & materialize any newly completed phone
                        // transcripts instead of waiting for the 20s maintenance pass.
                        _ = try await self.receiveAccountTranscripts(owner, api: self.api(owner.origin))
                    }
                }
                self.nextAutomaticAttempt = .distantPast
                self.retryDelay = 20
            } catch AccountAgendaError.response(401, _) {
                guard self.account == owner, owner != nil else { return }
                try await self.clearActive(queueRevocation: false)
                throw AccountAgendaError.session
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if self.account == owner {
                    self.nextAutomaticAttempt = now.addingTimeInterval(self.retryDelay)
                    self.retryDelay = min(120, self.retryDelay * 2)
                }
                throw error
            }
        }
    }

    static func transcriptImportID(meetingId: String, sessionId: UUID, account: AccountConnection) -> String {
        AccountCalendarCache.importID(source: "local-transcript:\(meetingId):\(sessionId.uuidString)",
                                      origin: account.origin,
                                      userId: account.credentials.userId)
    }

    func importTranscript(meetingId: String, importId: String, text: String, into expected: AccountConnection) async throws {
        guard account == expected else { throw AccountAgendaError.session }
        _ = try await api(expected.origin).request(
            "PUT", "meetings/\(meetingId)/imports/\(importId)",
            token: expected.credentials.token, body: ["consent": true, "transcript": text]
        )
        try await synchronize(force: true)
    }

    func removeImportedTranscript(meetingId: String, importId: String, from expected: AccountConnection) async throws {
        guard account == expected else { throw AccountAgendaError.session }
        _ = try await api(expected.origin).request(
            "DELETE", "meetings/\(meetingId)/imports/\(importId)",
            token: expected.credentials.token
        )
        try await synchronize(force: true)
    }

    func importReviewedTranscript(meetingId: String, recordingId: String, from connection: AccountConnection) async throws {
        guard account == connection, !connection.expired else { throw AccountAgendaError.session }
        let key = TranscriptDeliveryKey(meetingId: meetingId, recordingId: recordingId)
        guard key.valid, transcriptLibrary != nil, cache.recordingDeletes?.contains(where: { $0.key == key }) != true,
              let meeting = cache.meetings.first(where: { $0.id == meetingId && !$0.deleted }),
              let recording = meeting.recordings.first(where: { $0.id == recordingId }), recording.canImportReview
        else { throw AccountAgendaError.invalidResponse }
        _ = try await receiveAccountTranscripts(connection, api: api(connection.origin), reviewed: key)
        guard account == connection else { throw AccountAgendaError.session }
        if cache.meetings.first(where: { $0.id == meetingId })?.recordings.first(where: { $0.id == recordingId })?.deliveredAt != nil {
            message = PublicUICopy.text("Transcript imported into the Mac library.", "Transcripción importada a la biblioteca del Mac.")
        } else if cache.pendingDeliveries?.contains(key) == true {
            message = PublicUICopy.text("Transcript saved on this Mac.", "Transcripción guardada en este Mac.")
        } else {
            message = PublicUICopy.text("The transcript could not be imported. Check local storage, then try again.",
                                        "No se pudo importar la transcripción. Comprueba el almacenamiento local y vuelve a intentarlo.")
        }
    }

    /// Ends a recording the service stopped on (`review` or `failed`). Only the owner can do this.
    func discardRecording(meetingId: String, recording: AccountRecording, from expected: AccountConnection) async throws {
        guard account == expected else { throw AccountAgendaError.session }
        guard recording.canDiscard else { throw AccountAgendaError.response(409, "recording_active") }
        _ = try await api(expected.origin).request(
            "DELETE", "meetings/\(meetingId)/recordings/\(recording.id)",
            token: expected.credentials.token
        )
        try await synchronize(force: true)
    }

    /// Owner-safe re-queue (M21): retries cloud transcription for a `failed` or
    /// `review` recording while preserving its R2 audio. Gated on `features.recordingRequeue`.
    func requeueRecording(meetingId: String, recording: AccountRecording, from expected: AccountConnection) async throws {
        guard account == expected, !expected.expired else { throw AccountAgendaError.session }
        guard features.recordingRequeue else { throw AccountAgendaError.response(404, "not_found") }
        _ = try await api(expected.origin).request(
            "POST", "meetings/\(meetingId)/recordings/\(recording.id)/requeue",
            token: expected.credentials.token, body: [:]
        )
        try await synchronize(force: true)
        message = PublicUICopy.text("Transcribing this recording in the cloud…",
                                    "Transcribiendo esta grabación en la nube…")
    }

    func enqueue(_ meeting: AccountMeeting) throws {
        var next = cache
        try next.enqueue(meeting)
        try update(next)
        message = PublicUICopy.text("Saved on this Mac. Waiting to sync.", "Guardada en este Mac. Pendiente de sincronización.")
    }

    func importOccurrence(_ occurrence: UnifiedEvent, project: AccountProject?, into expected: AccountConnection) throws {
        guard account == expected else { throw AccountAgendaError.session }
        var next = cache
        if try next.importOccurrence(occurrence, project: project, into: expected) {
            try update(next)
            message = PublicUICopy.text("Saved on this Mac. Waiting to sync.", "Guardada en este Mac. Pendiente de sincronización.")
        } else {
            message = PublicUICopy.text("This occurrence has already been copied.", "Ya se copió esta reunión.")
        }
    }

    func reapply(_ mutation: AgendaMutation) throws {
        var next = cache
        try next.reapply(mutation)
        try update(next)
    }

    func acceptScheduleConflict(_ mutation: AgendaMutation) throws {
        var next = cache
        guard let index = next.pending.firstIndex(where: { $0.id == mutation.id && $0.mutationId == mutation.mutationId && $0.conflict && $0.problemCode == "schedule_conflict" }) else {
            throw AccountAgendaError.pending
        }
        next.pending[index].mutationId = UUID().uuidString.lowercased()
        next.pending[index].conflict = false
        next.pending[index].problemCode = nil
        next.pending[index].acceptScheduleConflict = true
        try update(next)
    }

    func keepServerVersion(_ mutation: AgendaMutation) throws {
        var next = cache
        next.pending.removeAll { $0.id == mutation.id && $0.conflict }
        try update(next)
    }

    func conflict(for mutation: AgendaMutation) -> AgendaConflict { cache.conflict(for: mutation) }

    func saveAsNewMeeting(_ mutation: AgendaMutation) throws {
        var next = cache
        try next.saveAsNew(mutation)
        try update(next)
        message = PublicUICopy.text("Saved on this Mac as a new meeting. Waiting to sync.",
                                    "Guardada en este Mac como una reunión nueva. Pendiente de sincronización.")
    }

    private func readAgenda(from account: AccountConnection, lazy: Bool, since version: String?) async throws -> Bool {
        struct CalendarResponse: Decodable {
            var meetings: [AccountMeeting]?
            var pendingGoogleBookings: [AccountGoogleHold]?
            var unchanged: Bool?
            var version: String?
        }
        var query = lazy ? [URLQueryItem(name: "transcripts", value: "lazy")] : []
        if let version { query.append(URLQueryItem(name: "since", value: version)) }
        let remote = try await api(account.origin).json(CalendarResponse.self, "GET", "meetings", token: account.credentials.token, query: query)
        guard self.account == account else { throw AccountAgendaError.session }
        if let nextVersion = remote.version, nextVersion.range(of: "^[0-9a-f]{32}$", options: .regularExpression) == nil {
            throw AccountAgendaError.invalidResponse
        }
        if remote.unchanged == true {
            guard version != nil, version == remote.version, remote.meetings == nil else { throw AccountAgendaError.invalidResponse }
            return false
        } else {
            guard let meetings = remote.meetings, meetings.allSatisfy({ UUID(uuidString: $0.id) != nil }) else {
                throw AccountAgendaError.invalidResponse
            }
            var next = cache
            next.meetings = meetings.map { meeting in
                var meeting = meeting
                // The personal agenda endpoint is scoped to this account.
                if meeting.ownerUserId == nil { meeting.ownerUserId = account.credentials.userId }
                return meeting
            }
            next.pendingGoogleBookings = remote.pendingGoogleBookings
            next.version = remote.version
            next.lazyTranscripts = lazy
            try update(next)
            evictTranscripts(account, keeping: meetings)
            return true
        }
    }

    func synchronize(force: Bool = false) async throws {
        await retryRevocations()
        guard var account = self.account else { return }
        do {
            if account.expired { throw AccountAgendaError.response(401, "session_expired") }
            if !cacheReady { try openCache(account) }
            let api = api(account.origin)
            if protectScheduling { _ = try? await calendarDirectory(account: account) }
            if force { archiveRetryAt = .distantPast }
            let checkArchiveFeatures = cache.macTranscriptArchive?.enabled == true && !features.transcriptArchive &&
                (force || Date() >= nextArchiveFeaturesAt)
            // Capabilities are read once per connection, but a Mac that stays open for weeks has to
            // keep asking near the end of the session, or it never sees the service extend it.
            let renewSession = Date() >= nextSessionRenewalAt &&
                Date(timeIntervalSince1970: account.credentials.expiresAt / 1_000).timeIntervalSinceNow < Self.sessionRenewalWindow
            if featuresFor != account || checkArchiveFeatures || renewSession || protectScheduling &&
                ((!features.scheduleProtection && !cache.pending.isEmpty) ||
                 (!features.scheduleConflictOverride && cache.pending.contains(where: { $0.acceptScheduleConflict == true && !$0.conflict }))) {
                if checkArchiveFeatures { nextArchiveFeaturesAt = Date().addingTimeInterval(120) }
                if renewSession { nextSessionRenewalAt = Date().addingTimeInterval(24 * 60 * 60) }
                account = try await refreshFeatures(account, api: api)
            }
            guard self.account == account else { return }
            if features.sharedProjects {
                do { try await reconcileSharedProjects(for: account) }
                catch is CancellationError { throw CancellationError() }
                catch { projectMessage = error.localizedDescription }
            }
            guard self.account == account else { return }
            if features.recordingDelete {
                try await flushRecordingDeletes(from: account) { key in
                    let (status, _) = try await api.request("DELETE", key.route, token: account.credentials.token)
                    guard status == 204 else { throw AccountAgendaError.invalidResponse }
                }
            }
            guard self.account == account else { return }
            // Without a fresh answer from auth/session, keep the mode the cache was last filled in.
            let lazy = featuresFor == account ? features.lazyTranscripts : (cache.lazyTranscripts ?? false)
            let sameMode = (cache.lazyTranscripts ?? false) == lazy
            let version = force || !sameMode || cache.pending.contains(where: { !$0.conflict }) ? nil : cache.version
            for edit in cache.pending where !edit.conflict {
                do {
                    let previous = cache.meetings.first { $0.id == edit.meeting.id }
                    let changesTime = previous?.startAt != edit.meeting.startAt || previous?.endAt != edit.meeting.endAt
                    if protectScheduling, !edit.meeting.deleted, changesTime, edit.meeting.kind != "capture" {
                        guard features.scheduleProtection else {
                            throw GoogleCreationError.invalid(PublicUICopy.text("Scheduling is temporarily unavailable. Your change is saved on this Mac. Try syncing again later.", "Las reservas no están disponibles por el momento. Tu cambio está guardado en este Mac. Intenta sincronizar más tarde."))
                        }
                        if edit.acceptScheduleConflict == true && !features.scheduleConflictOverride {
                            throw GoogleCreationError.invalid(PublicUICopy.text("This account service cannot confirm overlapping schedules yet.", "Este servicio aún no permite confirmar horarios superpuestos."))
                        }
                        guard let owner = partition, let start = AccountMeeting.date(edit.meeting.startAt),
                              let end = AccountMeeting.date(edit.meeting.endAt) else { throw AccountAgendaError.invalidMeeting }
                        do { try await confirmGoogleAvailability(from: start, to: end, owner: owner) }
                        catch AccountAgendaError.response(409, "schedule_conflict") where edit.acceptScheduleConflict == true { }
                        guard self.account == account else { throw AccountAgendaError.session }
                    }
                    struct Result: Decodable { let meeting: AccountMeeting }
                    let result = try await api.json(Result.self, "PUT", "meetings/\(edit.meeting.id)",
                                                    token: account.credentials.token, body: edit.body)
                    guard self.account == account else { return }
                    guard result.meeting.id == edit.meeting.id else { throw AccountAgendaError.invalidResponse }
                    var next = cache
                    next.acknowledge(edit, result: result.meeting)
                    try update(next)
                } catch AccountAgendaError.response(let status, let code) where status >= 400 && status < 500 && ![401, 408, 425, 429].contains(status) {
                    var next = cache
                    guard self.account == account else { return }
                    if let i = next.pending.firstIndex(where: { $0.id == edit.id }) {
                        next.pending[i].conflict = true
                        next.pending[i].problemCode = code
                    }
                    try update(next)
                }
            }
            _ = try await readAgenda(from: account, lazy: lazy, since: version)
            if protectScheduling && !DebugFixtures.isActive && !Task.isCancelled { await recoverGoogleHolds(account: account) }
            // Projects are a separate registry: a failure there must not lose the meeting sync,
            // and only an expired session ends the run (ADR 0009 section 2).
            if directory != nil, features.projectSync {
                do { try await synchronizeProjects(account, api: api) }
                catch AccountAgendaError.response(401, let code) { throw AccountAgendaError.response(401, code) }
                catch is CancellationError { throw CancellationError() }
                catch { projectMessage = error.localizedDescription }
            }
            guard self.account == account else { return }
            if try await publishMacTranscripts(account: account, api: api) {
                _ = try await readAgenda(from: account, lazy: lazy, since: nil)
            }
            guard self.account == account else { return }
            await refreshTranscriptRemovals(account)
            // After this Mac's transcripts are in the account: share the ones of projects whose
            // owner turned meeting sharing on. Its failures are shown in the project, not here.
            if sharedProjectsUIEnabled { Task { await meetingSharing.run() } }

            guard self.account == account else { return }
            let deliveryComplete = try await receiveAccountTranscripts(account, api: api)
            guard self.account == account else { return }
            if !deliveryComplete {
                message = PublicUICopy.text("Meetings synced. Imba Context hasn’t finished with some transcripts yet and will retry.",
                                            "Reuniones sincronizadas. Imba Context aún no termina con algunas transcripciones y lo volverá a intentar.")
                return
            }
            message = PublicUICopy.text("Synced", "Sincronizado") + " · " + CalendarFormat.time(.now, locale: AppLanguageStore.shared.locale)
            // A connection that has just worked is the moment to send whatever
            // a failed upload left queued, rather than waiting for a view to
            // reappear (ADR 0012 P1).
            if features.meetingPhotos, !pendingPhotos.isEmpty { Task { await drainPendingPhotos() } }
        } catch AccountAgendaError.response(401, _) {
            guard self.account == account else { return }
            try await clearActive(queueRevocation: false)
            throw AccountAgendaError.session
        }
    }
}
