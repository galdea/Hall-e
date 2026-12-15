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

    @Test func secretlessConfigsStripLegacyBearersAndPreserveOtherServers() throws {
        // Claude Code command has no Authorization header or token.
        let claude = try #require(AccountMCPOAuthSetup.claudeCommand(origin: origin))
        #expect(claude == "claude mcp add --transport http --scope user Imba-Context https://mcp-oauth.example.invalid/mcp")
        #expect(!claude.contains("Bearer") && !claude.contains("halle_at_"))

        // Codex merges into config.toml, removing legacy http_headers bearer while keeping other servers.
        let existingToml = """
        [mcp_servers.other]
        url = "https://other.invalid/mcp"

        [mcp_servers.Imba-Context]
        url = "https://old.invalid/mcp"
        http_headers = { "Authorization" = "Bearer halle_at_secret" }
        """
        let mergedToml = try #require(AccountMCPOAuthSetup.codexConfig(merging: existingToml, origin: origin))
        #expect(mergedToml.contains("[mcp_servers.other]"))
        #expect(mergedToml.contains("url = \"https://mcp-oauth.example.invalid/mcp\""))
        #expect(!mergedToml.contains("halle_at_secret"))
        #expect(!mergedToml.contains("http_headers"))

        // Antigravity merges into mcp_config.json without headers and refuses malformed JSON.
        let existingJSON = Data(#"{"mcpServers":{"other":{"serverUrl":"https://other.invalid/mcp"},"Imba-Context":{"serverUrl":"https://old.invalid/mcp","headers":{"Authorization":"Bearer halle_at_secret"}}}}"#.utf8)
        let mergedData = try #require(try AccountMCPOAuthSetup.antigravityConfig(merging: existingJSON, origin: origin))
        let parsed = try JSONSerialization.jsonObject(with: mergedData) as? [String: Any]
        let servers = try #require(parsed?["mcpServers"] as? [String: Any])
        #expect((servers["other"] as? [String: Any])?["serverUrl"] as? String == "https://other.invalid/mcp")
        let imba = try #require(servers["Imba-Context"] as? [String: Any])
        #expect(imba["serverUrl"] as? String == "https://mcp-oauth.example.invalid/mcp")
        #expect(imba["headers"] == nil)

        #expect(throws: AccountMCPOAuthSetup.MergeError.unreadableExistingConfig) {
            _ = try AccountMCPOAuthSetup.antigravityConfig(merging: Data("{not json".utf8), origin: origin)
        }
    }

    @Test func connectorConfiguresCodexClaudeAndAntigravityWithoutSecrets() async throws {
        var written: [URL: Data] = [:]
        var ranCommands: [(String, [String])] = []
        var launchedCommands: [(String, [String])] = []
        let home = URL(fileURLWithPath: "/tmp/synthetic-home")

        let connector = AccountMCPConnector(
            home: home,
            sandboxed: false,
            readFile: { written[$0] },
            writeFile: { data, url in written[url] = data },
            run: { path, args in ranCommands.append((path, args)); return 0 },
            launch: { path, args in launchedCommands.append((path, args)) }
        )

        // Codex: writes config.toml and launches `codex mcp login Imba-Context`.
        let codexOutcome = try await connector.connect(.codex, origin: origin, executablePath: "/opt/homebrew/bin/codex")
        if case .configured = codexOutcome {} else { Issue.record("Expected configured outcome for Codex") }
        let toml = String(decoding: try #require(written[home.appendingPathComponent(".codex/config.toml")]), as: UTF8.self)
        #expect(toml.contains("https://mcp-oauth.example.invalid/mcp"))
        #expect(launchedCommands.last?.0 == "/opt/homebrew/bin/codex")
        #expect(launchedCommands.last?.1 == ["mcp", "login", "Imba-Context"])

        // Codex GUI .app path is never launched as a CLI; falls back to manual command.
        let codexAppOutcome = try await connector.connect(.codex, origin: origin, executablePath: "/Applications/Codex.app/Contents/MacOS/Codex")
        if case .manual(let cmd, _) = codexAppOutcome {
            #expect(cmd == "codex mcp login Imba-Context")
        } else {
            Issue.record("Expected manual outcome when only .app path is present")
        }

        // Claude: removes legacy user entry then runs `claude mcp add --transport http --scope user ...`.
        let claudeOutcome = try await connector.connect(.claude, origin: origin, executablePath: "/opt/homebrew/bin/claude")
        if case .configured = claudeOutcome {} else { Issue.record("Expected configured outcome for Claude") }
        #expect(ranCommands.count == 2)
        #expect(ranCommands[0].1 == ["mcp", "remove", "--scope", "user", "Imba-Context"])
        #expect(ranCommands[1].1 == ["mcp", "add", "--transport", "http", "--scope", "user", "Imba-Context", "https://mcp-oauth.example.invalid/mcp"])

        // Antigravity: writes ~/.gemini/config/mcp_config.json without secrets.
        let agOutcome = try await connector.connect(.antigravity, origin: origin, executablePath: "/Applications/Antigravity.app/Contents/MacOS/Antigravity")
        if case .configured = agOutcome {} else { Issue.record("Expected configured outcome for Antigravity") }
        let jsonData = try #require(written[home.appendingPathComponent(".gemini/config/mcp_config.json")])
        let jsonText = String(decoding: jsonData, as: UTF8.self)
        #expect(jsonText.contains("https://mcp-oauth.example.invalid/mcp"))
        #expect(!jsonText.contains("Bearer"))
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

        // Loopback redirectHost with port (as JS URL.host returns) is approvable; path/userinfo is not.
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("127.0.0.1:54321"))
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("localhost:8765"))
        #expect(AccountMCPConsentLink.isPlausibleRedirectHost("[::1]:8765"))
        #expect(!AccountMCPConsentLink.isPlausibleRedirectHost("user@127.0.0.1:54321"))
        #expect(!AccountMCPConsentLink.isPlausibleRedirectHost("127.0.0.1/callback"))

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
