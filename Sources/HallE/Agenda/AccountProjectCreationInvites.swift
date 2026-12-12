import Foundation

@MainActor
extension AccountAgendaModel {
    /// Explicit single-project creation. This never applies the bulk reconciliation plan or drains its queue.
    func createAndInvite(_ draft: ProjectCreationInviteDraft, account expected: AccountConnection,
                         store: ProjectCreationInviteStore = .init()) async throws -> ProjectCreationInviteDraft {
        let scope = AccountCalendarCache.partition(expected.origin, expected.credentials.userId)
        func current() -> Bool {
            self.account == expected && self.partition == scope && self.cacheReady && !expected.expired &&
                draft.scope == scope && draft.ownerUserID == expected.credentials.userId
        }
        guard current(), features.sharedProjects, features.projectSync, features.idempotentInvitations,
              directory != nil else { throw ProjectCreationInviteError.accountChanged }
        let api = AccountAPI(origin: expected.origin, session: contextTransportSession)
        struct Session: Decodable { var userId: String?; var features: AccountFeatures? }
        struct WriteAnswer: Decodable { var error: String?; var project: AccountProjectRecord? }
        struct Registry: Decodable { var projects: [AccountProjectRecord]? }
        func requireCurrent() throws { guard current() && !Task.isCancelled else { throw ProjectCreationInviteError.accountChanged } }
        func freshCapability() async throws {
            try requireCurrent()
            let result = try await api.json(Session.self, "GET", "auth/session", token: expected.credentials.token)
            try requireCurrent()
            guard result.userId == expected.credentials.userId, result.features?.sharedProjects == true,
                  result.features?.projectSync == true, result.features?.idempotentInvitations == true else {
                throw ProjectCreationInviteError.accountChanged
            }
        }
        func matches(_ row: AccountProjectRecord, _ draft: ProjectCreationInviteDraft) -> Bool {
            row.id.lowercased() == draft.accountProjectID && row.name == draft.project.name &&
                row.revision > 0 && !row.deleted && !row.archived
        }
        let workflow = ProjectCreationInviteWorkflow(
            store: store,
            isCurrent: current,
            ensureRegistry: { draft in
                try await freshCapability()
                let (status, data) = try await api.result("PUT", "projects/\(draft.accountProjectID)",
                    token: expected.credentials.token,
                    body: ["baseRevision": 0, "name": draft.project.name, "archived": false])
                try requireCurrent()
                let reply = try? JSONDecoder().decode(WriteAnswer.self, from: data)
                // The stable random ID is persisted before the request. A replay after a lost
                // response may report this exact ID/name as a revision conflict; never adopt by name.
                guard let record = reply?.project, matches(record, draft),
                      (200..<300).contains(status) || (status == 409 && reply?.error == "revision_conflict") else {
                    throw ProjectCreationInviteError.registryMismatch
                }
                return record
            },
            saveLocal: { draft, record in
                try requireCurrent()
                guard let directory = self.directory else { throw ProjectCreationInviteError.accountChanged }
                var state = self.projectSyncState
                guard !state.pairs.contains(where: { $0.localSlug == draft.project.id && $0.accountId != record.id }) &&
                      !state.pairs.contains(where: { $0.accountId == record.id && $0.localSlug != draft.project.id }) else {
                    throw ProjectCreationInviteError.registryMismatch
                }
                if let existing = directory.projects.first(where: { $0.id == draft.project.id }), existing != draft.project {
                    throw ProjectCreationInviteError.registryMismatch
                }
                try directory.updateThrowing(draft.project)
                state.records.removeAll { $0.id == record.id }
                state.records.append(record)
                state.pairs.removeAll { $0.localSlug == draft.project.id }
                state.pairs.append(.init(accountId: record.id, localSlug: draft.project.id, name: draft.project.name,
                                         archived: false, revision: record.revision))
                try self.saveProjects(state)
                try PeopleStore.shared.linkPeople(Set(draft.peopleIDs), to: draft.project.id)
                try SetupMailStore().add(draft.mailPeople, scope: scope, projectID: draft.project.id)
                try SetupRepositoryStore().add(draft.repositories, scope: scope, projectID: draft.project.id)
            },
            verifyRegistry: { draft, original in
                try await freshCapability()
                let registry = try await api.json(Registry.self, "GET", "projects", token: expected.credentials.token)
                try requireCurrent()
                let rows = registry.projects?.filter { $0.id.lowercased() == draft.accountProjectID } ?? []
                guard rows.count == 1, draft.matchesRegistry(rows[0], original: original) else {
                    throw ProjectCreationInviteError.registryMismatch
                }
            },
            recipientAlreadyPresent: { draft, email in
                try await freshCapability()
                let team = try await ProjectContextEngineClient.listMemberships(
                    origin: expected.origin, bearerToken: expected.credentials.token, projectId: draft.accountProjectID,
                    session: self.contextTransportSession, onMembershipRevoked: self.sharedProjectRevocationHandler)
                try requireCurrent()
                guard team.ownerUserId == expected.credentials.userId, team.projectId.lowercased() == draft.accountProjectID,
                      team.role == .owner, let pending = team.pendingInvitationEmails else {
                    throw ProjectCreationInviteError.registryMismatch
                }
                return pending.contains { $0.lowercased() == email } || team.memberships.contains {
                    $0.status != .revoked && $0.memberEmail?.lowercased() == email
                }
            },
            invite: { draft, email in
                try requireCurrent()
                return try await ProjectContextEngineClient.createInvitation(
                    origin: expected.origin, bearerToken: expected.credentials.token, projectId: draft.accountProjectID,
                    request: SharedProjectInvitationRequest(targetEmail: email, role: .member, historicalScope: .fromJoin),
                    session: self.contextTransportSession, onMembershipRevoked: self.sharedProjectRevocationHandler)
            })
        return try await workflow.run(draft)
    }
}
