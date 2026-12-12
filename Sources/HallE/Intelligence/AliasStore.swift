import Foundation

/// Persisted, user-editable project definitions and aliases.
final class AliasStore: @unchecked Sendable {
    static let shared = AliasStore()

    /// Guarded by `lock`. Never touch it outside a locked section — use
    /// `projects`, which takes one coherent snapshot.
    private var _projects: [Project]
    private let lock = NSLock()
    private let fileURL: URL
    private let earlier: EarlierMacProjects
    private var earlierClaims: [EarlierMacProjects.Claim] = []
    private var earlierOwner: String?
    private var earlierExpiry = Date.distantPast
    /// Set when `fileURL` exists on disk but cannot be decoded. Refuses to
    /// overwrite the unreadable file on later writes so a corrupt `aliases.json`
    /// is never silently replaced with an empty directory plus one new project.
    private var unreadableExistingFile = false

    private var activeEarlierOwner: String? { earlierExpiry > Date() ? earlierOwner : nil }
    private var visibleProjects: [Project] {
        guard let owner = activeEarlierOwner else { return _projects }
        return _projects + earlierClaims.filter { $0.owner == owner }.map(\.project)
    }

    func selectEarlierOwner(_ owner: String?, expires: Date) {
        lock.lock(); defer { lock.unlock() }
        earlierOwner = owner
        earlierExpiry = expires
        earlierClaims = (try? earlier.claims()) ?? []
    }

    func reviewEarlierProjects(profile: URL, owner: String) throws -> EarlierMacProjects.Review {
        try reviewEarlierProjects(owner: owner) { try earlier.sourceProjects(in: profile) }
    }

    func reviewEarlierProjects(owner: String, loadSource: () throws -> [Project]) throws -> EarlierMacProjects.Review {
        guard lock.withLock({ activeEarlierOwner == owner }) else { throw EarlierMacProjects.Failure.changed }
        // Opening another app's protected container can wait indefinitely on a macOS prompt.
        // Other readers, including the UI and account changes, must retain access to this directory.
        let source = try loadSource()
        lock.lock(); defer { lock.unlock() }
        guard activeEarlierOwner == owner else { throw EarlierMacProjects.Failure.changed }
        return try earlier.review(source: source, direct: _projects, claims: earlier.claims(), owner: owner)
    }

    func adoptEarlierProjects(_ review: EarlierMacProjects.Review, profile: URL) throws {
        guard lock.withLock({ activeEarlierOwner == review.owner }) else { throw EarlierMacProjects.Failure.changed }
        let source = try earlier.sourceProjects(in: profile)
        lock.lock(); defer { lock.unlock() }
        guard activeEarlierOwner == review.owner else { throw EarlierMacProjects.Failure.changed }
        // A malformed or externally edited Mac directory must not be silently replaced on import.
        let direct = try JSONDecoder().decode([Project].self, from: Data(contentsOf: fileURL))
        earlierClaims = try earlier.transaction { claims in
            let checked = earlier.review(source: source, direct: direct, claims: claims, owner: review.owner)
            let previouslyImported = claims.filter { $0.owner == review.owner }.map(\.project)
            let expected = review.projects.filter { !previouslyImported.contains($0) }
            guard checked.projects == expected, checked.conflicts == review.conflicts else { throw EarlierMacProjects.Failure.changed }
            claims.append(contentsOf: checked.projects.map { .init(owner: review.owner, project: $0) })
        }
        _projects = direct
    }

    /// A snapshot of the directory. Readers run on several threads (GRDB's
    /// writer queue, `ProjectIntelligenceService`'s actor) while the main actor
    /// writes, so a read has to take the lock too: a lock only the writer holds
    /// is not mutual exclusion, and tearing an array read against a release is
    /// a use-after-free, not a stale value.
    var projects: [Project] {
        lock.lock(); defer { lock.unlock() }
        return visibleProjects
    }

    init(fileURL: URL = AppPaths.aliasesFile, seed: [Project] = AliasStore.seed) {
        self.fileURL = fileURL
        self.earlier = EarlierMacProjects(file: fileURL.deletingLastPathComponent().appendingPathComponent("earlier-project-claims.json"))
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([Project].self, from: data) {
            _projects = decoded
            unreadableExistingFile = false
        } else {
            _projects = seed
            // Never overwrite an unreadable existing directory on launch or later writes.
            if FileManager.default.fileExists(atPath: fileURL.path) {
                unreadableExistingFile = true
                Log.intel.error("Project directory file exists but could not be decoded; refusing to overwrite until repaired.")
            } else {
                unreadableExistingFile = false
                save()
            }
        }
    }

    var hasUnreadableDirectoryFile: Bool {
        lock.lock(); defer { lock.unlock() }
        return unreadableExistingFile
    }

    func reload() {
        lock.lock(); defer { lock.unlock() }
        earlierClaims = (try? earlier.claims()) ?? []
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            unreadableExistingFile = false
            return
        }
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([Project].self, from: data) {
            _projects = decoded
            unreadableExistingFile = false
        } else {
            unreadableExistingFile = true
            Log.intel.error("Reloading project directory failed; keeping existing file untouched.")
        }
    }

    func save() {
        lock.lock(); defer { lock.unlock() }
        guard !unreadableExistingFile else {
            Log.intel.error("Refusing to overwrite unreadable project directory file.")
            return
        }
        if let data = try? JSONEncoder().encode(_projects) {
            try? data.write(to: fileURL, options: [.atomic])
        }
    }

    func update(_ project: Project) {
        do {
            try updateThrowing(project)
        } catch {
            Log.intel.error("Saving project directory failed: \(error, privacy: .public)")
        }
    }

    /// Persists a project without changing its stable ID. Renames keep the old
    /// display name as a project-name alias so legacy name-based references can
    /// still resolve after the rename.
    func updateThrowing(_ project: Project) throws {
        lock.lock()
        defer { lock.unlock() }

        // A stale editor must never put an owner-bound entry into the shared Mac file.
        earlierClaims = try earlier.claims()
        guard !project.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ProjectDirectoryError.emptyName }
        if let existing = Self.project(resolving: project.name, in: visibleProjects), existing.id != project.id {
            throw ProjectDirectoryError.duplicateName
        }

        var stored = project
        let previous = visibleProjects.first { $0.id == project.id }
        Self.ensureProjectNameAlias(&stored, name: project.name)
        if let previous {
            for alias in previous.aliases where alias.kind == .projectName {
                Self.ensureProjectNameAlias(&stored, name: alias.text)
            }
        }
        if let previous, previous.name != project.name {
            Self.ensureProjectNameAlias(&stored, name: previous.name)
        }

        if earlierClaims.contains(where: { $0.project.id == stored.id }) {
            guard let owner = activeEarlierOwner else { throw EarlierMacProjects.Failure.changed }
            earlierClaims = try earlier.transaction { claims in
                guard let index = claims.firstIndex(where: { $0.owner == owner && $0.project.id == stored.id }),
                      claims[index].project == previous else { throw EarlierMacProjects.Failure.changed }
                claims[index].project = stored
            }
            return
        }

        if unreadableExistingFile {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                unreadableExistingFile = false
            } else if let data = try? Data(contentsOf: fileURL),
                      let decoded = try? JSONDecoder().decode([Project].self, from: data) {
                _projects = decoded
                unreadableExistingFile = false
            } else {
                throw ProjectDirectoryError.unreadableDirectory
            }
        }

        var next = _projects
        if let i = next.firstIndex(where: { $0.id == stored.id }) { next[i] = stored }
        else { next.append(stored) }

        let data = try JSONEncoder().encode(next)
        try data.write(to: fileURL, options: [.atomic])
        _projects = next
    }

    /// Projects with people-derived aliases folded in, for classification only
    /// (the editor still reads raw `projects`). Each tagged person contributes
    /// their emails as strong `.email` aliases and their full name as a weak
    /// `.personName` alias to every project they're assigned to.
    func classificationProjects(people: [Person] = PeopleStore.shared.people) -> [Project] {
        Self.classificationProjects(in: projects, people: people)
    }

    /// Pure fold of people-derived aliases into one directory snapshot. Taking
    /// `directory` as a parameter is what keeps the two passes below reading the
    /// same array: reading `projects` twice meant a project created in between
    /// appeared in the second pass but not in `byId`.
    static func classificationProjects(in directory: [Project], people: [Person]) -> [Project] {
        var byId = Dictionary(directory.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for person in people where !person.isArchived {
            for pid in person.projectIds {
                guard byId[pid] != nil else { continue }
                for email in person.emails where !email.isEmpty {
                    byId[pid]!.aliases.append(ProjectAlias(email, .email, .strong))
                }
                let name = person.name.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    byId[pid]!.aliases.append(ProjectAlias(name, .personName, .weak))
                }
            }
        }
        return directory.map { p in
            var merged = byId[p.id] ?? p
            merged.aliases = Array(Set(merged.aliases))
            return merged
        }
    }

    func project(named name: String) -> Project? {
        projects.first { $0.name == name }
    }

    /// Resolves both stable IDs and legacy display-name references. Historical
    /// project-name aliases are included so a rename does not sever old links.
    func project(resolving reference: String?) -> Project? {
        Self.project(resolving: reference, in: projects)
    }

    func projectID(for reference: String?) -> String? {
        project(resolving: reference)?.id
    }

    func projectName(for reference: String?) -> String? {
        project(resolving: reference)?.name
    }

    func references(_ reference: String?, project: Project) -> Bool {
        self.project(resolving: reference)?.id == project.id
    }

    static func project(resolving reference: String?, in projects: [Project]) -> Project? {
        guard let raw = reference?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let exactID = projects.first(where: { $0.id == raw }) { return exactID }
        if let exactName = projects.first(where: { $0.name.caseInsensitiveCompare(raw) == .orderedSame }) {
            return exactName
        }
        return projects.first { project in
            project.aliases.contains {
                $0.kind == .projectName && $0.text.caseInsensitiveCompare(raw) == .orderedSame
            }
        }
    }

    /// Creates a project with a unique stable ID, or returns the existing
    /// project when the entered name already resolves to one.
    func createProject(named rawName: String) throws -> Project {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ProjectDirectoryError.emptyName }
        let directory = projects
        if let existing = Self.project(resolving: name, in: directory) { return existing }

        let base = Self.stableSlug(name).isEmpty ? "project" : Self.stableSlug(name)
        var id = base
        let existingIDs = Set(directory.map(\.id))
        while existingIDs.contains(id) {
            id = base + "-" + String(UUID().uuidString.prefix(6)).lowercased()
        }
        let project = Project(id: id, name: name,
                              aliases: [ProjectAlias(name, .projectName, .strong)])
        try updateThrowing(project)
        return project
    }

    private static func ensureProjectNameAlias(_ project: inout Project, name: String) {
        guard !project.aliases.contains(where: {
            $0.kind == .projectName && $0.text.caseInsensitiveCompare(name) == .orderedSame
        }) else { return }
        project.aliases.append(ProjectAlias(name, .projectName, .strong))
    }

    static func stableSlug(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// A new workspace belongs to its user; examples are test fixtures only.
    static let seed: [Project] = []

}

enum ProjectDirectoryError: LocalizedError {
    case emptyName
    case duplicateName
    case unreadableDirectory

    var errorDescription: String? {
        switch self {
        case .emptyName:
            PublicUICopy.text("Project name cannot be empty.", "El nombre del proyecto no puede estar vacío.")
        case .duplicateName:
            PublicUICopy.text("A project already uses this name. Choose it from the project list or use another name.",
                              "Ya existe un proyecto con este nombre. Elígelo de la lista o usa otro nombre.")
        case .unreadableDirectory:
            PublicUICopy.text("Imba-Context could not read aliases.json and refused to overwrite it so your project list is not lost. Repair or move aliases.json, then try again.",
                              "Imba-Context no pudo leer aliases.json y evitó sobrescribirlo para no perder tu lista de proyectos. Repara o mueve aliases.json e inténtalo de nuevo.")
        }
    }
}
