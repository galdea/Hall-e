import Foundation

/// A project as `GET projects` reports it (ADR 0009 section 2). A tombstone carries `name: null`;
/// so does a live row whose name row an older Worker removed, which the service reports on purpose
/// rather than failing the request. The two are told apart by `deleted`.
struct AccountProjectRecord: Codable, Equatable, Identifiable {
    var id: String
    var name: String?
    var revision: Int
    var deleted: Bool
    var archived: Bool

    /// Live and named, so it can take part in the name rule. A desynced row is neither adopted nor
    /// copied into the Mac directory; it is reported instead.
    var isUsable: Bool { !deleted && name != nil }
    var nameKey: String? { name.map(ProjectNameKey.key) }
}

/// One Mac project bound to one account project. ADR 0009 section 1: the stored map is the only
/// source of truth for the pair, never re-derived. `name`, `archived` and `revision` are the last
/// state this Mac and the service agreed on, so the project queue is the difference between them
/// and `aliases.json` — a project renamed or archived anywhere in the app is picked up.
struct ProjectPair: Codable, Equatable, Identifiable {
    var accountId: String
    var localSlug: String
    var name: String
    var archived: Bool
    var revision: Int
    /// The service's name could not be used as the Mac display name, because another project
    /// already resolves to it. The Mac shows a name of its own instead.
    var nameConflict: Bool?
    /// The display name the Mac fell back to when the hold began. A name the Mac merely settled
    /// for is never pushed; a name the user has since chosen is an ordinary rename and travels,
    /// which is the only way out of a hold, since `AliasStore` keeps every former name as an alias
    /// and the project that refused this one goes on resolving to it for ever.
    var heldName: String?

    var id: String { localSlug }
    var holdsLocalName: Bool { nameConflict == true }

    /// Whether this Mac display name is the user's own choice rather than the fallback.
    func isChosen(_ name: String) -> Bool { !holdsLocalName || heldName != name }
}

/// Why a queued change is parked for the user instead of retried.
enum ProjectConflictNote: String, Codable, Equatable {
    /// A rename to a name another project already holds: choose another name, or merge.
    case nameTaken
    /// Another device wrote in between and its change is not the one this Mac intended.
    case revisionConflict
    /// Another device deleted the project; the Mac copy was archived.
    case deletedOnService
    /// Only an empty project can be deleted (ADR 0009 section 6).
    case inUse
    /// The service refused the change outright.
    case rejected
}

/// One queued `PUT projects/:id`. A desired state, not an operation log: a replay is idempotent
/// because a create adopts by name and an edit's `baseRevision` no longer matches once it landed.
struct ProjectMutation: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString.lowercased()
    var accountId: String
    var localSlug: String
    var baseRevision: Int
    var name: String?
    var archived: Bool?
    var deleted: Bool = false
    var conflict: Bool = false
    var note: ProjectConflictNote?
    /// Meetings still linked to the project, for the `project_in_use` message.
    var meetings: Int?

    var isCreate: Bool { baseRevision == 0 }

    var body: [String: Any] {
        var result: [String: Any] = ["baseRevision": baseRevision]
        if deleted {
            result["deleted"] = true
            return result
        }
        if let name { result["name"] = name }
        if let archived { result["archived"] = archived }
        return result
    }

    /// Whether the server row already carries this change, which is how a replay is told apart
    /// from another device's write (ADR 0009 section 2, "the client rule that makes this safe").
    func isSatisfied(by record: AccountProjectRecord) -> Bool {
        if deleted { return record.deleted }
        guard !record.deleted else { return false }
        if let name, record.name != name { return false }
        if let archived, record.archived != archived { return false }
        return true
    }
}

/// Everything project synchronisation keeps per account, inside the cache file that
/// `AccountCalendarCache` already partitions by origin and user.
struct AccountProjectSyncState: Codable, Equatable {
    var pairs: [ProjectPair] = []
    var records: [AccountProjectRecord] = []
    var queue: [ProjectMutation] = []
    /// The account version the project list was last fetched at. Separate from the meeting
    /// version: the account version is shared, so reusing it would report a false "unchanged".
    var version: String?
    var reconciledAt: Double?
    var syncedAt: Double?
    /// Mac projects a receipt replay unbound on purpose. They are never adopted again, or the
    /// archived copy an undone adoption leaves behind would adopt the same record at once.
    var detached: [String] = []

    init() {}

    /// Decoded field by field so a cache file written before a later field exists still opens.
    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case pairs, records, queue, version, reconciledAt, syncedAt, detached }
        let container = try decoder.container(keyedBy: Keys.self)
        func value<T: Decodable>(_ key: Keys, _ type: T.Type) -> T? {
            ((try? container.decodeIfPresent(T.self, forKey: key)) ?? nil)
        }
        pairs = value(.pairs, [ProjectPair].self) ?? []
        records = value(.records, [AccountProjectRecord].self) ?? []
        queue = value(.queue, [ProjectMutation].self) ?? []
        version = value(.version, String.self)
        reconciledAt = value(.reconciledAt, Double.self)
        syncedAt = value(.syncedAt, Double.self)
        detached = value(.detached, [String].self) ?? []
    }

    var pending: [ProjectMutation] { queue.filter { !$0.conflict } }
    var conflicts: [ProjectMutation] { queue.filter(\.conflict) }
    func pair(forSlug slug: String) -> ProjectPair? { pairs.first { $0.localSlug == slug } }
    func pair(forAccount id: String) -> ProjectPair? { pairs.first { $0.accountId == id } }
}

/// What the Projects area shows about synchronisation.
enum ProjectSyncStatus: Equatable {
    /// No account, or a service without `features.projectSync`. Nothing changes in the app.
    case off
    /// The one-time "Sincronizar proyectos" step has not been confirmed yet.
    case needsReconciliation
    case pending(Int)
    case needsAttention(Int)
    case synced(Date?)
}

/// The preview ADR 0009 section 3 requires before the first synchronisation writes anything, and
/// the same converging plan on every later sync.
struct ProjectReconciliationPlan: Equatable {
    enum Step: Equatable {
        /// A service project whose name key matches an unbound Mac project: bind, push nothing.
        case adoptExisting(localSlug: String, accountId: String, name: String, localArchived: Bool)
        /// A live service project sitting at the id this Mac derives from the slug — a label an
        /// older build minted from a meeting write. It is this Mac's own project, so the Mac name
        /// stands and travels as an ordinary rename; nothing is adopted and no copy is made.
        case bindDerived(localSlug: String, accountId: String, name: String)
        /// A service project with no Mac counterpart becomes one.
        case createLocally(accountId: String, name: String, displayName: String, archived: Bool)
        /// A Mac project the service does not have, pushed at the id the account derives.
        case createOnService(localSlug: String, accountId: String, name: String, archived: Bool)
        /// An incoming tombstone. `AliasStore` has no removal and the slug is still referenced by
        /// assignments, notes and recording folders, so the Mac archives and unbinds instead.
        case archiveLocally(localSlug: String, accountId: String, name: String)
    }

    var steps: [Step] = []
    /// Mac projects that normalise to one key. Adopting the first would make the map many-to-one
    /// and quietly merge them, so nothing of theirs is pushed or adopted until the user decides.
    var collisions: [[String]] = []
    /// Live service rows with no name. Reported, never acted on.
    var unnamed: [String] = []

    var isEmpty: Bool { steps.isEmpty && collisions.isEmpty && unnamed.isEmpty }
    var isBlocked: Bool { !collisions.isEmpty }
}

enum ProjectReconciliation {
    /// Pull, adopt by name, push only what is left — the three steps of ADR 0009 section 3, as a
    /// pure function so the preview and the applied result cannot disagree.
    static func plan(local: [Project], records: [AccountProjectRecord], pairs: [ProjectPair],
                     referenced: Set<String>, detached: Set<String> = [],
                     derivedId: (Project) -> String) -> ProjectReconciliationPlan {
        var plan = ProjectReconciliationPlan()
        let byAccountId = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pairedSlugs = Set(pairs.map(\.localSlug))
        let pairedIds = Set(pairs.map(\.accountId))
        plan.unnamed = records.filter { !$0.deleted && $0.name == nil }.map(\.id).sorted()

        for pair in pairs.sorted(by: { $0.localSlug < $1.localSlug }) where byAccountId[pair.accountId]?.deleted == true {
            plan.steps.append(.archiveLocally(localSlug: pair.localSlug, accountId: pair.accountId, name: pair.name))
        }

        func boundID(_ project: Project) -> String {
            pairs.first { $0.localSlug == project.id }?.accountId ?? derivedId(project)
        }
        // An archived project is pushed only when an account meeting already references it.
        let pushable = local.filter { !$0.isArchived || referenced.contains(boundID($0)) }
        var byKey: [String: [Project]] = [:]
        for project in pushable {
            let key = ProjectNameKey.key(project.name)
            guard !key.isEmpty else { continue }
            byKey[key, default: []].append(project)
        }
        var colliding = Set<String>()
        for group in byKey.values where group.count > 1 {
            guard group.contains(where: { !pairedSlugs.contains($0.id) }) else { continue }
            plan.collisions.append(group.map(\.id).sorted())
            colliding.formUnion(group.map(\.id))
        }
        plan.collisions.sort { ($0.first ?? "") < ($1.first ?? "") }

        // A key a bound project already holds is spoken for: pushing another local project at it
        // would be answered with `name_taken` and adopt the wrong record.
        var takenKeys = Set(pairs.compactMap { byAccountId[$0.accountId]?.nameKey })
        var adoptedIds = Set<String>()
        var adoptedSlugs = Set<String>()
        var pool = local
        // Adoption looks at every unbound Mac project, archived ones included: only the push is
        // restricted to the live and the referenced. A live project is preferred when two of them
        // normalise alike, which only an archived one can do without being a blocking collision.
        let unbound = local
            .filter { !pairedSlugs.contains($0.id) && !colliding.contains($0.id) && !detached.contains($0.id) }
            .sorted { ($0.isArchived ? 1 : 0, $0.id) < ($1.isArchived ? 1 : 0, $1.id) }
        let pushableUnbound = unbound.filter { project in pushable.contains { $0.id == project.id } }
        let usable = records.filter(\.isUsable).sorted { $0.id < $1.id }

        for project in unbound {
            let key = ProjectNameKey.key(project.name)
            guard !key.isEmpty else { continue }
            guard let match = usable.first(where: {
                $0.nameKey == key && !pairedIds.contains($0.id) && !adoptedIds.contains($0.id)
            }) else { continue }
            adoptedIds.insert(match.id)
            adoptedSlugs.insert(project.id)
            takenKeys.insert(key)
            // Where the two spellings differ the service's wins, because the record is the shared
            // one; the Mac keeps the old spelling as a project-name alias. Archived is the one
            // exception: an account that still uses the project un-archives it (ADR section 1).
            plan.steps.append(.adoptExisting(localSlug: project.id, accountId: match.id,
                                             name: match.name ?? project.name,
                                             localArchived: match.archived && project.isArchived))
        }

        // A project renamed since an older build minted its label still owns the derived id, so
        // the Mac binds to it rather than pushing a create that can only lose, and rather than
        // copying that label in as a second Mac project.
        for project in unbound where !adoptedSlugs.contains(project.id) {
            let id = derivedId(project)
            guard let match = usable.first(where: {
                $0.id == id && !pairedIds.contains($0.id) && !adoptedIds.contains($0.id)
            }), let name = match.name else { continue }
            adoptedIds.insert(match.id)
            adoptedSlugs.insert(project.id)
            if let key = match.nameKey { takenKeys.insert(key) }
            takenKeys.insert(ProjectNameKey.key(project.name))
            plan.steps.append(.bindDerived(localSlug: project.id, accountId: match.id, name: name))
        }

        for record in usable where !pairedIds.contains(record.id) && !adoptedIds.contains(record.id) {
            guard let name = record.name else { continue }
            let display = availableDisplayName(name, in: pool)
            pool.append(Project(id: "pending:" + record.id, name: display, aliases: []))
            takenKeys.insert(ProjectNameKey.key(name))
            plan.steps.append(.createLocally(accountId: record.id, name: name,
                                             displayName: display, archived: record.archived))
        }

        for project in pushableUnbound where !adoptedSlugs.contains(project.id) {
            let key = ProjectNameKey.key(project.name)
            guard !key.isEmpty, !takenKeys.contains(key) else { continue }
            takenKeys.insert(key)
            plan.steps.append(.createOnService(localSlug: project.id, accountId: derivedId(project),
                                               name: project.name, archived: project.isArchived))
        }
        return plan
    }

    /// Ordinary local edits, derived rather than hooked onto each editor: the difference between
    /// `aliases.json` and the state the map says this Mac and the service last agreed on.
    static func edits(local: [Project], pairs: [ProjectPair], queued: Set<String>) -> [ProjectMutation] {
        var result: [ProjectMutation] = []
        for pair in pairs.sorted(by: { $0.localSlug < $1.localSlug }) {
            guard !queued.contains(pair.localSlug),
                  let project = local.first(where: { $0.id == pair.localSlug }) else { continue }
            let renamed = project.name != pair.name
            let rearchived = project.isArchived != pair.archived
            guard renamed || rearchived else { continue }
            result.append(.init(accountId: pair.accountId, localSlug: pair.localSlug, baseRevision: pair.revision,
                                name: renamed ? project.name : nil, archived: rearchived ? project.isArchived : nil))
        }
        return result
    }

    /// A fresh slug for a project the service originated. Deliberately not
    /// `AliasStore.createProject(named:)`, which resolves an existing project by display name and
    /// alias: that would merge by something other than the name key.
    static func uniqueSlug(_ name: String, in projects: [Project]) -> String {
        let base = AliasStore.stableSlug(name).isEmpty ? "project" : AliasStore.stableSlug(name)
        var slug = base
        let taken = Set(projects.map(\.id))
        while taken.contains(slug) { slug = base + "-" + String(UUID().uuidString.prefix(6)).lowercased() }
        return slug
    }

    /// `AliasStore` cannot hold two projects with one display name, so an incoming name that is
    /// already taken locally gets a suffix. The suffix is local and is never pushed.
    static func availableDisplayName(_ name: String, in projects: [Project]) -> String {
        guard AliasStore.project(resolving: name, in: projects) != nil else { return name }
        var suffix = 2
        while AliasStore.project(resolving: "\(name) (\(suffix))", in: projects) != nil, suffix < 100 { suffix += 1 }
        return "\(name) (\(suffix))"
    }
}

/// How one `PUT projects/:id` answer is read. Every outcome is decided by comparing the row the
/// service returned to the change this Mac intended, which is what makes the queue idempotent
/// without a mutation-receipt table (ADR 0009 section 2).
enum ProjectWriteOutcome: Equatable {
    /// The service holds the intended state, whether this attempt or an earlier one applied it.
    case acknowledged(AccountProjectRecord)
    /// Another project already holds the name: bind to it and re-point local references.
    case adopt(AccountProjectRecord)
    /// This Mac's derived id is already a live project under another name — a label an older build
    /// minted from a meeting write. Bind to it; the local name is pushed as an ordinary rename.
    case bind(AccountProjectRecord)
    /// The derived id is a tombstone and is never resurrected: create at a fresh random id.
    case retryWithNewID
    case parked(ProjectConflictNote, AccountProjectRecord?, meetings: Int?)
    /// Transport or server trouble: the entry stays pending and is sent again.
    case retryLater

    static func parked(_ note: ProjectConflictNote, _ record: AccountProjectRecord? = nil) -> Self {
        .parked(note, record, meetings: nil)
    }
}

extension ProjectWriteOutcome {
    static func read(status: Int, error: String?, record: AccountProjectRecord?, meetings: Int?,
                     for mutation: ProjectMutation) -> ProjectWriteOutcome {
        if (200..<300).contains(status) {
            guard let record else { return .parked(.rejected) }
            return .acknowledged(record)
        }
        if status == 409 {
            switch error {
            case "name_taken":
                guard let record else { return .parked(.nameTaken) }
                // The service answers a replayed create with the record this Mac already owns.
                if record.id == mutation.accountId { return .acknowledged(record) }
                return mutation.isCreate ? .adopt(record) : .parked(.nameTaken, record)
            case "revision_conflict":
                guard let record else { return .parked(.revisionConflict) }
                if mutation.isCreate {
                    if record.deleted { return .retryWithNewID }
                    // A live row with no name is a service-side desync, not something to bind to.
                    return record.name == nil ? .parked(.rejected, record) : .bind(record)
                }
                // Satisfied first, so a replayed delete reads as "it landed" rather than as news.
                if mutation.isSatisfied(by: record) { return .acknowledged(record) }
                if record.deleted { return .parked(.deletedOnService, record) }
                return .parked(.revisionConflict, record)
            case "project_in_use":
                return .parked(.inUse, nil, meetings: meetings)
            default:
                return .parked(.rejected, record)
            }
        }
        // The rule the meeting queue already uses: a client error is parked, everything else waits.
        if (400..<500).contains(status), ![401, 408, 425, 429].contains(status) {
            return .parked(.rejected, record)
        }
        return .retryLater
    }
}

/// One line per project of what the first synchronisation did, kept outside the account cache
/// partition so signing out does not erase it. Replaying a line is how an adoption is undone,
/// which is the single irreversible step of ADR 0009 (section 3).
struct ProjectSyncReceiptEntry: Codable, Equatable, Identifiable {
    enum Outcome: String, Codable { case adoptedExisting, createdOnService, createdLocally, archivedLocally }

    var id: String = UUID().uuidString.lowercased()
    var at: Double
    var outcome: Outcome
    var accountId: String
    var localSlug: String
    var name: String
    var revertedAt: Double?
}

struct ProjectSyncReceiptStore {
    let root: URL

    func file(partition: String) -> URL {
        root.appendingPathComponent(partition).appendingPathExtension("json")
    }

    func load(partition: String) -> [ProjectSyncReceiptEntry] {
        let url = file(partition: partition)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([ProjectSyncReceiptEntry].self, from: data) else { return [] }
        return entries
    }

    func save(_ entries: [ProjectSyncReceiptEntry], partition: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = file(partition: partition)
        try JSONEncoder().encode(entries).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func append(_ entries: [ProjectSyncReceiptEntry], partition: String) throws {
        guard !entries.isEmpty else { return }
        try save(load(partition: partition) + entries, partition: partition)
    }
}
