import Foundation

// "Conectar IA" (ADR 0012, S7a): a read-only agent token, and one paste per
// tool that points it at `{origin}/mcp`.
//
//   POST   /account/v1/agent-tokens {label} → {tokenId, token, label, createdAt}
//   GET    /account/v1/agent-tokens
//   DELETE /account/v1/agent-tokens/{id}
//
// The token is shown once and never stored by Imba-Context: it goes to the clipboard
// inside the command the tool needs, and the tool's own config file is where it
// comes to rest. Revoking is immediate, which is why the list matters more than
// keeping a copy would.
//
// The three snippets are written from each tool's current documentation, read
// 2026-12-04. Nothing here is guessed from another tool's shape:
//
//   Claude Code   `claude mcp add --transport http <name> <url> --header "Authorization: Bearer …"`
//                 https://code.claude.com/docs/en/mcp
//   Codex         ~/.codex/config.toml, `[mcp_servers.<name>]` with `url` and
//                 `http_headers` ("Map of header names to static values")
//                 https://learn.chatgpt.com/docs/extend/mcp  (developers.openai.com/codex/mcp redirects here)
//   Antigravity   ~/.gemini/config/mcp_config.json, `mcpServers.<name>` with
//                 `serverUrl` and `headers`; remote servers must use `serverUrl`,
//                 not `url` or `httpUrl`
//                 https://antigravity.google/docs/mcp

/// One agent token as the service lists it. The secret itself appears only in
/// the answer to the POST, never here.
struct AccountAgentToken: Equatable, Identifiable, Decodable {
    let tokenId: String
    let label: String
    let createdAt: Date?
    let lastUsedAt: Date?
    let revokedAt: Date?

    var id: String { tokenId }

    init(tokenId: String, label: String, createdAt: Date? = nil, lastUsedAt: Date? = nil, revokedAt: Date? = nil) {
        self.tokenId = tokenId
        self.label = label
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.revokedAt = revokedAt
    }

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case tokenId, label, createdAt, lastUsedAt, revokedAt }
        let c = try decoder.container(keyedBy: Keys.self)
        tokenId = try c.decode(String.self, forKey: .tokenId)
        label = (try? c.decodeIfPresent(String.self, forKey: .label)) ?? ""
        createdAt = Self.date(c, .createdAt)
        lastUsedAt = Self.date(c, .lastUsedAt)
        revokedAt = Self.date(c, .revokedAt)
    }

    /// ISO-8601 or Unix milliseconds, like every other timestamp in this API.
    private static func date<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Date? {
        if let text = try? c.decodeIfPresent(String.self, forKey: key) { return AccountMeeting.date(text) }
        guard let milliseconds = try? c.decodeIfPresent(Double.self, forKey: key),
              milliseconds.isFinite, milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1_000)
    }

    var isActive: Bool { revokedAt == nil }
}

/// The one-time answer to creating a token.
struct AccountAgentTokenCreation: Decodable {
    let tokenId: String
    let token: String
    let label: String
    let createdAt: Date?

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case tokenId, token, label, createdAt }
        let c = try decoder.container(keyedBy: Keys.self)
        tokenId = try c.decode(String.self, forKey: .tokenId)
        token = try c.decode(String.self, forKey: .token)
        label = (try? c.decodeIfPresent(String.self, forKey: .label)) ?? ""
        if let text = try? c.decodeIfPresent(String.self, forKey: .createdAt) {
            createdAt = AccountMeeting.date(text)
        } else if let milliseconds = try? c.decodeIfPresent(Double.self, forKey: .createdAt), milliseconds > 0 {
            createdAt = Date(timeIntervalSince1970: milliseconds / 1_000)
        } else {
            createdAt = nil
        }
        // A token reaches a shell command, a TOML file and a JSON file. Rather
        // than escape it three ways, refuse anything that is not the alphabet
        // the contract gives (`halle_at_…`), so no snippet can be malformed and
        // nothing can be smuggled into a command line.
        guard token.range(of: "^halle_at_[A-Za-z0-9_-]{8,256}$", options: .regularExpression) != nil else {
            throw AccountAgendaError.invalidResponse
        }
    }
}

/// The AI tools Imba-Context can be connected to in one paste.
enum AccountAgentTool: String, CaseIterable, Identifiable {
    case claudeCode
    case codex
    case antigravity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    /// What the copied text is, so the user knows where it goes.
    var instruction: String {
        switch self {
        case .claudeCode:
            return PublicUICopy.text("This command exposes the token in process arguments, shell history and the client configuration. Copy and run it only if you accept that storage.",
                                     "Este comando expone el token en los argumentos del proceso, el historial de la terminal y la configuración del cliente. Cópialo y ejecútalo solo si aceptas ese almacenamiento.")
        case .codex:
            return PublicUICopy.text("Add this to ~/.codex/config.toml. The token is stored in that file.",
                                     "Agrega esto a ~/.codex/config.toml. El token queda guardado en ese archivo.")
        case .antigravity:
            return PublicUICopy.text("Add this to ~/.gemini/config/mcp_config.json. The token is stored in that file.",
                                     "Agrega esto a ~/.gemini/config/mcp_config.json. El token queda guardado en ese archivo.")
        }
    }

    var copyTitle: String {
        switch self {
        case .claudeCode: return PublicUICopy.text("Copy command", "Copiar comando")
        case .codex, .antigravity: return PublicUICopy.text("Copy snippet", "Copiar configuración")
        }
    }
}

/// Builds each tool's setup text. Pure, so the exact bytes a user pastes into a
/// shell or a config file can be tested rather than eyeballed.
enum AccountAgentSetup {
    /// The server name the three tools file Imba-Context under.
    static let serverName = "Imba-Context"

    /// `{origin}/mcp`, with no trailing slash doubled.
    static func endpoint(origin: URL) -> String {
        origin.absoluteString.hasSuffix("/") ? origin.absoluteString + "mcp" : origin.absoluteString + "/mcp"
    }

    /// The command contains no secret. The user supplies the token to the shell separately.
    static func codexEnvironmentCommand(origin: URL) -> String? {
        let url = endpoint(origin: origin)
        guard url.range(of: "^(?:https://[A-Za-z0-9.-]+|http://(?:127\\.0\\.0\\.1|localhost|\\[::1\\]))(?::[0-9]+)?/mcp$", options: .regularExpression) != nil else { return nil }
        return "codex mcp add \(serverName) --url \(url) --bearer-token-env-var HALLE_MCP_TOKEN"
    }

    /// `nil` when the token is not the shape the contract promises, so a
    /// malformed secret never reaches a shell command.
    static func text(for tool: AccountAgentTool, origin: URL, token: String) -> String? {
        guard token.range(of: "^halle_at_[A-Za-z0-9_-]{8,256}$", options: .regularExpression) != nil else { return nil }
        let url = endpoint(origin: origin)
        // The Claude command is pasted into a shell; reject shell metacharacters in the origin.
        guard url.range(of: "^(?:https://|http://(?:127\\.0\\.0\\.1|localhost|\\[::1\\]))[A-Za-z0-9._~:/%=-]+$", options: .regularExpression) != nil
        else { return nil }
        switch tool {
        case .claudeCode:
            return #"claude mcp add --transport http \#(serverName) \#(url) --header "Authorization: Bearer \#(token)""#
        case .codex:
            // `http_headers` is documented as a map of header names to static
            // values, and `auth` as what is tried "after configured bearer
            // tokens and authorization headers".
            return """
            [mcp_servers.\(serverName)]
            url = "\(url)"
            http_headers = { "Authorization" = "Bearer \(token)" }
            """
        case .antigravity:
            // Remote servers must use `serverUrl`; `url` and `httpUrl` are not
            // accepted for them.
            let object: [String: Any] = ["mcpServers": [serverName: [
                "serverUrl": url,
                "headers": ["Authorization": "Bearer " + token],
            ]]]
            guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                         options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

extension AccountAgendaModel {
    private func agentTokensPath(_ tokenId: String? = nil) throws -> String {
        guard let tokenId else { return "agent-tokens" }
        guard let safe = Self.pathSafeID(tokenId) else { throw AccountAgendaError.invalidResponse }
        return "agent-tokens/" + safe
    }

    /// The label a new token is proposed with. The Mac's name comes from
    /// `SCDynamicStoreCopyComputerName`, which can wait on `configd`, so it is
    /// read off the main actor by `AccountAgentTokensSection`.
    static func defaultAgentTokenLabel(macName: String?) -> String {
        let name = macName?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty else {
            return PublicUICopy.text("Claude Code on this Mac", "Claude Code en este Mac")
        }
        return PublicUICopy.text("Claude Code on \(name)", "Claude Code en \(name)")
    }

    func agentTokens() async throws -> [AccountAgentToken] {
        guard let account, features.mcp else { throw AccountAgendaError.session }
        struct Listing: Decodable { var tokens: [AccountAgentToken] }
        return try await api(account.origin).json(Listing.self, "GET", try agentTokensPath(),
                                                  token: account.credentials.token).tokens
    }

    func createAgentToken(label: String) async throws -> AccountAgentTokenCreation {
        guard let account, features.mcp else { throw AccountAgendaError.session }
        let clean = label.trimmingCharacters(in: .whitespacesAndNewlines)
        // 80 is the service's own limit (`tokenLabel`); a longer one comes back
        // as `invalid_label` after a pointless round trip.
        guard !clean.isEmpty, clean.count <= 80,
              clean.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw AccountAgendaError.invalidResponse
        }
        return try await api(account.origin).json(AccountAgentTokenCreation.self, "POST", try agentTokensPath(),
                                                  token: account.credentials.token, body: ["label": clean])
    }

    func revokeAgentToken(tokenId: String) async throws {
        guard let account, features.mcp else { throw AccountAgendaError.session }
        do {
            _ = try await api(account.origin).request("DELETE", try agentTokensPath(tokenId),
                                                      token: account.credentials.token)
        } catch AccountAgendaError.response(let status, _) where status == 404 || status == 410 {
            // Already revoked. The token is dead, which is what was asked for.
        }
    }
}
