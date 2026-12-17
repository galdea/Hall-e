import EventKit
import Foundation

/// Normalized lifecycle states across local and remote source adapters.
enum DiscoveredSourceState: String, Codable, Equatable, Sendable {
    case detected
    case requiresPermission = "requires_permission"
    case ready
    case denied
    case expired
    case offline
    case partialCoverage = "partial_coverage"
}

/// Declared adapter capabilities; local sources do not require MCP or remote OAuth.
struct SourceCapabilities: Codable, Equatable, Sendable {
    var read: Bool
    var write: Bool
    var background: Bool
    var backfill: Bool
    var deviceLocal: Bool

    static let readOnlyDeviceLocal = SourceCapabilities(
        read: true,
        write: false,
        background: false,
        backfill: true,
        deviceLocal: true
    )
}

/// Safe metadata-only representation of a source binding. Never stores credentials or raw tokens.
struct SourceBindingSummary: Codable, Equatable, Sendable {
    var id: String
    var ownerId: String?
    var projectId: String?
    var adapter: String
    var externalResourceId: String
    var scope: String
    var state: DiscoveredSourceState
    var capabilities: SourceCapabilities
    var lastSyncAt: Date?
    var coverage: String
    var revision: Int
}

struct DiscoveredSource: Equatable, Sendable {
    var adapter: String
    var displayName: String
    var externalResourceId: String
    var state: DiscoveredSourceState
    var capabilities: SourceCapabilities
    var recoveryAction: String?
}

/// First-run readiness check that never blocks recording/notes on external accounts or OAuth.
struct FirstRunReadinessSnapshot: Equatable, Sendable {
    var microphoneGranted: Bool
    var localNotesWritable: Bool
    var calendarState: DiscoveredSourceState
    var connectedAccountsCount: Int
    var discoveredCLIs: [String]

    var canRecordImmediately: Bool { true }
    var canTakeNotesWithoutAccount: Bool { localNotesWritable }
    var requiresOAuthToStartRecording: Bool { false }

    static func evaluate(
        microphoneGranted: Bool,
        localNotesWritable: Bool,
        calendarAuthStatus: EKAuthorizationStatus = EKEventStore.authorizationStatus(for: .event),
        connectedAccountsCount: Int = 0,
        discoveredCLIs: [String] = []
    ) -> FirstRunReadinessSnapshot {
        FirstRunReadinessSnapshot(
            microphoneGranted: microphoneGranted,
            localNotesWritable: localNotesWritable,
            calendarState: ContextualCalendarDiscovery.mapAuthorizationStatus(calendarAuthStatus),
            connectedAccountsCount: connectedAccountsCount,
            discoveredCLIs: discoveredCLIs
        )
    }
}

/// Read-only EventKit discovery helper. Never prompts during passive inventory and never modifies events.
enum ContextualCalendarDiscovery {
    static func mapAuthorizationStatus(_ status: EKAuthorizationStatus) -> DiscoveredSourceState {
        switch status {
        case .notDetermined:
            return .requiresPermission
        case .fullAccess:
            return .ready
        case .writeOnly:
            return .requiresPermission
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .requiresPermission
        }
    }

    static func discoverWithoutPrompting(
        status: EKAuthorizationStatus = EKEventStore.authorizationStatus(for: .event),
        calendarSummaries: () -> [(id: String, title: String)] = {
            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
            return EKEventStore().calendars(for: .event).map { ($0.calendarIdentifier, "\($0.source.title) · \($0.title)") }
        }
    ) -> [DiscoveredSource] {
        let mapped = mapAuthorizationStatus(status)
        if mapped != .ready {
            return [
                DiscoveredSource(
                    adapter: "macos_eventkit",
                    displayName: "Apple / macOS Calendars",
                    externalResourceId: "macos-calendars",
                    state: mapped,
                    capabilities: .readOnlyDeviceLocal,
                    recoveryAction: mapped == .denied ? "open_calendar_privacy_settings" : "request_eventkit_access_in_agenda"
                )
            ]
        }
        let calendars = calendarSummaries()
        if calendars.isEmpty {
            return [
                DiscoveredSource(
                    adapter: "macos_eventkit",
                    displayName: "Apple / macOS Calendars",
                    externalResourceId: "macos-calendars",
                    state: .detected,
                    capabilities: .readOnlyDeviceLocal,
                    recoveryAction: "enable_calendar_accounts_in_macos"
                )
            ]
        }
        return calendars.map { item in
            DiscoveredSource(
                adapter: "macos_eventkit",
                displayName: item.title,
                externalResourceId: item.id,
                state: .ready,
                capabilities: .readOnlyDeviceLocal,
                recoveryAction: nil
            )
        }
    }
}

struct LocalGitAdoptionResult: Equatable, Sendable {
    var rootPath: String
    var normalizedRepo: String?
    var remoteURL: String?
    var files: [AdoptedRepoFile]
    var skippedSensitiveCount: Int
    var skippedSymlinkEscapeCount: Int
    var skippedBinaryOrLargeCount: Int
    var binding: SourceBindingSummary
}

struct AdoptedRepoFile: Equatable, Sendable {
    var relativePath: String
    var byteCount: Int
}

enum LocalGitAdoptionError: Error, LocalizedError, Equatable {
    case directoryNotFound(String)
    case notAGitRepository(String)

    var errorDescription: String? {
        switch self {
        case .directoryNotFound(let path): "Selected folder does not exist: \(path)"
        case .notAGitRepository(let path): "No Git repository found at \(path)"
        }
    }
}

/// Pure read-only adoption of a user-selected local Git folder.
/// Never executes repository hooks, never copies credentials, and works offline.
struct LocalGitFolderAdapter {
    var maxFiles: Int = 250
    var maxFileBytes: Int = 256 * 1024

    private static let excludedDirectories: Set<String> = [
        ".git", "node_modules", ".build", "build", "dist", ".gradle", "DerivedData", ".swiftpm"
    ]

    private static let sensitiveExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "jks", "keystore", "mobileprovision"
    ]

    private static let sensitiveFilenames: Set<String> = [
        ".env", ".npmrc", ".netrc", ".pypirc", "id_rsa", "id_ed25519", "id_ecdsa",
        "credentials.json", "service-account.json", "secrets.json", "secrets.yml", "secrets.yaml"
    ]

    func adopt(selectedDirectory: URL, projectId: String? = nil, ownerId: String? = nil) throws -> LocalGitAdoptionResult {
        var isDir: ObjCBool = false
        let canonicalSelected = selectedDirectory.standardizedFileURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: canonicalSelected.path, isDirectory: &isDir), isDir.boolValue else {
            throw LocalGitAdoptionError.directoryNotFound(selectedDirectory.path)
        }
        guard let gitRoot = findGitRoot(from: canonicalSelected) else {
            throw LocalGitAdoptionError.notAGitRepository(canonicalSelected.path)
        }

        let canonicalRoot = gitRoot.standardizedFileURL.resolvingSymlinksInPath()
        let rawRemote = readOriginRemoteURL(gitRoot: canonicalRoot)
        let normalizedRepo = rawRemote.flatMap(Self.normalizeOwnerRepo(from:))

        var files: [AdoptedRepoFile] = []
        var skippedSensitive = 0
        var skippedEscape = 0
        var skippedBinaryOrLarge = 0

        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        if let enumerator = FileManager.default.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey],
            options: []
        ) {
            for case let url as URL in enumerator {
                let relative = url.path.hasPrefix(rootPrefix) ? String(url.path.dropFirst(rootPrefix.count)) : url.lastPathComponent
                let components = relative.split(separator: "/").map(String.init)
                if let first = components.first, Self.excludedDirectories.contains(first) {
                    enumerator.skipDescendants()
                    continue
                }
                if components.contains(where: { Self.excludedDirectories.contains($0) }) {
                    enumerator.skipDescendants()
                    continue
                }

                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey])
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL
                if resolved.path != canonicalRoot.path && !resolved.path.hasPrefix(rootPrefix) {
                    skippedEscape += 1
                    if values?.isDirectory == true { enumerator.skipDescendants() }
                    continue
                }
                if values?.isSymbolicLink == true {
                    // Reject symlinks even when pointing inside/outside if directory traversal could loop;
                    // resolved inside-root regular files could be inspected, outside-root already counted above.
                    if values?.isDirectory == true { enumerator.skipDescendants() }
                    continue
                }
                guard values?.isRegularFile == true else { continue }

                if Self.isSensitiveFilename(url.lastPathComponent) {
                    skippedSensitive += 1
                    continue
                }
                let size = values?.fileSize ?? 0
                if size > maxFileBytes {
                    skippedBinaryOrLarge += 1
                    continue
                }
                guard let data = try? Data(contentsOf: resolved), !Self.looksBinary(data) else {
                    skippedBinaryOrLarge += 1
                    continue
                }
                files.append(AdoptedRepoFile(relativePath: relative, byteCount: data.count))
                if files.count >= maxFiles { break }
            }
        }

        let sortedFiles = files.sorted { $0.relativePath < $1.relativePath }
        let binding = SourceBindingSummary(
            id: "local-git:\(normalizedRepo ?? canonicalRoot.lastPathComponent)",
            ownerId: ownerId,
            projectId: projectId,
            adapter: "local_git_folder",
            externalResourceId: normalizedRepo ?? canonicalRoot.path,
            scope: "read_only_local_tree",
            state: .ready,
            capabilities: .readOnlyDeviceLocal,
            lastSyncAt: Date(),
            coverage: "files:\(sortedFiles.count)",
            revision: 1
        )
        return LocalGitAdoptionResult(
            rootPath: canonicalRoot.path,
            normalizedRepo: normalizedRepo,
            remoteURL: rawRemote,
            files: sortedFiles,
            skippedSensitiveCount: skippedSensitive,
            skippedSymlinkEscapeCount: skippedEscape,
            skippedBinaryOrLargeCount: skippedBinaryOrLarge,
            binding: binding
        )
    }

    private func findGitRoot(from directory: URL) -> URL? {
        var current = directory
        for _ in 0..<8 {
            let dotGit = current.appendingPathComponent(".git")
            if FileManager.default.fileExists(atPath: dotGit.path) {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    /// Reads `.git/config` directly rather than spawning git hooks or external credential helpers.
    private func readOriginRemoteURL(gitRoot: URL) -> String? {
        let configURL = gitRoot.appendingPathComponent(".git/config")
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return nil }
        var inOrigin = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inOrigin = line.lowercased() == "[remote \"origin\"]"
                continue
            }
            if inOrigin, line.lowercased().hasPrefix("url") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    return parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return nil
    }

    static func normalizeOwnerRepo(from remoteURL: String) -> String? {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var pathPart: String?
        if trimmed.contains("://"), let url = URL(string: trimmed) {
            pathPart = url.path
        } else if let colonRange = trimmed.range(of: ":"), !trimmed.hasPrefix("/") {
            pathPart = String(trimmed[colonRange.upperBound...])
        }
        guard var candidate = pathPart else { return nil }
        if candidate.hasPrefix("/") { candidate.removeFirst() }
        if candidate.hasSuffix(".git") { candidate.removeLast(4) }
        let segments = candidate.split(separator: "/").map(String.init)
        guard segments.count >= 2 else { return nil }
        return "\(segments[segments.count - 2])/\(segments[segments.count - 1])"
    }

    static func isSensitiveFilename(_ name: String) -> Bool {
        let lower = name.lowercased()
        if sensitiveFilenames.contains(lower) || lower.hasPrefix(".env.") {
            return true
        }
        if lower.contains("secret") || lower.contains("credential") || lower.hasPrefix("id_rsa") {
            return true
        }
        let ext = (lower as NSString).pathExtension
        return sensitiveExtensions.contains(ext)
    }

    private static func looksBinary(_ data: Data) -> Bool {
        if data.isEmpty { return false }
        return data.prefix(4096).contains(0)
    }
}

struct DiscoveredTool: Equatable, Sendable {
    var toolId: String
    var displayName: String
    var executablePath: String?
    var state: DiscoveredSourceState
    var authFilesRead: Bool { false }
}

/// Discovers installed developer tools/apps by executable availability only.
/// Never reads CLI auth tokens, cookies, or config files, and never edits client configs.
struct LocalCLIDiscovery {
    struct Spec: Sendable {
        var toolId: String
        var displayName: String
        var candidatePaths: [String]
    }

    static let defaultSpecs: [Spec] = [
        Spec(toolId: "git", displayName: "Git", candidatePaths: ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]),
        Spec(toolId: "gh", displayName: "GitHub CLI", candidatePaths: ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]),
        Spec(toolId: "claude", displayName: "Claude Code", candidatePaths: ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"]),
        Spec(toolId: "codex", displayName: "OpenAI Codex", candidatePaths: ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", "/Applications/Codex.app/Contents/MacOS/Codex"]),
        Spec(toolId: "antigravity", displayName: "Antigravity", candidatePaths: ["/Applications/Antigravity.app/Contents/MacOS/Antigravity"]),
        Spec(toolId: "obsidian", displayName: "Obsidian", candidatePaths: ["/Applications/Obsidian.app/Contents/MacOS/Obsidian"]),
    ]

    private let isExecutable: (String) -> Bool
    private let searchPath: String
    private let home: URL

    init(searchPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isExecutable: @escaping (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) {
        self.isExecutable = isExecutable
        self.searchPath = searchPath
        self.home = home
    }

    func discover(specs: [Spec] = Self.defaultSpecs) -> [DiscoveredTool] {
        specs.map { spec in
            let cliName = spec.toolId == "antigravity" ? "agy" : spec.toolId
            let cliNames = ["git", "gh", "claude", "codex", "antigravity"]
            let isCLI = cliNames.contains(spec.toolId)
            let pathEntries = isCLI ? searchPath.split(separator: ":").map(String.init)
                .filter { $0.hasPrefix("/") }.map { ($0 as NSString).appendingPathComponent(cliName) } : []
            let nodeManagerBins: [String] = isCLI ? Self.nodeManagerBinDirectories(home: home).map {
                ($0 as NSString).appendingPathComponent(cliName)
            } : []
            let localBin = ["claude", "codex", "antigravity"].contains(spec.toolId)
                ? [home.appendingPathComponent(".local/bin/\(cliName)").path] : []
            let appName = spec.toolId == "codex" ? "Codex" : (spec.toolId == "antigravity" ? "Antigravity" : nil)
            let userApp = appName.map { [home.appendingPathComponent("Applications/\($0).app/Contents/MacOS/\($0)").path] } ?? []
            if let path = (spec.candidatePaths + pathEntries + localBin + nodeManagerBins + userApp).first(where: isExecutable) {
                return DiscoveredTool(toolId: spec.toolId, displayName: spec.displayName, executablePath: path, state: .detected)
            }
            return DiscoveredTool(toolId: spec.toolId, displayName: spec.displayName, executablePath: nil, state: .offline)
        }
    }

    private static func nodeManagerBinDirectories(home: URL) -> [String] {
        var dirs = [
            home.appendingPathComponent(".volta/bin").path,
            home.appendingPathComponent(".npm-global/bin").path,
        ]
        let nvmDir = home.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmDir.path) {
            for version in versions.sorted().reversed() where !version.hasPrefix(".") {
                dirs.append(nvmDir.appendingPathComponent("\(version)/bin").path)
            }
        }
        return dirs
    }
}
