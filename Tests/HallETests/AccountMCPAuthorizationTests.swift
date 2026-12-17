import Foundation
import Testing
@testable import HallE

private final class MCPOAuthFixtureHTTP: URLProtocol {
    nonisolated(unsafe) static var reply: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "mcp-oauth.example.invalid" }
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

private func mcpRequestJSON(_ request: URLRequest) throws -> [String: Any] {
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
    return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

@MainActor private struct MCPOAuthFixture {
    let model: AccountAgendaModel
    let root: URL
    let suite: String
    let origin = URL(string: "https://mcp-oauth.example.invalid")!

    static func make() throws -> MCPOAuthFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("halle-mcp-oauth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "cl.gabriel.hall-e.test.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MCPOAuthFixtureHTTP.self]
        var storedVault: String?
        let model = AccountAgendaModel(
            preferences: prefs,
            cacheRoot: { root },
            loadVault: { storedVault },
            saveVault: { storedVault = $0 },
            transport: URLSession(configuration: config),
            openURL: { _ in false }
        )
        model.endpoint = "https://mcp-oauth.example.invalid"
        return MCPOAuthFixture(model: model, root: root, suite: suite)
    }

    func signIn(email: String = "owner@example.invalid") async {
        model.email = email
        await model.run { try await model.startEmail() }
        model.code = "12345678"
        await model.run { try await model.finishEmail() }
    }

    func tearDown() {
        MCPOAuthFixtureHTTP.reply = nil
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

@Suite("MCP OAuth 1-step authorization (HAL-22)", .serialized)
struct AccountMCPAuthorizationTests {
    private let origin = URL(string: "https://mcp-oauth.example.invalid")!

    // MARK: - Feature flag & deep link

    @Test func accountFeaturesDecodesMcpOAuthAndDefaultsFalse() throws {
        let off = try JSONDecoder().decode(AccountFeatures.self, from: Data("{}".utf8))
        #expect(!off.mcpOAuth)
        let on = try JSONDecoder().decode(AccountFeatures.self, from: Data(#"{"mcp":true,"mcpOAuth":true}"#.utf8))
        #expect(on.mcp && on.mcpOAuth)
    }

    @Test func consentLinkRoutesValidMalformedAndUnrelatedURLs() {
        let validId = "req_0123456789abcdef"
        #expect(AccountMCPConsentLink.route(for: URL(string: "halle://mcp-consent?request=\(validId)")!) == .consent(requestId: validId))
        #expect(AccountMCPConsentLink.route(for: URL(string: "halle://mcp-consent")!) == .broken)
        #expect(AccountMCPConsentLink.route(for: URL(string: "halle://mcp-consent?request=short")!) == .broken)
        #expect(AccountMCPConsentLink.route(for: URL(string: "halle://mcp-consent?request=\(validId)&extra=1")!) == .broken)
        #expect(AccountMCPConsentLink.route(for: URL(string: "halle://mcp-consent/sub?request=\(validId)")!) == .broken)
        #expect(AccountMCPConsentLink.route(for: URL(string: "halle://invite?token=abc")!) == .notMCPConsent)
        #expect(AccountMCPConsentLink.route(for: URL(string: "https://example.invalid/mcp-consent?request=\(validId)")!) == .notMCPConsent)
    }

    // MARK: - RFC 9728 / 8414 discovery validation

    @Test func metadataValidationRequiresPKCES256PublicClientRegistrationAndContextRead() {
        let resource = MCPOAuthMetadata.ProtectedResource(
            resource: "https://mcp-oauth.example.invalid/mcp",
            authorization_servers: ["https://mcp-oauth.example.invalid"],
            scopes_supported: ["context:read"]
        )
        let server = MCPOAuthMetadata.AuthorizationServer(
            issuer: "https://mcp-oauth.example.invalid",
            authorization_endpoint: "https://mcp-oauth.example.invalid/oauth/authorize",
            token_endpoint: "https://mcp-oauth.example.invalid/oauth/token",
            registration_endpoint: "https://mcp-oauth.example.invalid/oauth/register",
            revocation_endpoint: "https://mcp-oauth.example.invalid/oauth/revoke",
            code_challenge_methods_supported: ["S256"],
            token_endpoint_auth_methods_supported: ["none"],
            scopes_supported: ["context:read"]
        )
        #expect((try? MCPOAuthMetadata.validate(resource: resource, server: server, origin: origin).get()) != nil)

        var badPKCE = server
        badPKCE.code_challenge_methods_supported = ["plain"]
        #expect(MCPOAuthMetadata.validate(resource: resource, server: badPKCE, origin: origin) == .failure(.noS256))

        var badResource = resource
        badResource.resource = "https://other.example.invalid/mcp"
        #expect(MCPOAuthMetadata.validate(resource: badResource, server: server, origin: origin) == .failure(.resourceMismatch))

        var foreignToken = server
        foreignToken.token_endpoint = "https://evil.example.invalid/oauth/token"
        #expect(MCPOAuthMetadata.validate(resource: resource, server: foreignToken, origin: origin) == .failure(.foreignEndpoint))

        var noDCR = server
        noDCR.registration_endpoint = nil
        #expect(MCPOAuthMetadata.validate(resource: resource, server: noDCR, origin: origin) == .failure(.noRegistration))

        var noPublic = server
        noPublic.token_endpoint_auth_methods_supported = ["client_secret_post"]
        #expect(MCPOAuthMetadata.validate(resource: resource, server: noPublic, origin: origin) == .failure(.noPublicClients))
    }

    @Test func metadataDiscoverFetchesAndValidatesBothWellKnownDocuments() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MCPOAuthFixtureHTTP.self]
        let session = URLSession(configuration: config)
        defer { MCPOAuthFixtureHTTP.reply = nil }

        MCPOAuthFixtureHTTP.reply = { req in
            switch req.url?.path {
            case "/.well-known/oauth-protected-resource/mcp":
                return (200, Data("""
                {"resource":"https://mcp-oauth.example.invalid/mcp","authorization_servers":["https://mcp-oauth.example.invalid"],"scopes_supported":["context:read"]}
                """.utf8))
            case "/.well-known/oauth-authorization-server":
                return (200, Data("""
                {"issuer":"https://mcp-oauth.example.invalid","authorization_endpoint":"https://mcp-oauth.example.invalid/oauth/authorize","token_endpoint":"https://mcp-oauth.example.invalid/oauth/token","registration_endpoint":"https://mcp-oauth.example.invalid/oauth/register","revocation_endpoint":"https://mcp-oauth.example.invalid/oauth/revoke","code_challenge_methods_supported":["S256"],"token_endpoint_auth_methods_supported":["none"],"scopes_supported":["context:read"]}
                """.utf8))
            default:
                return (404, Data())
            }
        }

        let meta = try await MCPOAuthMetadata.discover(origin: origin, session: session)
        #expect(meta.resource.resource == "https://mcp-oauth.example.invalid/mcp")
        #expect(meta.server.authorization_endpoint == "https://mcp-oauth.example.invalid/oauth/authorize")
    }

    // MARK: - Secretless client configuration (Codex, Claude, Antigravity)

    @Test func automaticRegistrationUsesOfficialCommandsAndPreservesExistingEntries() async throws {
        let endpoint = "https://mcp-oauth.example.invalid/mcp"
        var commands: [[String]] = []
        var data: Data?
        var connector = AccountMCPConnector(
            home: URL(fileURLWithPath: "/tmp/synthetic-home"), sandboxed: false,
            readFile: { _ in data },
            run: { path, args in commands.append([path] + args); return 0 })
        for kind in AccountMCPClientKind.connectable {
            _ = try await connector.connect(kind, origin: origin, executablePath: "/bin/" + kind.command)
        }
        #expect(commands == [
            ["/bin/codex", "mcp", "add", "Imba-Context", "--url", endpoint],
            ["/bin/claude", "mcp", "add", "--transport", "http", "--scope", "user", "Imba-Context", endpoint],
            ["/bin/agy", "mcp", "add", "Imba-Context", endpoint],
        ])
        data = Data(#"{"mcpServers":{"Imba-Context":{"serverUrl":"https://mcp-oauth.example.invalid/mcp"}}}"#.utf8)
        _ = try await connector.connect(.antigravity, origin: origin, executablePath: "/bin/agy")
        #expect(commands.count == 3)
        for existing in ["{", #"{"mcpServers":[]}"#, #"{"mcpServers":{"Imba-Context":{"headers":{"Authorization":"private"}}}}"#] {
            data = Data(existing.utf8)
            await #expect(throws: AccountMCPConnector.Failure.self) {
                try await connector.connect(.antigravity, origin: origin, executablePath: "/bin/agy")
            }
        }
        // Legacy bearer headers, Codex subtables, and comments behave cleanly.
        data = Data("# Imba-Context note\n[mcp_servers.other]\nurl = \"https://other.invalid/mcp\"\n".utf8)
        #expect(connector.registration(.codex, origin: origin) == .missing)
        data = Data("[mcp_servers.Imba-Context]\nurl = \"\(endpoint)\"\nscopes = [\"context:read\", \"context:write\"]\n[mcp_servers.Imba-Context.tools]\nread = true\n".utf8)
        #expect(connector.registration(.codex, origin: origin) == .configured)
        data = Data("[mcp_servers.Imba-Context]\nurl = \"\(endpoint)\"\nhttp_headers = { \"Authorization\" = \"Bearer halle_at_12345678\" }\n".utf8)
        #expect(connector.registration(.codex, origin: origin) == .legacy)
        _ = try await connector.connect(.codex, origin: origin, executablePath: "/bin/codex")
        #expect(commands.last == ["/bin/codex", "mcp", "add", "Imba-Context", "--url", endpoint])

        // Claude legacy entry removes before re-adding for OAuth.
        data = Data(#"{"mcpServers":{"Imba-Context":{"type":"http","url":"https://mcp-oauth.example.invalid/mcp","headers":{"Authorization":"Bearer halle_at_12345678"}}}}"#.utf8)
        #expect(connector.registration(.claude, origin: origin) == .legacy)
        _ = try await connector.connect(.claude, origin: origin, executablePath: "/bin/claude")
        #expect(commands.suffix(2) == [
            ["/bin/claude", "mcp", "remove", "--scope", "user", "Imba-Context"],
            ["/bin/claude", "mcp", "add", "--transport", "http", "--scope", "user", "Imba-Context", endpoint],
        ])

        // Antigravity inspects both .gemini/antigravity/mcp_config.json and .gemini/config/mcp_config.json.
        let agPaths = AccountMCPClientKind.antigravity.configPaths
        #expect(agPaths == [".gemini/antigravity/mcp_config.json", ".gemini/config/mcp_config.json"])
        var perFileConnector = AccountMCPConnector(
            home: URL(fileURLWithPath: "/tmp/synthetic-home"), sandboxed: false,
            readFile: { url in
                url.path.hasSuffix(".gemini/antigravity/mcp_config.json")
                    ? Data(#"{"mcpServers":{"Imba-Context":{"serverUrl":"https://mcp-oauth.example.invalid/mcp"}}}"#.utf8)
                    : nil
            },
            run: { _, _ in 0 })
        #expect(perFileConnector.registration(.antigravity, origin: origin) == .configured)
        perFileConnector = AccountMCPConnector(
            home: URL(fileURLWithPath: "/tmp/synthetic-home"), sandboxed: false,
            readFile: { url in
                url.path.hasSuffix(".gemini/config/mcp_config.json")
                    ? Data(#"{"mcpServers":{"Imba-Context":{"serverUrl":"https://mcp-oauth.example.invalid/mcp","headers":{"Authorization":"Bearer halle_at_12345678"}}}}"#.utf8)
                    : nil
            },
            run: { _, _ in 0 })
        #expect(perFileConnector.registration(.antigravity, origin: origin) == .legacy)

        data = Data("[mcp_servers.Imba-Context]\nurl = \"\(endpoint)\"\n".utf8)
        #expect(connector.registration(.codex, origin: origin) == .configured)
        data?.append(Data("enabled = false".utf8))
        #expect(connector.registration(.codex, origin: origin) == .conflict)
        connector.sandboxed = true
        let fallback = try await connector.connect(.codex, origin: origin, executablePath: "/bin/codex")
        if case .manual(let command, _) = fallback {
            #expect(command == "codex mcp add Imba-Context --url " + endpoint)
        } else { Issue.record("Sandbox must use manual setup") }
        #expect(commands.count == 6)
    }

    @Test func statusRequiresCurrentReadOnlyEvidenceAndNeverInfersAuthorizationFromInstallation() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let used = try JSONDecoder().decode(AccountMCPClientGrant.self, from: Data(
            #"{"kind":"codex","clientId":"a","grantId":"g","scopes":["context:read"],"activeUseAt":1800000000000}"#.utf8))
        func status(_ grants: [AccountMCPClientGrant]?, installed: Bool = true,
                    local: MCPRegistration = .configured) -> MCPClientStatus {
            .resolve(.codex, installed: installed, registration: local, grants: grants, now: now)
        }
        #expect(status([used], installed: false) == .absent)
        #expect(status([used], local: .missing) == .available)
        #expect(status([used], local: .legacy) == .available)
        #expect(status([used], local: .conflict) == .review)
        #expect(status(nil) == .unverified)
        #expect(status([]) == .needsConsent)
        #expect(status([.init(grantId: "b", kind: .codex, lastUsedAt: now)]) == .unverified)
        #expect(status([.init(grantId: "c", kind: .codex, activeUseAt: now.addingTimeInterval(-901))]) == .unverified)
        #expect(status([.init(grantId: "d", kind: .codex, activeUseAt: now, revokedAt: now)]) == .needsConsent)
        #expect(status([.init(grantId: "e", kind: .claude, activeUseAt: now)]) == .needsConsent)
        // Multiple Macs/clients for the same family stay .connected when any active grant is fresh.
        let stale = AccountMCPClientGrant(grantId: "old", kind: .codex, activeUseAt: now.addingTimeInterval(-1200))
        let writeGrant = AccountMCPClientGrant(grantId: "w", kind: .codex, scopes: ["context:read", "context:write"], activeUseAt: now)
        #expect(status([used, used]) == .connected)
        #expect(status([stale, used]) == .connected)
        #expect(status([writeGrant]) == .connected)
        #expect(status([used]) == .connected)
    }

    @Test @MainActor func onboardingSelectionIsOneShotAndNeverRunsWhileConnecting() {
        let intent = MCPSetupIntent()
        #expect(intent.take() == nil)
        intent.selected = .codex
        intent.busy = .antigravity
        #expect(intent.take() == nil)
        intent.busy = nil
        #expect(intent.take() == .codex)
        #expect(intent.take() == nil)
    }

    // MARK: - Consent flow (never auto-approves, account switch, expiry)

    @Test @MainActor func consentFlowNeverAutoApprovesAndHandlesSignInApproveDenyExpiry() async throws {
        let reqId = "req_0123456789abcdef"
        let validReq = AccountMCPConsentRequest(
            requestId: reqId, clientId: "codex-cli", clientName: "Codex", kind: .codex,
            scopes: ["context:read"], redirectHost: "127.0.0.1",
            expiresAt: Date().addingTimeInterval(300), alreadyGranted: false
        )

        var signedIn = false
        var currentLabel = "alice@example.invalid"
        var fetchCalls = 0
        var decisions: [Bool] = []
        var approvedNotified = 0

        let services = MCPConsentServices(
            isSignedIn: { signedIn },
            accountLabel: { currentLabel },
            fetch: { id in
                fetchCalls += 1
                #expect(id == reqId)
                return validReq
            },
            decide: { _, approve in
                decisions.append(approve)
            },
            onApproved: { approvedNotified += 1 }
        )

        let model = MCPConsentModel(flow: MCPConsentFlow(requestId: reqId), services: services)

        // Signed out: never fetches or approves.
        model.arrive()
        #expect(model.state == .needsSignIn)
        #expect(fetchCalls == 0 && decisions.isEmpty)

        // Signing in loads the confirmation card, but NEVER auto-approves.
        signedIn = true
        model.arrive()
        await model.work?.value
        #expect(fetchCalls == 1)
        #expect(decisions.isEmpty)
        #expect(model.state == .confirm(validReq, accountLabel: "alice@example.invalid"))

        // Account switch before approval reloads with new account label.
        currentLabel = "bob@example.invalid"
        model.arrive()
        await model.work?.value
        #expect(model.state == .confirm(validReq, accountLabel: "bob@example.invalid"))

        // Explicit Allow press sends approve once.
        model.approve()
        await model.work?.value
        #expect(decisions == [true])
        #expect(approvedNotified == 1)
        #expect(model.state == .decided(clientName: "Codex", approved: true))

        // Deny flow.
        let denyModel = MCPConsentModel(flow: MCPConsentFlow(requestId: reqId), services: services)
        denyModel.arrive()
        await denyModel.work?.value
        denyModel.deny()
        await denyModel.work?.value
        #expect(decisions == [true, false])
        #expect(denyModel.state == .decided(clientName: "Codex", approved: false))

        // Loopback, custom schemes (halle-mcp://callback, cursor://, vscode://), and local http://127.0.0.1.
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("127.0.0.1:54321"))
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("localhost:8765"))
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("[::1]:8765"))
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("callback"))
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("halle-mcp://callback"))
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("cursor://anysphere.cursor-retrieval/oauth/callback"))
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("vscode://vscode.git/did-authenticate"))
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("http://127.0.0.1:54321/callback"))
        #expect(!AccountMCPConsentLink.isPlausibleRedirectHost("user@127.0.0.1:54321"))
        #expect(!AccountMCPConsentLink.isPlausibleRedirectHost("127.0.0.1/callback"))
        #expect(!AccountMCPConsentLink.isPlausibleRedirectHost("http://evil.example/callback"))
        #expect(!AccountMCPConsentLink.isPlausibleRedirectHost("javascript:alert(1)"))
        #expect(!AccountMCPConsentLink.isPlausibleRedirectHost("file:///etc/passwd"))

        // Local dev http://127.0.0.1 origin and endpoint + context:write scope explanation.
        let localOrigin = try AccountAPI.origin("http://127.0.0.1:8787")
        #expect(AccountMCPOAuthSetup.endpoint(origin: localOrigin) == "http://127.0.0.1:8787/mcp")
        #expect(AccountMCPScope.isExplainable(["context:read", "context:write"]))
        #expect(AccountMCPScope.hasWrite(["context:read", "context:write"]))
        #expect(AccountMCPOAuthSetup.codexLoginArguments(supportsWrite: true).last == "context:read,context:write")
        let writeReq = AccountMCPConsentRequest(
            requestId: reqId, clientId: "x", clientName: "Cursor", kind: .other,
            scopes: ["context:read", "context:write"], redirectHost: "cursor://anysphere.cursor-retrieval/oauth/callback",
            expiresAt: Date().addingTimeInterval(300)
        )
        #expect(writeReq.isApprovable)

        // Unknown scope refuses approval.
        var badScope = validReq
        badScope = AccountMCPConsentRequest(
            requestId: reqId, clientId: "x", clientName: "Codex", kind: .codex,
            scopes: ["admin:write"], redirectHost: "127.0.0.1",
            expiresAt: Date().addingTimeInterval(300)
        )
        #expect(!badScope.isApprovable)
        var badFlow = MCPConsentFlow(requestId: reqId)
        _ = badFlow.handle(.arrived(signedIn: true))
        _ = badFlow.handle(.loaded(badScope, accountLabel: "bob@example.invalid"))
        #expect(badFlow.state == .failed(.unapprovable))

        // Expired request fails cleanly.
        let expired = AccountMCPConsentRequest(
            requestId: reqId, clientId: "x", clientName: "Codex", kind: .codex,
            scopes: ["context:read"], redirectHost: "127.0.0.1",
            expiresAt: Date().addingTimeInterval(-10)
        )
        var expFlow = MCPConsentFlow(requestId: reqId)
        _ = expFlow.handle(.arrived(signedIn: true))
        _ = expFlow.handle(.loaded(expired, accountLabel: "bob@example.invalid"))
        #expect(expFlow.state == .failed(.expired(clientName: "Codex")))
    }

    // MARK: - Model API wiring & revocation & account isolation

    @Test @MainActor func modelListsAndRevokesGrantsAndDecidesConsentEvenBeforeFeaturesLoad() async throws {
        let fixture = try MCPOAuthFixture.make()
        defer { fixture.tearDown() }
        let model = fixture.model

        var activeUser = "user-a"
        var requests: [(String, String)] = []
        var postedDecisions: [String] = []
        var mcpOAuthEnabled = true

        MCPOAuthFixtureHTTP.reply = { req in
            let path = req.url!.path
            if path.hasSuffix("auth/email/start") { return (200, Data(#"{"challengeId":"test"}"#.utf8)) }
            if path.hasSuffix("auth/email/verify") {
                let creds = AccountCredentials(userId: activeUser, token: "tok-\(activeUser)", expiresAt: 9_999_999_999_999, email: "\(activeUser)@example.invalid")
                return (200, try JSONEncoder().encode(creds))
            }
            if path.hasSuffix("/auth/session") {
                return (200, Data(#"{"features":{"mcp":true,"mcpOAuth":\#(mcpOAuthEnabled)}}"#.utf8))
            }
            if path.hasSuffix("/auth/logout") { return (204, Data()) }
            if path.contains("/mcp-") {
                requests.append((req.httpMethod ?? "", path))
            }
            if path == "/account/v1/mcp-clients", req.httpMethod == "GET" {
                return (200, try JSONSerialization.data(withJSONObject: [
                    "clients": [
                        ["grantId": "gr_codex", "clientId": "c1", "clientName": "Codex", "kind": "codex", "scopes": ["context:read"], "createdAt": 1_796_378_400_000],
                        ["grantId": "gr_claude", "clientId": "c2", "clientName": "Claude Code", "kind": "claude", "scopes": ["context:read"], "lastUsedAt": "2026-12-14T10:00:00Z"],
                        ["grantId": "gr_ag", "clientId": "c3", "clientName": "Antigravity", "kind": "antigravity", "scopes": ["context:read"], "revokedAt": 1_796_378_500_000]
                    ]
                ]))
            }
            if path == "/account/v1/mcp-clients/gr_codex", req.httpMethod == "DELETE" {
                return (204, Data())
            }
            if path == "/account/v1/mcp-clients/gr_gone", req.httpMethod == "DELETE" {
                return (410, Data(#"{"error":"consent_expired"}"#.utf8))
            }
            if path == "/account/v1/mcp-consents/req_0123456789abcdef", req.httpMethod == "GET" {
                return (200, try JSONSerialization.data(withJSONObject: [
                    "requestId": "req_0123456789abcdef",
                    "clientId": "c1",
                    "clientName": "Codex",
                    "kind": "codex",
                    "scopes": ["context:read"],
                    "redirectHost": "127.0.0.1",
                    "expiresAt": 4_102_444_800_000.0,
                    "alreadyGranted": false
                ]))
            }
            if path == "/account/v1/mcp-consents/req_0123456789abcdef", req.httpMethod == "POST" {
                let body = try mcpRequestJSON(req)
                if let d = body["decision"] as? String { postedDecisions.append(d) }
                return (204, Data())
            }
            return (200, Data(#"{"meetings":[],"projects":[]}"#.utf8))
        }

        // Signed out: refuses everything before hitting the network.
        await #expect(throws: AccountAgendaError.self) { _ = try await model.mcpClientGrants() }
        await #expect(throws: AccountAgendaError.self) { _ = try await model.mcpConsentRequest("req_0123456789abcdef") }
        #expect(requests.isEmpty)

        // Even if features.mcpOAuth isn't loaded yet, consent deep link can fetch & decide.
        mcpOAuthEnabled = false
        await fixture.signIn(email: "a@example.invalid")
        #expect(!model.features.mcpOAuth)
        let pending = try await model.mcpConsentRequest("req_0123456789abcdef")
        #expect(pending.kind == .codex && pending.isApprovable)
        try await model.decideMCPConsent(pending, approve: true)
        #expect(postedDecisions == ["approve"])

        // When mcpOAuth is off, grant listing stays gated.
        await #expect(throws: AccountAgendaError.self) { _ = try await model.mcpClientGrants() }

        // Enable mcpOAuth and re-sign-in.
        try await model.signOut()
        mcpOAuthEnabled = true
        activeUser = "user-b"
        await fixture.signIn(email: "b@example.invalid")
        #expect(model.features.mcpOAuth)

        let grants = try await model.mcpClientGrants()
        #expect(grants.count == 3)
        #expect(grants.filter(\.isActive).map(\.kind) == [.codex, .claude])
        #expect(grants[1].lastUsedAt != nil)

        try await model.revokeMCPClientGrant(grantId: "gr_codex")
        // 410 already gone is treated as revoked.
        try await model.revokeMCPClientGrant(grantId: "gr_gone")
        // Path-traversal ID never hits the wire.
        let countBeforeBadId = requests.count
        await #expect(throws: AccountAgendaError.self) { try await model.revokeMCPClientGrant(grantId: "../session") }
        #expect(requests.count == countBeforeBadId)

        // After sign-out, calls fail with session error.
        try await model.signOut()
        await #expect(throws: AccountAgendaError.self) { _ = try await model.mcpClientGrants() }
    }
}
