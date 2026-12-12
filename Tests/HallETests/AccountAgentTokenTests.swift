import Foundation
import Testing
@testable import HallE

enum AccountAgentTestFixture {
    // Deliberately shorter than the server's 43-character suffix and never minted.
    static let token = "halle_at_" + String(repeating: "x", count: 14)
}

/// The three setup snippets are the whole point of S7a: a user pastes them
/// unread into a shell or a config file. Their exact bytes are asserted here
/// against each tool's documentation (read 2026-12-04):
///
///   Claude Code  https://code.claude.com/docs/en/mcp
///   Codex        https://learn.chatgpt.com/docs/extend/mcp
///   Antigravity  https://antigravity.google/docs/mcp
@Suite("Agent tokens and AI setup")
struct AccountAgentTokenTests {
    private let origin = URL(string: "https://halle.example.invalid")!
    private let token = AccountAgentTestFixture.token

    @Test func claudeCodeGetsTheDocumentedAddCommand() throws {
        let text = try #require(AccountAgentSetup.text(for: .claudeCode, origin: origin, token: token))
        #expect(text == #"claude mcp add --transport http Imba-Context https://halle.example.invalid/mcp --header "Authorization: Bearer \#(token)""#)
        // One line: a shell command the user pastes whole.
        #expect(!text.contains("\n"))
    }

    @Test func codexGetsAMcpServersBlockWithAStaticAuthorizationHeader() throws {
        let text = try #require(AccountAgentSetup.text(for: .codex, origin: origin, token: token))
        #expect(text == """
        [mcp_servers.Imba-Context]
        url = "https://halle.example.invalid/mcp"
        http_headers = { "Authorization" = "Bearer \(token)" }
        """)
        // TOML uses `=` inside an inline table and quotes both sides.
        #expect(text.contains(#"http_headers = { "Authorization" = "Bearer "#))
        // `url`, not `serverUrl`: that is Antigravity's spelling, not Codex's.
        #expect(!text.contains("serverUrl"))
    }

    @Test func codexEnvironmentRegistrationContainsNoBearerOrShellMetacharacters() throws {
        let command = try #require(AccountAgentSetup.codexEnvironmentCommand(origin: origin))
        #expect(command == "codex mcp add Imba-Context --url https://halle.example.invalid/mcp --bearer-token-env-var HALLE_MCP_TOKEN")
        #expect(!command.contains(token))
        #expect(AccountAgentSetup.codexEnvironmentCommand(origin: URL(string: "https://a.invalid/path?x=1")!) == nil)
        #expect(AccountAgentSetup.text(for: .claudeCode, origin: URL(string: "https://a.invalid/$(id)")!, token: token) == nil)
    }

    @Test func antigravityGetsServerUrlAndAHeadersObject() throws {
        let text = try #require(AccountAgentSetup.text(for: .antigravity, origin: origin, token: token))
        let parsed = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        let servers = try #require(parsed?["mcpServers"] as? [String: Any])
        let halle = try #require(servers["Imba-Context"] as? [String: Any])
        // Remote servers must use `serverUrl`; `url` and `httpUrl` are not
        // accepted for them, so sending either would silently not connect.
        #expect(halle["serverUrl"] as? String == "https://halle.example.invalid/mcp")
        #expect(halle["url"] == nil && halle["httpUrl"] == nil)
        #expect((halle["headers"] as? [String: String])?["Authorization"] == "Bearer " + token)
        // Written to be read and edited by hand in a config file.
        #expect(text.contains("\n"))
        // A JSON-escaped slash would still parse but reads as a mistake.
        #expect(!text.contains("\\/"))
    }

    @Test func theEndpointIsTheOriginPlusMcpWithoutADoubledSlash() {
        #expect(AccountAgentSetup.endpoint(origin: URL(string: "https://a.invalid")!) == "https://a.invalid/mcp")
        #expect(AccountAgentSetup.endpoint(origin: URL(string: "https://a.invalid/")!) == "https://a.invalid/mcp")
    }

    @Test func aTokenThatIsNotTheContractsShapeBuildsNoSnippet() {
        // The token is pasted into a shell command, a TOML file and a JSON
        // file. Rather than escape it three ways, anything outside the
        // contract's alphabet produces nothing at all.
        for bad in [#"halle_at_"; rm -rf /"#,
                    #"halle_at_a" } ; evil = ""#,
                    "halle_at_a\nb",
                    "nope_at_abcdefgh",
                    "halle_at_short",
                    ""] {
            for tool in AccountAgentTool.allCases {
                #expect(AccountAgentSetup.text(for: tool, origin: origin, token: bad) == nil,
                        "built \(tool.rawValue) for \(bad)")
            }
        }
    }

    @Test func aCreatedTokenIsRefusedUnlessItMatchesTheContract() throws {
        func creation(_ token: String) throws -> AccountAgentTokenCreation {
            let json = #"{"tokenId":"t1","token":"\#(token)","label":"Claude Code","createdAt":1796378400000}"#
            return try JSONDecoder().decode(AccountAgentTokenCreation.self, from: Data(json.utf8))
        }
        let good = try creation(token)
        #expect(good.tokenId == "t1" && good.label == "Claude Code")
        #expect(good.createdAt == Date(timeIntervalSince1970: 1_796_378_400))
        #expect(throws: (any Error).self) { _ = try creation("not-a-halle-token") }
    }

    @Test func listedTokensDecodeTheirLastUseFromEitherTimestampShape() throws {
        func token(_ json: String) throws -> AccountAgentToken {
            try JSONDecoder().decode(AccountAgentToken.self, from: Data(json.utf8))
        }
        let never = try token(#"{"tokenId":"t1","label":"Codex","createdAt":1796378400000}"#)
        #expect(never.lastUsedAt == nil && never.isActive)
        let used = try token(#"{"tokenId":"t2","label":"x","lastUsedAt":"2026-12-04T10:00:00Z"}"#)
        #expect(used.lastUsedAt == Date(timeIntervalSince1970: 1_796_378_400))
        let revoked = try token(#"{"tokenId":"t3","label":"x","revokedAt":1796378400000}"#)
        #expect(!revoked.isActive)
        // A service that sends no label is not a decoding failure.
        let unnamed = try token(#"{"tokenId":"t4"}"#)
        #expect(unnamed.label.isEmpty)
    }

    @Test @MainActor func theProposedLabelNamesThisMacWhenItHasAName() {
        PublicUICopy.$languageOverride.withValue("es") {
            #expect(AccountAgendaModel.defaultAgentTokenLabel(macName: "MacBook de Gabriel")
                    == "Claude Code en MacBook de Gabriel")
            #expect(AccountAgendaModel.defaultAgentTokenLabel(macName: nil) == "Claude Code en este Mac")
            #expect(AccountAgendaModel.defaultAgentTokenLabel(macName: "   ") == "Claude Code en este Mac")
        }
        PublicUICopy.$languageOverride.withValue("en") {
            #expect(AccountAgendaModel.defaultAgentTokenLabel(macName: "Studio") == "Claude Code on Studio")
        }
    }
}
