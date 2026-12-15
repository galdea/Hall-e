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

/// The one scope the coordinator issues. A consent for anything else is not
/// approved from the Mac, because the sheet could not say what it grants.
enum AccountMCPScope {
    static let contextRead = "context:read"
    static let known: Set<String> = [contextRead]

    static func isExplainable(_ scopes: [String]) -> Bool {
        !scopes.isEmpty && Set(scopes).isSubset(of: known)
    }

    static var explanation: String {
        PublicUICopy.text("Read-only access to your meetings, projects, and transcripts.",
                          "Acceso de solo lectura a tus reuniones, proyectos y transcripciones.")
    }

    static var detailExplanation: String {
        PublicUICopy.text("It can’t record, edit, share, or delete anything.",
                          "No puede grabar, editar, compartir ni borrar nada.")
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
    let revokedAt: Date?

    var id: String { grantId }
    var isActive: Bool { revokedAt == nil }

    init(grantId: String, clientId: String = "", clientName: String = "", kind: AccountMCPClientKind,
         scopes: [String] = [AccountMCPScope.contextRead], createdAt: Date? = nil, lastUsedAt: Date? = nil, revokedAt: Date? = nil) {
        self.grantId = grantId; self.clientId = clientId; self.clientName = clientName; self.kind = kind
        self.scopes = scopes; self.createdAt = createdAt; self.lastUsedAt = lastUsedAt; self.revokedAt = revokedAt
    }

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case grantId, clientId, clientName, kind, scopes, createdAt, lastUsedAt, revokedAt }
        let c = try decoder.container(keyedBy: Keys.self)
        grantId = try c.decode(String.self, forKey: .grantId)
        clientId = (try? c.decodeIfPresent(String.self, forKey: .clientId)) ?? ""
        clientName = (try? c.decodeIfPresent(String.self, forKey: .clientName)) ?? ""
        kind = AccountMCPClientKind(wire: try? c.decodeIfPresent(String.self, forKey: .kind))
        scopes = (try? c.decodeIfPresent([String].self, forKey: .scopes)) ?? []
        createdAt = accountDate(c, .createdAt)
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

    /// Loopback (any port) or a plain DNS name (optional port); never userinfo, paths or spaces.
    static func isPlausibleRedirectHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h.range(of: "^(127\\.0\\.0\\.1|localhost|\\[::1\\]|::1)(:[0-9]{1,5})?$",
                   options: .regularExpression) != nil {
            return true
        }
        return h.range(of: "^[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?)+(:[0-9]{1,5})?$",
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
        guard let url = URL(string: endpoint), url.scheme == "https", url.user == nil,
              let b = URL(string: base) else { return false }
        return url.host?.lowercased() == b.host?.lowercased() && (url.port ?? 443) == (b.port ?? 443)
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
        return url.range(of: "^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/mcp$", options: .regularExpression) != nil ? url : nil
    }

    static func claudeArguments(origin: URL) -> [String]? {
        endpoint(origin: origin).map { ["mcp", "add", "--transport", "http", "--scope", "user", serverName, $0] }
    }

    static func claudeCommand(origin: URL) -> String? {
        claudeArguments(origin: origin).map { (["claude"] + $0).joined(separator: " ") }
    }

    static let codexLoginArguments = ["mcp", "login", serverName]
    static var codexLoginCommand: String { (["codex"] + codexLoginArguments).joined(separator: " ") }

    /// Replaces any `[mcp_servers.Imba-Context]` table (and its sub-tables,
    /// such as a legacy static `http_headers` bearer) with a URL-only table.
    /// Every other line is kept byte for byte.
    static func codexConfig(merging existing: String?, origin: URL) -> String? {
        guard let url = endpoint(origin: origin) else { return nil }
        let headers = ["[mcp_servers.\(serverName)]", "[mcp_servers.\"\(serverName)\"]"]
        let subPrefixes = ["[mcp_servers.\(serverName).", "[mcp_servers.\"\(serverName)\"."]
        var kept: [String] = []
        var skipping = false
        for line in (existing ?? "").components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[") {
                let header = t.components(separatedBy: "#")[0].trimmingCharacters(in: .whitespaces)
                skipping = headers.contains(header) || subPrefixes.contains { header.hasPrefix($0) }
            }
            if !skipping { kept.append(line) }
        }
        while let last = kept.last, last.trimmingCharacters(in: .whitespaces).isEmpty { kept.removeLast() }
        let block = "[mcp_servers.\(serverName)]\nurl = \"\(url)\"\n"
        return kept.isEmpty ? block : kept.joined(separator: "\n") + "\n\n" + block
    }

    enum MergeError: Error, Equatable { case unreadableExistingConfig }

    /// Sets `mcpServers.Imba-Context = {serverUrl}` and keeps every other
    /// server. A file that is not a JSON object is left alone rather than
    /// overwritten: it is somebody's configuration.
    static func antigravityConfig(merging existing: Data?, origin: URL) throws -> Data? {
        guard let url = endpoint(origin: origin) else { return nil }
        var root: [String: Any] = [:]
        if let existing, !existing.allSatisfy({ [0x20, 0x0a, 0x0d, 0x09].contains($0) }) {
            guard let object = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] else {
                throw MergeError.unreadableExistingConfig
            }
            root = object
        }
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        servers[serverName] = ["serverUrl": url]
        root["mcpServers"] = servers
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
}

// MARK: - Connecting a client

/// Writes one client's entry after the person pressed "Conectar". File and
/// process access are injected so tests never touch a real home directory.
struct AccountMCPConnector {
    enum Outcome: Equatable {
        /// Config written; the client asks for authorization on first use (or the login was started).
        case configured(nextStep: String)
        /// The Mac could not write it (sandbox, missing CLI): this text is for the person to run.
        case manual(command: String, nextStep: String)
    }

    enum Failure: Error, Equatable { case unsafeOrigin, unreadableConfig(String), writeFailed(String), commandFailed(String) }

    var home: URL
    var sandboxed: Bool
    var readFile: (URL) -> Data?
    var writeFile: (Data, URL) throws -> Void
    /// Runs an executable with arguments and returns its exit status.
    var run: (String, [String]) async -> Int32
    /// Starts a long-running process (the Codex login waits for the browser) without waiting.
    var launch: (String, [String]) -> Void

    static func live() -> AccountMCPConnector {
        AccountMCPConnector(
            home: FileManager.default.homeDirectoryForCurrentUser,
            sandboxed: ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil,
            readFile: { try? Data(contentsOf: $0) },
            writeFile: { data, url in
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            },
            run: { path, arguments in
                await withCheckedContinuation { continuation in
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: path)
                    process.arguments = arguments
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                    do { try process.run() } catch { continuation.resume(returning: -1) }
                }
            },
            launch: { path, arguments in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try? process.run()
            })
    }

    /// A CLI the Mac may run: a real command-line binary, never the GUI
    /// executable inside an .app bundle.
    static func runnableCLI(_ path: String?) -> String? {
        guard let path, path.hasPrefix("/"), !path.contains(".app/") else { return nil }
        return path
    }

    func connect(_ kind: AccountMCPClientKind, origin: URL, executablePath: String?) async throws -> Outcome {
        guard AccountMCPOAuthSetup.endpoint(origin: origin) != nil else { throw Failure.unsafeOrigin }
        switch kind {
        case .antigravity:
            let file = home.appendingPathComponent(".gemini/config/mcp_config.json")
            let next = PublicUICopy.text("Open Antigravity. The first time it uses Imba Context it asks you to authorize it.",
                                         "Abre Antigravity. La primera vez que use Imba Context te pedirá autorizarlo.")
            let data: Data?
            do { data = try AccountMCPOAuthSetup.antigravityConfig(merging: readFile(file), origin: origin) }
            catch { throw Failure.unreadableConfig(file.path) }
            guard let data else { throw Failure.unsafeOrigin }
            if sandboxed { return .manual(command: String(decoding: data, as: UTF8.self), nextStep: next) }
            do { try writeFile(data, file) } catch { throw Failure.writeFailed(file.path) }
            return .configured(nextStep: next)

        case .codex:
            let file = home.appendingPathComponent(".codex/config.toml")
            let existing = readFile(file).map { String(decoding: $0, as: UTF8.self) }
            guard let merged = AccountMCPOAuthSetup.codexConfig(merging: existing, origin: origin) else { throw Failure.unsafeOrigin }
            let next = PublicUICopy.text("Your browser opens to authorize Codex. If it doesn’t, run \(AccountMCPOAuthSetup.codexLoginCommand) in Terminal.",
                                         "Se abrirá el navegador para autorizar Codex. Si no se abre, ejecuta \(AccountMCPOAuthSetup.codexLoginCommand) en Terminal.")
            if sandboxed {
                return .manual(command: AccountMCPOAuthSetup.codexLoginCommand,
                               nextStep: PublicUICopy.text("Add Imba Context to ~/.codex/config.toml, then run this in Terminal.",
                                                           "Agrega Imba Context a ~/.codex/config.toml y ejecuta esto en Terminal."))
            }
            do { try writeFile(Data(merged.utf8), file) } catch { throw Failure.writeFailed(file.path) }
            guard let cli = Self.runnableCLI(executablePath) else {
                return .manual(command: AccountMCPOAuthSetup.codexLoginCommand,
                               nextStep: PublicUICopy.text("Run this in Terminal to authorize Codex.",
                                                           "Ejecuta esto en Terminal para autorizar Codex."))
            }
            launch(cli, AccountMCPOAuthSetup.codexLoginArguments)
            return .configured(nextStep: next)

        case .claude:
            guard let arguments = AccountMCPOAuthSetup.claudeArguments(origin: origin),
                  let command = AccountMCPOAuthSetup.claudeCommand(origin: origin) else { throw Failure.unsafeOrigin }
            let next = PublicUICopy.text("In Claude Code, type /mcp, choose Imba-Context and press Authenticate.",
                                         "En Claude Code, escribe /mcp, elige Imba-Context y pulsa Authenticate.")
            guard !sandboxed, let cli = Self.runnableCLI(executablePath) else {
                return .manual(command: command, nextStep: next)
            }
            // A legacy entry with a static bearer header would shadow OAuth; replace it.
            _ = await run(cli, ["mcp", "remove", "--scope", "user", AccountMCPOAuthSetup.serverName])
            let status = await run(cli, arguments)
            guard status == 0 else { return .manual(command: command, nextStep: next) }
            return .configured(nextStep: next)

        case .other:
            throw Failure.unsafeOrigin
        }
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
            return PublicUICopy.text("\(path) isn’t valid JSON, so Imba Context left it untouched. Fix it or add the entry by hand.",
                                     "\(path) no es JSON válido, así que Imba Context no lo modificó. Corrígelo o agrega la entrada a mano.")
        case .writeFailed(let path):
            return PublicUICopy.text("Imba Context couldn’t write \(path).", "Imba Context no pudo escribir \(path).")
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
