import Foundation

/// Metadata returned by the official GitHub CLI. No token or repository contents are kept.
struct SetupRepository: Codable, Hashable, Identifiable {
    struct NamedValue: Codable, Hashable { var name: String }
    var nameWithOwner: String
    var url: String
    var isPrivate: Bool
    var description: String? = nil
    var defaultBranchRef: NamedValue? = nil
    var primaryLanguage: NamedValue? = nil
    var id: String { nameWithOwner.lowercased() }
}

enum SetupRepositoryError: LocalizedError {
    case cliMissing, authenticationRequired, unavailable, graphqlFailure, invalidResponse, timedOut
    var errorDescription: String? {
        switch self {
        case .cliMissing: PublicUICopy.text("GitHub CLI is not installed.", "GitHub CLI no está instalado.")
        case .authenticationRequired: PublicUICopy.text("Sign in to GitHub CLI, then try again.", "Inicia sesión en GitHub CLI y vuelve a intentar.")
        case .unavailable: PublicUICopy.text("Could not list repositories. Check the connection and try again.", "No se pudieron listar repositorios. Revisa la conexión y vuelve a intentar.")
        case .graphqlFailure: PublicUICopy.text("GitHub could not complete the lookup. Check repository permissions and organization SSO, then try again.", "GitHub no pudo completar la búsqueda. Revisa los permisos de repositorio y el acceso SSO de tu organización e inténtalo de nuevo.")
        case .invalidResponse: PublicUICopy.text("GitHub CLI returned an unexpected response.", "GitHub CLI devolvió una respuesta inesperada.")
        case .timedOut: PublicUICopy.text("Repository lookup timed out. Try again.", "La búsqueda de repositorios tardó demasiado. Vuelve a intentar.")
        }
    }
}

struct SetupRepositoryLookupResult {
    var repositories: [SetupRepository]
    var truncated: Bool
}

struct SetupRepositoryLookup {
    typealias Runner = (_ executable: String, _ arguments: [String]) throws -> (Int32, Data)
    var executable: () -> String? = {
        LocalCLIDiscovery().discover().first { $0.toolId == "gh" && $0.state == .detected }?.executablePath
    }
    var run: Runner = Self.runCLI

    private static let query = """
    query($cursor: String) {
      viewer {
        repositories(first: 100, after: $cursor,
          affiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER],
          ownerAffiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER]) {
          nodes { nameWithOwner url isPrivate description defaultBranchRef { name } primaryLanguage { name } }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
    """
    private struct Response: Decodable {
        struct ErrorEntry: Decodable { let message: String }
        struct DataValue: Decodable {
            struct Viewer: Decodable {
                struct Connection: Decodable {
                    struct PageInfo: Decodable { let hasNextPage: Bool; let endCursor: String? }
                    let nodes: [SetupRepository]
                    let pageInfo: PageInfo
                }
                let repositories: Connection
            }
            let viewer: Viewer
        }
        let data: DataValue?
        let errors: [ErrorEntry]?
    }

    /// Bounded, explicit pagination: never executes `gh --paginate`, whose
    /// unbounded traversal could make the opt-in action unexpectedly expensive.
    func lookup() throws -> SetupRepositoryLookupResult {
        guard let executable = executable() else { throw SetupRepositoryError.cliMissing }
        var repositories: [SetupRepository] = []
        var seenRepos: Set<String> = []
        var seenCursors: Set<String> = []
        var cursor: String?
        for page in 0..<10 {
            var arguments = ["api", "graphql", "--method", "POST", "-f", "query=" + Self.query]
            if let cursor { arguments += ["-f", "cursor=" + cursor] }
            let (status, data) = try run(executable, arguments)
            guard status == 0 else {
                let error = String(decoding: data, as: UTF8.self).lowercased()
                if error.contains("gh auth login") || error.contains("not logged") || error.contains("authentication required") || error.contains("http 401") || error.contains("bad credentials") {
                    throw SetupRepositoryError.authenticationRequired
                }
                throw SetupRepositoryError.unavailable
            }
            guard let response = try? JSONDecoder().decode(Response.self, from: data) else { throw SetupRepositoryError.invalidResponse }
            guard response.errors?.isEmpty != false else { throw SetupRepositoryError.graphqlFailure }
            guard let connection = response.data?.viewer.repositories, connection.nodes.count <= 100 else {
                throw SetupRepositoryError.invalidResponse
            }
            for repo in connection.nodes where Self.isValid(repo) && seenRepos.insert(repo.id).inserted {
                var bounded = repo
                bounded.description = Self.cleanMetadata(repo.description, limit: 500)
                bounded.defaultBranchRef = Self.cleanMetadata(repo.defaultBranchRef?.name, limit: 200).map { .init(name: $0) }
                bounded.primaryLanguage = Self.cleanMetadata(repo.primaryLanguage?.name, limit: 100).map { .init(name: $0) }
                repositories.append(bounded)
            }
            guard connection.pageInfo.hasNextPage else {
                return SetupRepositoryLookupResult(repositories: repositories, truncated: false)
            }
            guard let next = connection.pageInfo.endCursor, !next.isEmpty, next.utf8.count <= 4096,
                  next.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
                  seenCursors.insert(next).inserted else { throw SetupRepositoryError.invalidResponse }
            if page == 9 { return SetupRepositoryLookupResult(repositories: repositories, truncated: true) }
            cursor = next
        }
        throw SetupRepositoryError.invalidResponse
    }

    func list() throws -> [SetupRepository] { try lookup().repositories }

    static func isValid(_ repo: SetupRepository) -> Bool {
        let parts = repo.nameWithOwner.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(allowed.contains) }),
              let url = URL(string: repo.url), url.scheme == "https", url.host == "github.com", url.user == nil,
              url.password == nil, url.query == nil, url.fragment == nil else { return false }
        return url.path.lowercased() == "/" + repo.nameWithOwner.lowercased()
    }

    static func cleanMetadata(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let value = text.components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : String(value.prefix(limit))
    }

    static func visible(_ repos: [SetupRepository], name: String, aliases: String, search: String) -> [SetupRepository] {
        func normalized(_ text: String) -> String {
            text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }
        let query = normalized(search).trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = Set(normalized(name + " " + aliases).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 3 })
        return repos.filter { repo in
            let value = normalized(repo.nameWithOwner)
            if !query.isEmpty { return value.contains(query) }
            let words = Set(value.components(separatedBy: CharacterSet.alphanumerics.inverted))
            return ProjectSetupMatching.matches(terms, words)
        }.sorted { $0.nameWithOwner.localizedCaseInsensitiveCompare($1.nameWithOwner) == .orderedAscending }
    }

    /// User-initiated and read-only. The CLI owns its own authentication; Imba-Context
    /// never reads its config or token. A timeout prevents setup from hanging.
    static func runCLI(_ executable: String, _ arguments: [String]) throws -> (Int32, Data) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        // Do not forward unrelated provider/API environment secrets to the CLI.
        var environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
                           "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "NO_COLOR": "1"]
        if let configHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"] { environment["XDG_CONFIG_HOME"] = configHome }
        process.environment = environment
        do { try process.run() } catch { throw SetupRepositoryError.unavailable }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 25)
        timer.setEventHandler { if process.isRunning { process.terminate() } }
        timer.resume()
        defer {
            timer.cancel()
            if process.isRunning { process.terminate() }
        }
        var data = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 16 * 1024), !chunk.isEmpty {
            data.append(chunk)
            if data.count > 2_000_000 { process.terminate(); throw SetupRepositoryError.invalidResponse }
        }
        process.waitUntilExit()
        if process.terminationReason == .uncaughtSignal { throw SetupRepositoryError.timedOut }
        return (process.terminationStatus, data)
    }
}

/// Suggestions only: partial names never grant access or select a result.
enum ProjectSetupMatching {
    static func matches(_ terms: Set<String>, _ words: Set<String>) -> Bool {
        !terms.isDisjoint(with: words) || terms.contains { term in
            term.count >= 4 && words.contains { word in word.count >= 4 && (word.contains(term) || term.contains(word)) }
        }
    }
}

/// Explicit repeat-discovery choices are private to one signed-in Imba-Context scope.
struct SetupSuggestionPreferences {
    var defaults: UserDefaults = .standard
    private func key(_ type: String, _ scope: String) -> String? {
        guard !scope.isEmpty && scope != "local" else { return nil }
        return "project-setup.\(type).\(scope)"
    }
    // Metadata discovery reads additional fields, so an older list-only preference is not consent.
    func repositories(scope: String) -> Bool { key("repositories-details-v2", scope).map { defaults.bool(forKey: $0) } ?? false }
    func setRepositories(_ enabled: Bool, scope: String) {
        if let key = key("repositories-details-v2", scope) { defaults.set(enabled, forKey: key) }
    }
    // Older opt-ins covered new projects only. Never broaden them silently.
    func gmail(scope: String, existingProject: Bool = false) -> String? {
        key(existingProject ? "gmail-existing" : "gmail", scope).flatMap { defaults.string(forKey: $0) }
    }
    func setGmail(_ email: String?, scope: String, includeExisting: Bool = false) {
        if let key = key("gmail", scope) { defaults.set(email, forKey: key) }
        if let key = key("gmail-existing", scope) { defaults.set(includeExisting ? email : nil, forKey: key) }
    }
}

/// App-owned local decisions. This is metadata only and does not grant access to
/// GitHub, publish data, or create a Coordinator source binding.
struct SetupRepositoryLink: Codable, Hashable {
    var scope: String
    var projectID: String
    var repository: SetupRepository
    var metadata: SetupRepositoryMetadata? = nil
}

/// An explicitly requested snapshot from GitHub's repository metadata API, not repo contents.
struct SetupRepositoryMetadata: Codable, Hashable {
    var description: String?
    var defaultBranch: String?
    var language: String?
    var fetchedAt: Date
}

struct SetupRepositoryMetadataLookup {
    var executable: () -> String? = {
        LocalCLIDiscovery().discover().first { $0.toolId == "gh" && $0.state == .detected }?.executablePath
    }
    var run: SetupRepositoryLookup.Runner = SetupRepositoryLookup.runCLI

    private struct Response: Decodable {
        var full_name: String
        var html_url: String
        var description: String?
        var default_branch: String?
        var language: String?
    }

    func fetch(_ repo: SetupRepository, now: Date = Date()) throws -> SetupRepositoryMetadata {
        guard SetupRepositoryLookup.isValid(repo) else { throw SetupRepositoryError.invalidResponse }
        guard let executable = executable() else { throw SetupRepositoryError.cliMissing }
        let (status, data) = try run(executable, ["api", "--method", "GET", "repos/" + repo.nameWithOwner])
        guard status == 0 else { throw SetupRepositoryError.unavailable }
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              response.full_name.lowercased() == repo.id,
              response.html_url.lowercased() == repo.url.lowercased() else { throw SetupRepositoryError.invalidResponse }
        return SetupRepositoryMetadata(description: SetupRepositoryLookup.cleanMetadata(response.description, limit: 500),
                                       defaultBranch: SetupRepositoryLookup.cleanMetadata(response.default_branch, limit: 200),
                                       language: SetupRepositoryLookup.cleanMetadata(response.language, limit: 100), fetchedAt: now)
    }
}

struct SetupRepositoryStore {
    var file: URL = AppPaths.appSupport.appendingPathComponent("project-repositories.json")
    private static let lock = NSLock()

    func links(scope: String, projectID: String) throws -> [SetupRepositoryLink] {
        try Self.lock.withLock { try read().filter { $0.scope == scope && $0.projectID == projectID } }
    }

    func add(_ repos: [SetupRepository], scope: String, projectID: String) throws {
        guard !repos.isEmpty else { return }
        try Self.lock.withLock {
            var current = try read()
            for repo in repos where !current.contains(where: { $0.scope == scope && $0.projectID == projectID && $0.repository.id == repo.id }) {
                var selected = repo
                let description = SetupRepositoryLookup.cleanMetadata(repo.description, limit: 500)
                let branch = SetupRepositoryLookup.cleanMetadata(repo.defaultBranchRef?.name, limit: 200)
                let language = SetupRepositoryLookup.cleanMetadata(repo.primaryLanguage?.name, limit: 100)
                let metadata = (description != nil || branch != nil || language != nil)
                    ? SetupRepositoryMetadata(description: description, defaultBranch: branch, language: language, fetchedAt: Date()) : nil
                // Keep one bounded copy, and preserve old links with no implied details consent.
                selected.description = nil; selected.defaultBranchRef = nil; selected.primaryLanguage = nil
                current.append(SetupRepositoryLink(scope: scope, projectID: projectID, repository: selected, metadata: metadata))
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(current).write(to: file, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }

    /// Fails closed if the user removed the link while a lookup was in flight.
    func setMetadata(_ metadata: SetupRepositoryMetadata, scope: String, projectID: String, repositoryID: String) throws {
        try Self.lock.withLock {
            var current = try read()
            guard let index = current.firstIndex(where: { $0.scope == scope && $0.projectID == projectID && $0.repository.id == repositoryID }) else {
                throw SetupRepositoryError.unavailable
            }
            current[index].metadata = metadata
            try write(current)
        }
    }

    func remove(scope: String, projectID: String, repositoryID: String) throws {
        try Self.lock.withLock {
            var current = try read()
            current.removeAll { $0.scope == scope && $0.projectID == projectID && $0.repository.id == repositoryID }
            try write(current)
        }
    }

    private func write(_ current: [SetupRepositoryLink]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(current).write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func read() throws -> [SetupRepositoryLink] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([SetupRepositoryLink].self, from: Data(contentsOf: file))
    }
}
