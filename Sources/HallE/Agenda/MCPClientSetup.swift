import Foundation

enum MCPRegistration: Equatable {
    case missing, configured, conflict

    static func inspect(_ data: Data?, kind: AccountMCPClientKind, endpoint: String) -> Self {
        guard let data else { return .missing }
        let name = AccountMCPOAuthSetup.serverName
        if kind == .codex {
            // Recognize only plain URL tables. Let Codex handle TOML itself, including
            // dotted keys, legacy bearer headers and nonstandard representations.
            guard let text = String(data: data, encoding: .utf8) else { return .conflict }
            let lines = text.components(separatedBy: .newlines).map {
                $0.components(separatedBy: "#")[0].trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
            let headers = ["[mcp_servers.\(name)]", "[mcp_servers.\"\(name)\"]", "[mcp_servers.'\(name)']"]
            guard let start = lines.firstIndex(where: headers.contains) else {
                return text.localizedCaseInsensitiveContains(name) || text.contains(endpoint) ? .conflict : .missing
            }
            let body = lines.dropFirst(start + 1).prefix { !$0.hasPrefix("[") }
            let fields = body.map { line in
                line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "=")
            }
            guard fields.contains("url=\"\(endpoint)\"") || fields.contains("url='\(endpoint)'"),
                  fields.filter({ $0.hasPrefix("url=") }).count == 1,
                  fields.allSatisfy({ $0.hasPrefix("url=") || $0 == "enabled=true" || $0 == "scopes=[\"context:read\"]" }),
                  lines.filter({ $0.hasPrefix("[") && $0.contains(name) }).count == 1 else { return .conflict }
            return .configured
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .conflict }
        guard let value = root["mcpServers"] else { return .missing }
        guard let servers = value as? [String: Any] else { return .conflict }
        let key = kind == .claude ? "url" : "serverUrl"
        guard let entry = servers[name] else {
            return servers.values.contains { ($0 as? [String: Any])?[key] as? String == endpoint } ? .conflict : .missing
        }
        guard let server = entry as? [String: Any], server[key] as? String == endpoint,
              server["disabled"] as? Bool != true,
              Set(server.keys).isSubset(of: [key, "type", "disabled"]),
              server["type"] == nil || server["type"] as? String == "http" else { return .conflict }
        return .configured
    }
}

extension AccountMCPClientKind {
    var command: String { self == .antigravity ? "agy" : rawValue }
    var configPath: String {
        switch self {
        case .codex: return ".codex/config.toml"
        case .antigravity: return ".gemini/config/mcp_config.json"
        case .claude: return ".claude.json"
        case .other: return ""
        }
    }

    var instructions: String {
        switch self {
        case .codex: return PublicUICopy.text("Authorize in your browser. If needed, run codex mcp login Imba-Context.",
                                               "Autoriza en el navegador. Si hace falta, ejecuta codex mcp login Imba-Context.")
        case .antigravity: return PublicUICopy.text("Open /mcp in Antigravity and authorize Imba-Context.",
                                                    "Abre /mcp en Antigravity y autoriza Imba-Context.")
        case .claude: return PublicUICopy.text("In Claude Code, open /mcp → Imba-Context → Authenticate.",
                                               "En Claude Code, abre /mcp → Imba-Context → Authenticate.")
        case .other: return ""
        }
    }
}

/// Only the client's own CLI may register a URL. Never remove another entry or
/// export the user's client configuration to a clipboard, process or log.
struct AccountMCPConnector {
    enum Outcome: Equatable {
        case configured(nextStep: String)
        case manual(command: String, nextStep: String)
    }
    enum Failure: Error, Equatable { case unsafeOrigin, unreadableConfig(String), commandFailed(String) }

    var home: URL
    var sandboxed: Bool
    var readFile: (URL) throws -> Data?
    var run: (String, [String]) async -> Int32
    var alternateProfiles: Set<String> = []

    static func live() -> Self {
        Self(home: FileManager.default.homeDirectoryForCurrentUser,
             sandboxed: ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil,
             readFile: { url in
                 do { return try Data(contentsOf: url) }
                 catch CocoaError.fileReadNoSuchFile { return nil }
             },
             run: { path, arguments in
                 await withCheckedContinuation { continuation in
                     let process = Process()
                     process.executableURL = URL(fileURLWithPath: path)
                     process.arguments = arguments
                     process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                     process.standardInput = FileHandle.nullDevice
                     process.standardOutput = FileHandle.nullDevice
                     process.standardError = FileHandle.nullDevice
                     process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                     do {
                         try process.run()
                         DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
                             if process.isRunning { process.terminate() }
                         }
                     } catch { continuation.resume(returning: -1) }
                 }
             }, alternateProfiles: Set(["CODEX_HOME", "CLAUDE_CONFIG_DIR", "GEMINI_CLI_HOME"].filter {
                 !(ProcessInfo.processInfo.environment[$0] ?? "").isEmpty
             }))
    }

    func registration(_ kind: AccountMCPClientKind, origin: URL) -> MCPRegistration {
        guard let endpoint = AccountMCPOAuthSetup.endpoint(origin: origin), kind != .other else { return .conflict }
        if sandboxed { return .missing }
        let overrideKey: String
        switch kind {
        case .codex: overrideKey = "CODEX_HOME"
        case .claude: overrideKey = "CLAUDE_CONFIG_DIR"
        case .antigravity: overrideKey = "GEMINI_CLI_HOME"
        case .other: return .conflict
        }
        // An alternate profile may point at a different account or a shared config.
        guard !alternateProfiles.contains(overrideKey) else { return .conflict }
        do {
            return try .inspect(readFile(home.appendingPathComponent(kind.configPath)), kind: kind, endpoint: endpoint)
        } catch { return .conflict }
    }

    func connect(_ kind: AccountMCPClientKind, origin: URL, executablePath: String?) async throws -> Outcome {
        guard let endpoint = AccountMCPOAuthSetup.endpoint(origin: origin) else { throw Failure.unsafeOrigin }
        let name = AccountMCPOAuthSetup.serverName
        let registration = registration(kind, origin: origin)
        guard registration != .conflict else { throw Failure.unreadableConfig(kind.configPath) }
        let args: [String]
        switch kind {
        case .codex:
            args = registration == .configured ? AccountMCPOAuthSetup.codexLoginArguments : ["mcp", "add", name, "--url", endpoint]
        case .claude:
            guard let add = AccountMCPOAuthSetup.claudeArguments(origin: origin) else { throw Failure.unsafeOrigin }
            args = add
        case .antigravity: args = ["mcp", "add", name, endpoint]
        case .other: throw Failure.unsafeOrigin
        }
        if registration == .configured && kind != .codex { return .configured(nextStep: kind.instructions) }
        let command = ([kind.command] + args).joined(separator: " ")
        guard !sandboxed, let path = executablePath, path.hasPrefix("/"),
              URL(fileURLWithPath: path).lastPathComponent == kind.command else {
            if kind == .antigravity && executablePath == nil {
                let entry = #""Imba-Context": {"serverUrl":"\#(endpoint)"}"#
                return .manual(command: entry, nextStep: PublicUICopy.text(
                    "Antigravity → MCP → Manage servers → View raw config. Add the entry under mcpServers, then authorize.",
                    "Antigravity → MCP → Manage servers → View raw config. Agrega la entrada en mcpServers y autoriza."))
            }
            return .manual(command: command, nextStep: kind.instructions)
        }
        guard await run(path, args) == 0 else { throw Failure.commandFailed(command) }
        return .configured(nextStep: kind.instructions)
    }
}
