import EventKit
import Foundation
import GRDB
import Testing
@testable import HallE

@Suite("HAL-12 Local Source Discovery")
struct LocalSourceDiscoveryTests {
    @Test("First-run readiness never blocks recording or notes on OAuth or calendar access")
    func firstRunReadinessNonblocking() {
        let snapshot = FirstRunReadinessSnapshot.evaluate(
            microphoneGranted: true,
            localNotesWritable: true,
            calendarAuthStatus: .denied,
            connectedAccountsCount: 0,
            discoveredCLIs: []
        )
        #expect(snapshot.canRecordImmediately)
        #expect(snapshot.canTakeNotesWithoutAccount)
        #expect(snapshot.requiresOAuthToStartRecording == false)
        #expect(snapshot.calendarState == .denied)
    }

    @Test("Contextual calendar discovery maps EventKit status without prompting")
    func contextualCalendarDiscoveryWithoutPrompting() {
        var queriedCalendars = false
        let pending = ContextualCalendarDiscovery.discoverWithoutPrompting(status: .notDetermined) {
            queriedCalendars = true
            return [("cal-1", "Work")]
        }
        #expect(queriedCalendars == false)
        #expect(pending.count == 1)
        #expect(pending[0].state == .requiresPermission)
        #expect(pending[0].recoveryAction == "request_eventkit_access_in_agenda")

        let ready = ContextualCalendarDiscovery.discoverWithoutPrompting(status: .fullAccess) {
            queriedCalendars = true
            return [("cal-1", "Work"), ("cal-2", "Personal")]
        }
        #expect(queriedCalendars)
        #expect(ready.count == 2)
        #expect(ready.allSatisfy { $0.state == .ready && $0.capabilities.deviceLocal && !$0.capabilities.write })
    }

    @Test("Local Git folder adoption normalizes remotes, excludes secrets, and blocks symlink escapes")
    func localGitFolderAdoptionSecurityAndOffline() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-git-adopt-\(UUID().uuidString)", isDirectory: true)
        let outsideFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-outside-\(UUID().uuidString).txt")
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: outsideFile)
        }

        try FileManager.default.createDirectory(at: tempRoot.appendingPathComponent(".git/hooks"), withIntermediateDirectories: true)
        try Data("secret outside root".utf8).write(to: outsideFile)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: tempRoot.appendingPathComponent(".git/hooks/post-checkout"))
        try Data("""
        [core]
            repositoryformatversion = 0
        [remote "origin"]
            url = git@github.com:galdea/Hall-e.git
        """.utf8).write(to: tempRoot.appendingPathComponent(".git/config"))

        try Data("# README\nProject notes\n".utf8).write(to: tempRoot.appendingPathComponent("README.md"))
        try Data("TOKEN=super-secret\n".utf8).write(to: tempRoot.appendingPathComponent(".env"))
        try Data("-----BEGIN PRIVATE KEY-----\n".utf8).write(to: tempRoot.appendingPathComponent("dev.pem"))
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: tempRoot.appendingPathComponent("blob.bin"))
        try FileManager.default.createSymbolicLink(
            at: tempRoot.appendingPathComponent("escape.txt"),
            withDestinationURL: outsideFile
        )

        let result = try LocalGitFolderAdapter().adopt(selectedDirectory: tempRoot, projectId: "proj-1", ownerId: "user-1")
        #expect(result.normalizedRepo == "galdea/Hall-e")
        #expect(result.files.map(\.relativePath) == ["README.md"])
        #expect(result.skippedSensitiveCount == 2)
        #expect(result.skippedSymlinkEscapeCount == 1)
        #expect(result.skippedBinaryOrLargeCount == 1)
        #expect(result.binding.state == .ready)
        #expect(result.binding.capabilities.read == true)
        #expect(result.binding.capabilities.write == false)
    }

    @Test("Normalizes HTTPS and SSH Git remote URLs")
    func remoteNormalization() {
        #expect(LocalGitFolderAdapter.normalizeOwnerRepo(from: "https://github.com/galdea/Hall-e.git") == "galdea/Hall-e")
        #expect(LocalGitFolderAdapter.normalizeOwnerRepo(from: "git@github.com:galdea/Hall-e.git") == "galdea/Hall-e")
        #expect(LocalGitFolderAdapter.normalizeOwnerRepo(from: "https://github.com/galdea/Hall-e") == "galdea/Hall-e")
    }

    @Test("CLI discovery detects executables without touching auth files")
    func cliDiscoveryWithoutAuthReads() {
        let discovery = LocalCLIDiscovery { path in
            path == "/opt/homebrew/bin/gh" || path == "/opt/homebrew/bin/codex"
        }
        let tools = discovery.discover()
        let byId = Dictionary(uniqueKeysWithValues: tools.map { ($0.toolId, $0) })
        #expect(byId["gh"]?.state == .detected)
        #expect(byId["gh"]?.authFilesRead == false)
        #expect(byId["codex"]?.state == .detected)
        #expect(byId["claude"]?.state == .offline)
        #expect(byId["obsidian"]?.state == .offline)
    }

    @Test("Discovery finds clients on a synthetic PATH and user app folder without reading client data")
    func clientDiscoveryUsesSyntheticPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("halle-discovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = ["bin/codex", "home/.local/bin/claude", "home/Applications/Antigravity.app/Contents/MacOS/Antigravity"]
        for file in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        let specs = ["codex", "claude", "antigravity"].map {
            LocalCLIDiscovery.Spec(toolId: $0, displayName: $0, candidatePaths: [])
        }
        let found = LocalCLIDiscovery(searchPath: root.appendingPathComponent("bin").path,
                                      home: root.appendingPathComponent("home")).discover(specs: specs)
        #expect(found.allSatisfy { $0.state == .detected && !$0.authFilesRead })
        #expect(found.allSatisfy { $0.executablePath?.hasPrefix(root.path) == true })
    }

    @Test("Discovery resolves agy and nvm/volta/npm-global binaries via PATH and home")
    func clientDiscoveryResolvesAgyAndNodeManagers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("halle-discovery-node-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = [
            "path-bin/agy",
            "home/.volta/bin/codex",
            "home/.nvm/versions/node/v22.12.0/bin/claude",
        ]
        for file in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        let specs = ["codex", "claude", "antigravity"].map {
            LocalCLIDiscovery.Spec(toolId: $0, displayName: $0, candidatePaths: [])
        }
        let found = LocalCLIDiscovery(searchPath: root.appendingPathComponent("path-bin").path,
                                      home: root.appendingPathComponent("home")).discover(specs: specs)
        let byId = Dictionary(uniqueKeysWithValues: found.map { ($0.toolId, $0) })
        #expect(byId["antigravity"]?.executablePath?.hasSuffix("/agy") == true)
        #expect(byId["codex"]?.executablePath?.hasSuffix("/.volta/bin/codex") == true)
        #expect(byId["claude"]?.executablePath?.hasSuffix("/v22.12.0/bin/claude") == true)
    }

    @Test("SetupReadiness maps nonblocking first-run snapshot and passive EventKit status")
    func setupReadinessAndMacCalendarPassiveStatus() {
        let readiness = SetupReadiness(
            microphoneGranted: true,
            speechGranted: false,
            localModelAvailable: false,
            engine: .auto,
            cloud: .init()
        )
        let firstRun = readiness.firstRunSnapshot(
            localNotesWritable: true,
            calendarAuthStatus: .notDetermined,
            connectedAccountsCount: 0,
            discoveredCLIs: ["git"]
        )
        #expect(firstRun.canRecordImmediately)
        #expect(firstRun.canTakeNotesWithoutAccount)
        #expect(firstRun.requiresOAuthToStartRecording == false)
        #expect(firstRun.calendarState == .requiresPermission)
        #expect(firstRun.discoveredCLIs == ["git"])

        let passiveNotDetermined = MacCalendarProvider.passiveDiscoveryStatus(status: .notDetermined)
        #expect(passiveNotDetermined.count == 1)
        #expect(passiveNotDetermined[0].state == .requiresPermission)

        let passiveDenied = MacCalendarProvider.passiveDiscoveryStatus(status: .denied)
        #expect(passiveDenied.count == 1)
        #expect(passiveDenied[0].state == .denied)
    }

    @Test("ProjectSourceImportCoordinator adopts local Git folder read-only without sensitive files")
    func projectSourceImportCoordinatorLinksLocalGitReadOnly() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-git-coord-\(UUID().uuidString)", isDirectory: true)
        let repo = tempRoot.appendingPathComponent("repo", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("""
        [remote "origin"]
            url = https://github.com/galdea/Hall-e.git
        """.utf8).write(to: repo.appendingPathComponent(".git/config"))
        try Data("# Imba-Context\nRead-only test.\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        try Data("SECRET=123\n".utf8).write(to: repo.appendingPathComponent(".env"))

        let db = try AppDatabase(path: tempRoot.appendingPathComponent("db.sqlite").path)
        let result = try await ProjectSourceImportCoordinator.shared.linkLocalGitFolder(
            projectId: "proj-git",
            projectName: "Imba-Context",
            folder: repo,
            database: db,
            ownerId: "owner-1"
        )
        #expect(result.source.kind == .localGit)
        #expect(result.adoption.normalizedRepo == "galdea/Hall-e")
        #expect(result.adoption.binding.capabilities.read == true)
        #expect(result.adoption.binding.capabilities.write == false)

        let docs = try await db.dbQueue.read { db in
            try ProjectSourceDocument.filter(ProjectSourceDocument.Columns.projectId == "proj-git").fetchAll(db)
        }
        #expect(!docs.isEmpty)
        #expect(docs.allSatisfy { !$0.body.contains("SECRET=123") })
    }
}
