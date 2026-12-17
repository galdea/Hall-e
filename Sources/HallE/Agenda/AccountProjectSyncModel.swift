import Foundation

enum ProjectSyncError: LocalizedError, Equatable {
    case inactive
    case collision
    case notSynchronised
    case projectInUse(Int)
    case notRevertible

    var errorDescription: String? {
        switch self {
        case .inactive:
            PublicUICopy.text("Connect your account to sync projects.", "Conecta tu cuenta para sincronizar proyectos.")
        case .collision:
            PublicUICopy.text("Two projects on this Mac share one name once accents and capitals are ignored. Merge or rename them first.",
                              "Dos proyectos de este Mac comparten un nombre al ignorar tildes y mayúsculas. Únelos o renómbralos primero.")
        case .notSynchronised:
            PublicUICopy.text("This project is not synced with your account yet.", "Este proyecto aún no está sincronizado con tu cuenta.")
        case .projectInUse(let meetings):
            PublicUICopy.text("Only an empty project can be deleted. \(meetings) meeting(s) still use it; reassign them or archive the project.",
                              "Solo se puede eliminar un proyecto vacío. Aún lo usan \(meetings) reunión(es); reasígnalas o archiva el proyecto.")
        case .notRevertible:
            PublicUICopy.text("This step cannot be undone from the sync record.", "Este paso no se puede deshacer desde el registro de sincronización.")
        }
    }
}

@MainActor
extension AccountAgendaModel {
    // MARK: - Reading

    var projectSyncState: AccountProjectSyncState { cache.projectSync ?? .init() }

    /// Project synchronisation only runs for a connected account on a service that offers it.
    /// Without one the Mac directory is never read or written and nothing in the app changes.
    var projectSyncActive: Bool { directory != nil && account != nil && features.projectSync }

    var projectConflicts: [ProjectMutation] { projectSyncState.conflicts }

    /// Projects whose account name `AliasStore` refused because another project already resolves
    /// to it. They are shown with a Mac-only name until the user resolves the duplicate.
    var projectsHoldingALocalName: [ProjectPair] {
        projectSyncState.pairs.filter(\.holdsLocalName).sorted { $0.localSlug < $1.localSlug }
    }

    var undoableAdoptions: [ProjectSyncReceiptEntry] {
        projectReceipts.filter { $0.outcome == .adoptedExisting && $0.revertedAt == nil }
    }

    var projectReceipts: [ProjectSyncReceiptEntry] {
        guard let receipts, let partition else { return [] }
        return receipts.load(partition: partition)
    }

    /// The plan of ADR 0009 section 3: what the next synchronisation would adopt, create and
    /// archive. Shown as the preview before the first run and used to drive every later one.
    func projectPlan(_ state: AccountProjectSyncState? = nil) -> ProjectReconciliationPlan {
        guard let directory, let account else { return .init() }
        let state = state ?? projectSyncState
        let referenced = Set(cache.meetings.filter { !$0.deleted }.compactMap { $0.project?.id })
            .union(cache.pending.compactMap { $0.meeting.project?.id })
        return ProjectReconciliation.plan(
            local: directory.projects, records: state.records, pairs: state.pairs, referenced: referenced,
            detached: Set(state.detached),
            derivedId: { AccountProject.accountID(for: $0, map: state.pairs, account: account) })
    }

    var projectSyncStatus: ProjectSyncStatus {
        guard projectSyncActive else { return .off }
        let state = projectSyncState
        guard state.reconciledAt != nil else { return .needsReconciliation }
        let plan = projectPlan(state)
        let attention = state.conflicts.count + plan.collisions.count + plan.unnamed.count
            + state.pairs.filter(\.holdsLocalName).count
        if attention > 0 { return .needsAttention(attention) }
        if !state.pending.isEmpty { return .pending(state.pending.count) }
        return .synced(state.syncedAt.map { Date(timeIntervalSince1970: $0) })
    }

    // MARK: - User actions

    /// The explicit "Sincronizar proyectos" step. It refuses while two Mac projects normalise to
    /// one key, because adopting one of them would quietly merge the pair.
    func confirmProjectReconciliation() async {
        await run {
            guard self.projectSyncActive else { throw ProjectSyncError.inactive }
            guard !self.projectPlan().isBlocked else { throw ProjectSyncError.collision }
            try self.applyProjectPlan()
            var state = self.projectSyncState
            state.reconciledAt = Date().timeIntervalSince1970
            try self.saveProjects(state)
            try await self.synchronize(force: true)
        }
    }

    /// Keeps the service's row, or sends the parked change again rebased on it.
    func resolveProjectConflict(_ mutation: ProjectMutation, keepServer: Bool) throws {
        var state = projectSyncState
        guard let index = state.queue.firstIndex(where: { $0.id == mutation.id && $0.conflict }) else {
            throw AccountAgendaError.pending
        }
        let record = state.records.first { $0.id == mutation.accountId }
        state.queue.remove(at: index)
        if keepServer {
            if let record { adoptServerRow(record, slug: mutation.localSlug, into: &state) }
        } else {
            guard let record else { throw AccountAgendaError.pending }
            var retried = mutation
            retried.id = UUID().uuidString.lowercased()
            retried.baseRevision = record.revision
            retried.conflict = false
            retried.note = nil
            retried.meetings = nil
            if record.deleted {
                // ADR 0009 section 3: the delete won, so trying again recreates the project as a
                // new one with a new id. A tombstone is never resurrected.
                guard !mutation.deleted, let directory,
                      var revived = directory.projects.first(where: { $0.id == mutation.localSlug })
                else { throw AccountAgendaError.pending }
                retried.accountId = UUID().uuidString.lowercased()
                retried.baseRevision = 0
                retried.name = revived.name
                retried.archived = false
                // The tombstone archived it on arrival; recreating it brings it back.
                revived.isArchived = false
                try directory.updateThrowing(revived)
                directoryRevision += 1
            }
            state.queue.append(retried)
        }
        try saveProjects(state)
    }

    /// Only an empty project can be deleted, from either device (ADR 0009 section 6). The Mac
    /// checks what it knows before queueing; the service is the authority and answers
    /// `project_in_use` when a meeting this Mac has not seen still references it.
    func deleteProject(_ project: Project) throws {
        guard projectSyncActive else { throw ProjectSyncError.inactive }
        var state = projectSyncState
        guard let pair = state.pair(forSlug: project.id) else { throw ProjectSyncError.notSynchronised }
        let linked = cache.meetings.filter { !$0.deleted && $0.project?.id == pair.accountId }.count
        guard linked == 0 else { throw ProjectSyncError.projectInUse(linked) }
        state.queue.removeAll { $0.localSlug == project.id }
        state.queue.append(.init(accountId: pair.accountId, localSlug: project.id,
                                 baseRevision: pair.revision, deleted: true))
        try saveProjects(state)
        projectMessage = PublicUICopy.text("Saved on this Mac. Waiting to sync.",
                                           "Guardada en este Mac. Pendiente de sincronización.")
    }

    /// Replays one receipt line to undo an adoption: unbind the pair, archive the local copy and
    /// start again from a new project. The new project takes a distinct name, so the next sync
    /// does not simply adopt the same record again.
    func revertProjectAdoption(_ entry: ProjectSyncReceiptEntry) throws {
        guard let directory, let receipts, let partition else { throw ProjectSyncError.inactive }
        guard entry.outcome == .adoptedExisting, entry.revertedAt == nil else { throw ProjectSyncError.notRevertible }
        var state = projectSyncState
        state.pairs.removeAll { $0.localSlug == entry.localSlug && $0.accountId == entry.accountId }
        state.queue.removeAll { $0.localSlug == entry.localSlug }
        // The archived copy keeps the adopted name, so without this the next reconciliation would
        // adopt the very same record again and undo the undo.
        if !state.detached.contains(entry.localSlug) { state.detached.append(entry.localSlug) }
        if var adopted = directory.projects.first(where: { $0.id == entry.localSlug }) {
            adopted.isArchived = true
            try? directory.updateThrowing(adopted)
            directoryRevision += 1
        }
        let display = ProjectReconciliation.availableDisplayName(entry.name, in: directory.projects)
        let slug = ProjectReconciliation.uniqueSlug(display, in: directory.projects)
        try directory.updateThrowing(Project(id: slug, name: display,
                                             aliases: [ProjectAlias(display, .projectName, .strong)]))
        directoryRevision += 1
        try saveProjects(state)
        var lines = receipts.load(partition: partition)
        if let index = lines.firstIndex(where: { $0.id == entry.id }) {
            lines[index].revertedAt = Date().timeIntervalSince1970
            try receipts.save(lines, partition: partition)
        }
    }

    // MARK: - Synchronisation

    func synchronizeProjects(_ account: AccountConnection, api: AccountAPI) async throws {
        guard let directory, projectSyncActive else { return }
        directory.reload()
        // Local edits are queued before anything is sent, so a rename made while the service is
        // unreachable is already on disk when the app is next opened.
        let reconciled = projectSyncState.reconciledAt != nil
        if reconciled { try enqueueProjectEdits() }
        try await fetchProjects(account, api: api)
        guard self.account == account else { return }
        try applyServerProjects()
        if reconciled {
            try applyProjectPlan()
            try enqueueProjectEdits()
            try await sendProjectQueue(account, api: api)
        }
        guard self.account == account else { return }
        var state = projectSyncState
        state.syncedAt = Date().timeIntervalSince1970
        try saveProjects(state)
        projectMessage = ""
    }

    func saveProjects(_ state: AccountProjectSyncState) throws {
        var next = cache
        next.projectSync = state
        try update(next)
    }

    /// `GET projects`, gated by the account version. The version is shared with the agenda, so it
    /// is kept separately here: reusing the meeting one would report a false "unchanged".
    private func fetchProjects(_ account: AccountConnection, api: AccountAPI) async throws {
        struct Response: Decodable {
            var projects: [AccountProjectRecord]?
            var unchanged: Bool?
            var version: String?
        }
        let since = projectSyncState.version
        let query = since.map { [URLQueryItem(name: "since", value: $0)] } ?? []
        let remote = try await api.json(Response.self, "GET", "projects", token: account.credentials.token, query: query)
        guard self.account == account, cacheReady else { return }
        if remote.unchanged == true {
            guard since != nil, since == remote.version, remote.projects == nil else {
                throw AccountAgendaError.invalidResponse
            }
            return
        }
        guard let projects = remote.projects else { throw AccountAgendaError.invalidResponse }
        var state = projectSyncState
        state.records = projects
        state.version = remote.version
        try saveProjects(state)
    }

    /// Renames, archives and tombstones made on another device, for projects already bound. A
    /// project with a queued change is left alone: its own `PUT` decides who wins.
    private func applyServerProjects() throws {
        guard let directory else { return }
        var state = projectSyncState
        let queued = Set(state.queue.map(\.localSlug))
        var changed = false
        for pair in state.pairs where !queued.contains(pair.localSlug) {
            guard let record = state.records.first(where: { $0.id == pair.accountId }), !record.deleted,
                  let name = record.name else { continue }
            // A pair holding a name of its own takes it as soon as the project that refused it
            // stops resolving to that name, so the account name lands without a further edit
            // anywhere. Asked here rather than retried blindly: a hold that still stands must not
            // rewrite `aliases.json` on every poll.
            let holder = AliasStore.project(resolving: name, in: directory.projects)
            let freeNow = pair.holdsLocalName && (holder == nil || holder?.id == pair.localSlug)
            guard freeNow || name != pair.name || record.archived != pair.archived
                    || record.revision != pair.revision else { continue }
            adoptServerRow(record, slug: pair.localSlug, into: &state)
            changed = true
        }
        if changed { try saveProjects(state) }
    }

    /// Writes one service row into the Mac directory and the map. The directory refuses a display
    /// name another project already resolves to, and then the Mac keeps its own name and says so.
    private func adoptServerRow(_ record: AccountProjectRecord, slug: String, into state: inout AccountProjectSyncState) {
        guard let directory, let name = record.name, !record.deleted else { return }
        var held = false
        if var project = directory.projects.first(where: { $0.id == slug }) {
            let localName = project.name
            let localArchived = project.isArchived
            project.name = name
            project.isArchived = record.archived
            do {
                try directory.updateThrowing(project)
                directoryRevision += 1
            } catch {
                held = true
                // The name is refused, but `archived` is shared and must still land: leaving it
                // behind would make the next diff send it back and undo the other device's edit.
                if localArchived != record.archived {
                    project.name = localName
                    try? directory.updateThrowing(project)
                    directoryRevision += 1
                }
            }
        }
        state.pairs.removeAll { $0.localSlug == slug || $0.accountId == record.id }
        state.pairs.append(.init(accountId: record.id, localSlug: slug, name: name,
                                 archived: record.archived, revision: record.revision,
                                 nameConflict: held ? true : nil,
                                 heldName: held ? directory.projects.first { $0.id == slug }?.name : nil))
    }

    /// Applies the reconciliation plan: adopt by name, copy service projects in, archive what the
    /// service deleted, and queue what is left. While two Mac projects normalise to one key
    /// nothing is pushed, but what comes from the service still arrives.
    func applyProjectPlan() throws {
        guard let directory, let account else { return }
        var next = cache
        var state = next.projectSync ?? .init()
        let plan = projectPlan(state)
        guard !plan.steps.isEmpty else { return }
        var entries: [ProjectSyncReceiptEntry] = []
        let now = Date().timeIntervalSince1970

        for step in plan.steps {
            switch step {
            case .adoptExisting(let slug, let id, let name, let localArchived):
                guard let record = state.records.first(where: { $0.id == id }) else { continue }
                let previous = AccountProject.accountID(for: Project(id: slug, name: name, aliases: []),
                                                        map: state.pairs, account: account)
                var archivedRecord = record
                archivedRecord.archived = localArchived
                adoptServerRow(archivedRecord, slug: slug, into: &state)
                // The map decides `archived` with the service; the local flag is the one the plan
                // chose, so a project either device still uses comes back from the archive.
                if let index = state.pairs.firstIndex(where: { $0.localSlug == slug }) {
                    state.pairs[index].archived = record.archived
                }
                repointPendingProject(from: previous, to: id, name: name, in: &next)
                entries.append(.init(at: now, outcome: .adoptedExisting, accountId: id, localSlug: slug, name: name))

            case .bindDerived(let slug, let id, let name):
                guard let record = state.records.first(where: { $0.id == id }) else { continue }
                // This Mac's own label: the map takes the service's state as the agreed base and
                // the local name travels as an ordinary rename on the next pass. No receipt line,
                // because nothing was adopted from another device and nothing was copied in.
                state.pairs.removeAll { $0.localSlug == slug || $0.accountId == id }
                state.pairs.append(.init(accountId: id, localSlug: slug, name: name,
                                         archived: record.archived, revision: record.revision))

            case .createLocally(let id, let name, let displayName, let archived):
                guard let record = state.records.first(where: { $0.id == id }) else { continue }
                let slug = ProjectReconciliation.uniqueSlug(displayName, in: directory.projects)
                let created = Project(id: slug, name: displayName,
                                      aliases: [ProjectAlias(displayName, .projectName, .strong)],
                                      isArchived: archived)
                do { try directory.updateThrowing(created) } catch { continue }
                directoryRevision += 1
                state.pairs.removeAll { $0.localSlug == slug || $0.accountId == id }
                state.pairs.append(.init(accountId: id, localSlug: slug, name: name, archived: archived,
                                         revision: record.revision,
                                         nameConflict: displayName == name ? nil : true,
                                         heldName: displayName == name ? nil : displayName))
                entries.append(.init(at: now, outcome: .createdLocally, accountId: id, localSlug: slug, name: displayName))

            case .createOnService(let slug, let id, let name, let archived):
                guard !plan.isBlocked, !state.queue.contains(where: { $0.localSlug == slug }) else { continue }
                state.queue.append(.init(accountId: id, localSlug: slug, baseRevision: 0,
                                         name: name, archived: archived))
                entries.append(.init(at: now, outcome: .createdOnService, accountId: id, localSlug: slug, name: name))

            case .archiveLocally(let slug, let id, let name):
                archiveLocally(slug)
                state.pairs.removeAll { $0.localSlug == slug }
                // A queued delete asked for exactly this, so the tombstone settles it. Anything
                // else is parked rather than dropped: the user is told the project was deleted
                // elsewhere and keeps the rename or archive they had made.
                state.queue.removeAll { $0.localSlug == slug && $0.deleted }
                for index in state.queue.indices where state.queue[index].localSlug == slug {
                    state.queue[index].conflict = true
                    state.queue[index].note = .deletedOnService
                }
                entries.append(.init(at: now, outcome: .archivedLocally, accountId: id, localSlug: slug, name: name))
            }
        }
        next.projectSync = state
        try update(next)
        if let receipts, let partition { try? receipts.append(entries, partition: partition) }
    }

    /// An adopted project changes the id this Mac sends. Meeting edits still waiting to sync are
    /// re-pointed so they link the adopted record rather than minting the old derived id again.
    private func repointPendingProject(from old: String, to new: String, name: String,
                                       in cache: inout AccountCalendarCache) {
        guard old != new else { return }
        for index in cache.pending.indices where cache.pending[index].meeting.project?.id == old {
            cache.pending[index].meeting.project = AccountProject(id: new, name: name)
        }
    }

    /// Ordinary local creates, renames and archives, derived from the directory rather than hooked
    /// onto each editor, so a change made anywhere in the app is queued on the next sync.
    private func enqueueProjectEdits() throws {
        guard let directory else { return }
        var state = projectSyncState
        let queued = Set(state.queue.map(\.localSlug))
        let edits = ProjectReconciliation.edits(local: directory.projects, pairs: state.pairs, queued: queued)
            .compactMap { edit -> ProjectMutation? in
                guard let pair = state.pair(forSlug: edit.localSlug), pair.holdsLocalName else { return edit }
                // A name the user has chosen since the hold began is an ordinary rename and
                // travels; it is also what ends the hold. The fallback the Mac settled for is not
                // the user's name and is never pushed, so only `archived` may travel with it.
                if let name = edit.name, pair.isChosen(name) { return edit }
                guard let archived = edit.archived else { return nil }
                var trimmed = edit
                trimmed.name = nil
                trimmed.archived = archived
                return trimmed
            }
        guard !edits.isEmpty else { return }
        state.queue.append(contentsOf: edits)
        try saveProjects(state)
    }

    private func sendProjectQueue(_ account: AccountConnection, api: AccountAPI) async throws {
        struct Answer: Decodable {
            var error: String?
            var project: AccountProjectRecord?
            var meetings: Int?
        }
        var attempts = 0
        while let mutation = projectSyncState.pending.first, attempts < 64 {
            attempts += 1
            guard self.account == account else { return }
            let (status, data) = try await api.result("PUT", "projects/\(mutation.accountId)",
                                                      token: account.credentials.token, body: mutation.body)
            guard self.account == account, cacheReady else { return }
            if status == 401 { throw AccountAgendaError.response(401, "session_expired") }
            let answer = try? JSONDecoder().decode(Answer.self, from: data)
            let outcome = ProjectWriteOutcome.read(status: status, error: answer?.error, record: answer?.project,
                                                   meetings: answer?.meetings, for: mutation)
            if outcome == .retryLater { return }
            try apply(outcome, to: mutation)
        }
    }

    private func apply(_ outcome: ProjectWriteOutcome, to mutation: ProjectMutation) throws {
        var next = cache
        var state = next.projectSync ?? .init()
        var receipt: [ProjectSyncReceiptEntry] = []
        func store(_ record: AccountProjectRecord) {
            state.records.removeAll { $0.id == record.id }
            state.records.append(record)
        }

        switch outcome {
        case .acknowledged(let record):
            store(record)
            state.queue.removeAll { $0.id == mutation.id }
            if record.deleted {
                // The Mac keeps its history: the slug still names assignments, notes and folders.
                archiveLocally(mutation.localSlug)
                state.pairs.removeAll { $0.localSlug == mutation.localSlug }
            } else {
                adoptServerRow(record, slug: mutation.localSlug, into: &state)
                if mutation.name != nil, let index = state.pairs.firstIndex(where: { $0.localSlug == mutation.localSlug }) {
                    // The name this Mac sent is the stored one, so the local spelling stands and
                    // any hold over it is over.
                    state.pairs[index].nameConflict = nil
                    state.pairs[index].heldName = nil
                }
            }
        case .adopt(let record):
            store(record)
            // Another Mac project already owns this record. Binding it a second time would make
            // the map many-to-one and silently merge the pair, so the user decides instead.
            guard !isTaken(record, by: mutation, in: state) else {
                park(.nameTaken, mutation, in: &state)
                break
            }
            state.queue.removeAll { $0.id == mutation.id }
            adoptServerRow(record, slug: mutation.localSlug, into: &state)
            repointPendingProject(from: mutation.accountId, to: record.id,
                                  name: record.name ?? mutation.name ?? "", in: &next)
            receipt.append(.init(at: Date().timeIntervalSince1970, outcome: .adoptedExisting,
                                 accountId: record.id, localSlug: mutation.localSlug,
                                 name: record.name ?? mutation.name ?? ""))
        case .bind(let record):
            store(record)
            // Two Mac projects can derive one id, and another may have adopted this record by
            // name in the same pass. Never take its pair: create at a fresh id instead.
            guard !isTaken(record, by: mutation, in: state) else {
                reissue(mutation, in: &state)
                break
            }
            state.queue.removeAll { $0.id == mutation.id }
            // This Mac's own derived id, already a label an older build minted from a meeting
            // write. Bind to it and let the next diff push the local name as a rename.
            state.pairs.removeAll { $0.localSlug == mutation.localSlug || $0.accountId == record.id }
            state.pairs.append(.init(accountId: record.id, localSlug: mutation.localSlug,
                                     name: record.name ?? mutation.name ?? "", archived: record.archived,
                                     revision: record.revision))
        case .retryWithNewID:
            // The derived id is a tombstone and is never resurrected.
            reissue(mutation, in: &state)
        case .parked(let note, let record, let meetings):
            if let record { store(record) }
            if let index = state.queue.firstIndex(where: { $0.id == mutation.id }) {
                state.queue[index].conflict = true
                state.queue[index].note = note
                state.queue[index].meetings = meetings
            }
            if note == .deletedOnService {
                archiveLocally(mutation.localSlug)
                state.pairs.removeAll { $0.localSlug == mutation.localSlug }
            }
        case .retryLater:
            return
        }
        next.projectSync = state
        try update(next)
        if let receipts, let partition { try? receipts.append(receipt, partition: partition) }
    }

    /// Whether another Mac project is already bound to this record. The map is one-to-one by
    /// construction (ADR 0009 section 1), and a second binding is what would merge two projects.
    private func isTaken(_ record: AccountProjectRecord, by mutation: ProjectMutation,
                         in state: AccountProjectSyncState) -> Bool {
        state.pairs.contains { $0.accountId == record.id && $0.localSlug != mutation.localSlug }
    }

    /// Sends the same change at a fresh account id, leaving the entry pending.
    private func reissue(_ mutation: ProjectMutation, in state: inout AccountProjectSyncState) {
        guard let index = state.queue.firstIndex(where: { $0.id == mutation.id }) else { return }
        state.queue[index].accountId = UUID().uuidString.lowercased()
        state.queue[index].baseRevision = 0
    }

    private func park(_ note: ProjectConflictNote, _ mutation: ProjectMutation,
                      in state: inout AccountProjectSyncState) {
        guard let index = state.queue.firstIndex(where: { $0.id == mutation.id }) else { return }
        state.queue[index].conflict = true
        state.queue[index].note = note
    }

    private func archiveLocally(_ slug: String) {
        guard let directory, var project = directory.projects.first(where: { $0.id == slug }), !project.isArchived
        else { return }
        project.isArchived = true
        try? directory.updateThrowing(project)
        directoryRevision += 1
    }
}
