import Foundation

// HAL-22: one-step MCP authorization from the Imba Context account.
//
// The AI client (Codex, Claude Code, Antigravity) is the OAuth client: it
// discovers the protected resource, registers, and runs authorization-code +
// PKCE (S256) against the coordinator. Imba Context on the Mac does three
// things and nothing more:
//
//   1. Writes a config entry that names `{origin}/mcp` and carries no secret,
//      only after the person presses "Conectar" for that client. Detecting an
//      installation grants nothing.
//   2. Answers the consent hand-off (`halle://mcp-consent?request=<id>`) with
//      the session it already has, so nobody signs in again in a browser. The
//      sheet names the account, the client and the scope; the person decides.
//   3. Lists the authorized clients and revokes each one individually.
//
// Coordinator contract (board #9/#10, backend-mcp):
//
//   GET  /.well-known/oauth-protected-resource/mcp
//   GET  /.well-known/oauth-authorization-server
//   GET  /account/v1/mcp-consents/{requestId}      → AccountMCPConsentRequest
//   POST /account/v1/mcp-consents/{requestId}      {decision: approve|deny} → 204 (404/410 expired)
//   GET  /account/v1/mcp-clients                   → {clients: [AccountMCPClientGrant]}
//   DELETE /account/v1/mcp-clients/{grantId}       → 204 (404/410 already gone)
//   session features.mcpOAuth gates all of it.

/// Scopes the coordinator issues that the Mac consent sheet can explain.
/// A consent for anything outside `known` is refused locally.
enum AccountMCPScope {
    static let contextRead = "context:read"
    static let contextWrite = "context:write"
    static let known: Set<String> = [contextRead, contextWrite]

    static func isExplainable(_ scopes: [String]) -> Bool {
        !scopes.isEmpty && Set(scopes).isSubset(of: known)
    }

    static func hasWrite(_ scopes: [String]) -> Bool {
        scopes.contains(contextWrite)
    }

    static var explanation: String {
        explanation(for: [contextRead])
    }

    static var detailExplanation: String {
        detailExplanation(for: [contextRead])
    }

    static func explanation(for scopes: [String]) -> String {
        if hasWrite(scopes) {
            return PublicUICopy.text(
                "Read and update your calendar meetings, transcripts, and permitted project context.",
                "Lectura y actualización de tus reuniones del calendario, transcripciones y contexto de proyectos permitidos."
            )
        }
        return PublicUICopy.text(
            "Read-only access to your calendar meetings, transcripts and permitted projects.",
            "Solo lectura de tus reuniones del calendario, transcripciones y proyectos permitidos."
        )
    }

    static func detailExplanation(for scopes: [String]) -> String {
        if hasWrite(scopes) {
            return PublicUICopy.text(
                "It can create or update tasks, decisions, and project notes. It can’t record or delete your account.",
                "Puede crear o actualizar tareas, acuerdos y notas de proyectos. No puede grabar ni borrar tu cuenta."
            )
        }
        return PublicUICopy.text(
            "It can’t record, edit, share, or delete anything.",
            "No puede grabar, editar, compartir ni borrar nada."
        )
    }

    static func badgeLabel(for scopes: [String]) -> String {
        if hasWrite(scopes) {
            return PublicUICopy.text("Read & write", "Lectura y escritura")
        }
        return PublicUICopy.text("Read-only", "Solo lectura")
    }
}

enum AccountMCPClientKind: String, CaseIterable, Identifiable, Sendable {
    case codex, claude, antigravity, other

    var id: String { rawValue }

    init(wire: String?) { self = wire.flatMap(Self.init(rawValue:)) ?? .other }

    var title: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .antigravity: return "Antigravity"
        case .other: return PublicUICopy.text("Other AI tool", "Otra herramienta de IA")
        }
    }

    /// The `LocalCLIDiscovery` id that says this client is installed.
    var discoveryId: String? {
        switch self {
        case .codex: return "codex"
        case .claude: return "claude"
        case .antigravity: return "antigravity"
        case .other: return nil
        }
    }

    static var connectable: [AccountMCPClientKind] { [.codex, .claude, .antigravity] }
}

private func accountDate<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Date? {
    if let text = try? c.decodeIfPresent(String.self, forKey: key) { return AccountMeeting.date(text) }
    guard let ms = try? c.decodeIfPresent(Double.self, forKey: key), ms.isFinite, ms > 0 else { return nil }
    return Date(timeIntervalSince1970: ms / 1_000)
}

/// One OAuth grant as the account lists it. No token is ever part of it.
struct AccountMCPClientGrant: Equatable, Identifiable, Decodable {
    let grantId: String
    let clientId: String
    let clientName: String
    let kind: AccountMCPClientKind
    let scopes: [String]
    let createdAt: Date?
    let lastUsedAt: Date?
    let activeUseAt: Date?
    let revokedAt: Date?

    var id: String { grantId }
    var isActive: Bool { revokedAt == nil }

    init(grantId: String, clientId: String = "", clientName: String = "", kind: AccountMCPClientKind,
         scopes: [String] = [AccountMCPScope.contextRead], createdAt: Date? = nil, lastUsedAt: Date? = nil, activeUseAt: Date? = nil, revokedAt: Date? = nil) {
        self.grantId = grantId; self.clientId = clientId; self.clientName = clientName; self.kind = kind
        self.scopes = scopes; self.createdAt = createdAt; self.lastUsedAt = lastUsedAt; self.activeUseAt = activeUseAt; self.revokedAt = revokedAt
    }

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case grantId, clientId, clientName, kind, scopes, createdAt, lastUsedAt, activeUseAt, revokedAt }
        let c = try decoder.container(keyedBy: Keys.self)
        grantId = try c.decode(String.self, forKey: .grantId)
        clientId = (try? c.decodeIfPresent(String.self, forKey: .clientId)) ?? ""
        clientName = (try? c.decodeIfPresent(String.self, forKey: .clientName)) ?? ""
        kind = AccountMCPClientKind(wire: try? c.decodeIfPresent(String.self, forKey: .kind))
        scopes = (try? c.decodeIfPresent([String].self, forKey: .scopes)) ?? []
        createdAt = accountDate(c, .createdAt)
        activeUseAt = accountDate(c, .activeUseAt)
        lastUsedAt = accountDate(c, .lastUsedAt)
        revokedAt = accountDate(c, .revokedAt)
    }

    /// The name shown in the list: the registered name when there is one,
    /// otherwise the client family.
    var displayName: String {
        let name = clientName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? kind.title : name
    }
}

/// A pending authorization the coordinator is holding for a client.
struct AccountMCPConsentRequest: Equatable, Decodable {
    let requestId: String
    let clientId: String
    let clientName: String
    let kind: AccountMCPClientKind
    let scopes: [String]
    let redirectHost: String
    let expiresAt: Date?
    let alreadyGranted: Bool

    init(requestId: String, clientId: String = "", clientName: String, kind: AccountMCPClientKind,
         scopes: [String] = [AccountMCPScope.contextRead], redirectHost: String = "127.0.0.1",
         expiresAt: Date? = nil, alreadyGranted: Bool = false) {
        self.requestId = requestId; self.clientId = clientId; self.clientName = clientName; self.kind = kind
        self.scopes = scopes; self.redirectHost = redirectHost; self.expiresAt = expiresAt; self.alreadyGranted = alreadyGranted
    }

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case requestId, clientId, clientName, kind, scopes, redirectHost, expiresAt, alreadyGranted }
        let c = try decoder.container(keyedBy: Keys.self)
        requestId = try c.decode(String.self, forKey: .requestId)
        clientId = (try? c.decodeIfPresent(String.self, forKey: .clientId)) ?? ""
        clientName = (try? c.decodeIfPresent(String.self, forKey: .clientName)) ?? ""
        kind = AccountMCPClientKind(wire: try? c.decodeIfPresent(String.self, forKey: .kind))
        scopes = (try? c.decodeIfPresent([String].self, forKey: .scopes)) ?? []
        redirectHost = (try? c.decodeIfPresent(String.self, forKey: .redirectHost)) ?? ""
        expiresAt = accountDate(c, .expiresAt)
        alreadyGranted = (try? c.decodeIfPresent(Bool.self, forKey: .alreadyGranted)) == true
    }

    var displayName: String {
        let name = clientName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? kind.title : name
    }

    /// A consent can be approved from the Mac only when the sheet can say
    /// exactly what it grants and where the answer goes.
    var isApprovable: Bool {
        AccountMCPScope.isExplainable(scopes) && AccountMCPConsentLink.isPlausibleRedirectHost(redirectHost)
    }

    func isExpired(now: Date = Date()) -> Bool { expiresAt.map { $0 <= now } ?? false }
}

/// `halle://mcp-consent?request=<id>`. A link opened from a web page only ever
/// shows the sheet; approving takes the person pressing "Allow" / "Permitir".
enum AccountMCPConsentLink {
    enum Route: Equatable {
        case consent(requestId: String)
        case broken
        case notMCPConsent
    }

    static func route(for url: URL) -> Route {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == "halle", c.host?.lowercased() == "mcp-consent" else {
            return .notMCPConsent
        }
        guard let id = requestId(from: url) else { return .broken }
        return .consent(requestId: id)
    }

    static func requestId(from url: URL) -> String? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == "halle", c.host?.lowercased() == "mcp-consent",
              c.path.isEmpty || c.path == "/", c.fragment == nil, c.user == nil, c.password == nil,
              let items = c.queryItems, items.count == 1, items[0].name == "request",
              let id = items[0].value,
              id.range(of: "^[A-Za-z0-9_-]{16,128}$", options: .regularExpression) != nil
        else { return nil }
        return id
    }

    private static let blockedRedirectSchemes: Set<String> = [
        "javascript", "data", "file", "vbscript", "about", "blob", "ftp", "mailto", "tel", "ssh"
    ]

    static func isLoopbackHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h.range(of: "^(127\\.0\\.0\\.1|localhost|\\[::1\\]|::1)(:[0-9]{1,5})?$",
                       options: .regularExpression) != nil
    }

    /// Loopback (any port), plain DNS name, single-label custom-scheme host (`callback`),
    /// or safe custom-scheme redirect URI (`halle-mcp://callback`, `cursor://...`, `vscode://...`);
    /// never userinfo, spaces, dangerous schemes, or raw `host/path` without a scheme.
    static func isPlausibleRedirectHost(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            return false
        }
        if trimmed.contains("://") {
            guard let c = URLComponents(string: trimmed),
                  c.user == nil, c.password == nil, c.fragment == nil,
                  let scheme = c.scheme?.lowercased(), !scheme.isEmpty,
                  !blockedRedirectSchemes.contains(scheme),
                  let parsedHost = c.host?.lowercased(), !parsedHost.isEmpty else {
                return false
            }
            if scheme == "http" {
                return isLoopbackHost(parsedHost)
            }
            if scheme == "https" {
                return isLoopbackHost(parsedHost) || isPlainDNSHost(parsedHost)
            }
            guard scheme.range(of: "^[a-z][a-z0-9+.-]{1,31}$", options: .regularExpression) != nil else {
                return false
            }
            return isLoopbackHost(parsedHost) || isPlainDNSHost(parsedHost) || isSingleLabelHost(parsedHost)
        }
        let h = trimmed.lowercased()
        if isLoopbackHost(h) { return true }
        return isPlainDNSHost(h) || isSingleLabelHost(h)
    }

    private static func isPlainDNSHost(_ h: String) -> Bool {
        h.range(of: "^[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?)+(:[0-9]{1,5})?$",
                options: .regularExpression) != nil
    }

    private static func isSingleLabelHost(_ h: String) -> Bool {
        h.range(of: "^[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?$",
                options: .regularExpression) != nil
    }
}

// MARK: - Discovery

/// RFC 9728 + RFC 8414 metadata, checked before the Mac offers the one-step
/// path. A coordinator whose metadata does not promise PKCE S256, public
/// clients and dynamic registration on its own origin gets the manual token
/// flow instead, never a half-working OAuth button.
struct MCPOAuthMetadata: Equatable {
    struct ProtectedResource: Decodable, Equatable {
        var resource: String
        var authorization_servers: [String]
        var scopes_supported: [String]?
    }

    struct AuthorizationServer: Decodable, Equatable {
        var issuer: String
        var authorization_endpoint: String
        var token_endpoint: String
        var registration_endpoint: String?
        var revocation_endpoint: String?
        var code_challenge_methods_supported: [String]?
        var token_endpoint_auth_methods_supported: [String]?
        var scopes_supported: [String]?
    }

    enum Problem: Error, Equatable {
        case resourceMismatch, foreignAuthorizationServer, issuerMismatch, foreignEndpoint
        case noS256, noPublicClients, noRegistration, missingScope
    }

    let resource: ProtectedResource
    let server: AuthorizationServer

    var supportsContextWrite: Bool {
        let scopes = Set((resource.scopes_supported ?? []) + (server.scopes_supported ?? []))
        return scopes.contains(AccountMCPScope.contextWrite)
    }

    static func validate(resource: ProtectedResource, server: AuthorizationServer, origin: URL) -> Result<MCPOAuthMetadata, Problem> {
        let base = trimmed(origin.absoluteString)
        guard trimmed(resource.resource) == AccountAgentSetup.endpoint(origin: origin) else { return .failure(.resourceMismatch) }
        guard resource.authorization_servers.map(trimmed).contains(base) else { return .failure(.foreignAuthorizationServer) }
        guard trimmed(server.issuer) == base else { return .failure(.issuerMismatch) }
        let endpoints = [server.authorization_endpoint, server.token_endpoint] + [server.registration_endpoint, server.revocation_endpoint].compactMap { $0 }
        guard endpoints.allSatisfy({ sameOrigin($0, base) }) else { return .failure(.foreignEndpoint) }
        guard server.code_challenge_methods_supported?.contains("S256") == true else { return .failure(.noS256) }
        guard server.token_endpoint_auth_methods_supported?.contains("none") == true else { return .failure(.noPublicClients) }
        guard server.registration_endpoint != nil else { return .failure(.noRegistration) }
        let scopes = Set((resource.scopes_supported ?? []) + (server.scopes_supported ?? []))
        guard scopes.contains(AccountMCPScope.contextRead) else { return .failure(.missingScope) }
        return .success(MCPOAuthMetadata(resource: resource, server: server))
    }

    static func discover(origin: URL, session: URLSession = AccountAPI.session) async throws -> MCPOAuthMetadata {
        func fetch<T: Decodable>(_ path: String, _ type: T.Type) async throws -> T {
            var request = URLRequest(url: origin.appendingPathComponent(path))
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw AccountAgendaError.invalidResponse
            }
            return try JSONDecoder().decode(type, from: data)
        }
        let resource = try await fetch(".well-known/oauth-protected-resource/mcp", ProtectedResource.self)
        let server = try await fetch(".well-known/oauth-authorization-server", AuthorizationServer.self)
        switch validate(resource: resource, server: server, origin: origin) {
        case .success(let metadata): return metadata
        case .failure: throw AccountAgendaError.invalidResponse
        }
    }

    private static func trimmed(_ s: String) -> String { s.hasSuffix("/") ? String(s.dropLast()) : s }

    private static func sameOrigin(_ endpoint: String, _ base: String) -> Bool {
        guard let url = URL(string: endpoint),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              url.user == nil,
              let b = URL(string: base),
              let bScheme = b.scheme?.lowercased(),
              let bHost = b.host?.lowercased(),
              scheme == bScheme,
              scheme == "https" || (scheme == "http" && AccountMCPConsentLink.isLoopbackHost(host)) else { return false }
        let defaultPort = scheme == "https" ? 443 : 80
        return host == bHost && (url.port ?? defaultPort) == (b.port ?? defaultPort)
    }
}

// MARK: - Client configuration (no secret)

/// What each client needs to find Imba Context. None of it carries a token:
/// the client obtains its own revocable credential through OAuth.
///
///   Claude Code  `claude mcp add --transport http --scope user <name> <url>`, then /mcp → Authenticate
///   Codex        `[mcp_servers.<name>] url = "<url>"` in ~/.codex/config.toml, then `codex mcp login <name>`
///   Antigravity  `mcpServers.<name>.serverUrl` in ~/.gemini/config/mcp_config.json; it authorizes on first use
enum AccountMCPOAuthSetup {
    static let serverName = AccountAgentSetup.serverName

    /// Only an origin that is safe on a shell line and in TOML/JSON strings.
    static func endpoint(origin: URL) -> String? {
        let url = AccountAgentSetup.endpoint(origin: origin)
        return url.range(of: "^(?:https://[A-Za-z0-9.-]+|http://(?:127\\.0\\.0\\.1|localhost|\\[::1\\]))(:[0-9]{1,5})?/mcp$", options: .regularExpression) != nil ? url : nil
    }

    static func claudeArguments(origin: URL) -> [String]? {
        endpoint(origin: origin).map { ["mcp", "add", "--transport", "http", "--scope", "user", serverName, $0] }
    }

    static func claudeCommand(origin: URL) -> String? {
        claudeArguments(origin: origin).map { (["claude"] + $0).joined(separator: " ") }
    }

    static let codexLoginArguments = ["mcp", "login", serverName, "--scopes", AccountMCPScope.contextRead]

    static func codexLoginArguments(supportsWrite: Bool) -> [String] {
        let scopeArg = supportsWrite
            ? "\(AccountMCPScope.contextRead),\(AccountMCPScope.contextWrite)"
            : AccountMCPScope.contextRead
        return ["mcp", "login", serverName, "--scopes", scopeArg]
    }

}

// MARK: - Account routes

extension AccountMCPConnector.Failure: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .unsafeOrigin:
            return PublicUICopy.text("This account’s address can’t be written into an AI tool’s settings safely.",
                                     "La dirección de esta cuenta no se puede escribir de forma segura en la configuración de la herramienta.")
        case .unreadableConfig(let path):
            return PublicUICopy.text("Check ~/\(path) in the client. An existing or unreadable configuration was left intact.",
                                     "Revisa ~/\(path) en el cliente. Se conservó la configuración existente o ilegible.")
        case .commandFailed(let command):
            return PublicUICopy.text("\(command) didn’t finish.", "\(command) no terminó.")
        }
    }
}

extension AccountAgendaModel {
    private func mcpPath(_ collection: String, _ id: String? = nil) throws -> String {
        guard let id else { return collection }
        guard let safe = Self.pathSafeID(id) else { throw AccountAgendaError.invalidResponse }
        return collection + "/" + safe
    }

    func mcpClientGrants() async throws -> [AccountMCPClientGrant] {
        guard let account, features.mcpOAuth else { throw AccountAgendaError.session }
        struct Listing: Decodable { var clients: [AccountMCPClientGrant] }
        return try await api(account.origin).json(Listing.self, "GET", try mcpPath("mcp-clients"),
                                                  token: account.credentials.token).clients
    }

    func revokeMCPClientGrant(grantId: String) async throws {
        guard let account, features.mcpOAuth else { throw AccountAgendaError.session }
        do {
            _ = try await api(account.origin).request("DELETE", try mcpPath("mcp-clients", grantId),
                                                      token: account.credentials.token)
        } catch AccountAgendaError.response(let status, _) where status == 404 || status == 410 {
            // Already gone: the client has no access, which is what was asked.
        }
    }

    func mcpConsentRequest(_ requestId: String) async throws -> AccountMCPConsentRequest {
        guard let account, !account.expired else { throw AccountAgendaError.session }
        let request = try await api(account.origin).json(AccountMCPConsentRequest.self, "GET",
                                                         try mcpPath("mcp-consents", requestId),
                                                         token: account.credentials.token)
        // The answer has to be about the request the link named.
        guard request.requestId == requestId else { throw AccountAgendaError.invalidResponse }
        return request
    }

    /// `approve` is refused locally for a scope or redirect the sheet could not explain.
    func decideMCPConsent(_ request: AccountMCPConsentRequest, approve: Bool) async throws {
        guard let account, !account.expired else { throw AccountAgendaError.session }
        if approve, !request.isApprovable { throw AccountAgendaError.invalidResponse }
        _ = try await api(account.origin).request("POST", try mcpPath("mcp-consents", request.requestId),
                                                  token: account.credentials.token,
                                                  body: ["decision": approve ? "approve" : "deny"])
    }
}
