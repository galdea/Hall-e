import Foundation

/// An explicitly approved batch. It is never driven by background sync. No invitation token or account credential is stored.
struct ProjectCreationInviteDraft: Codable, Equatable, Identifiable {
    enum Delivery: String, Codable { case pending, sending, confirmed, rejected, review }
    struct Recipient: Codable, Equatable, Identifiable {
        let email: String
        var delivery: Delivery = .pending
        var invitationID: String? = nil
        var id: String { email }
    }
    let scope: String
    let ownerUserID: String
    let project: Project
    let accountProjectID: String
    let peopleIDs: [String]
    let mailPeople: [GmailProjectPerson]
    let repositories: [SetupRepository]
    var registryAttempted = false
    var record: AccountProjectRecord? = nil
    var localSaved = false
    var recipients: [Recipient]
    var id: String { accountProjectID }

    var needsReview: [Recipient] { recipients.filter { $0.delivery == .sending || $0.delivery == .review } }
    var retryable: [Recipient] { recipients.filter { $0.delivery == .pending || $0.delivery == .rejected } }
    var isComplete: Bool { localSaved && recipients.allSatisfy { $0.delivery == .confirmed } }

    func matchesRegistry(_ current: AccountProjectRecord, original: AccountProjectRecord) -> Bool {
        current.id.lowercased() == accountProjectID && current.name == project.name &&
            current.revision == original.revision && current.revision > 0 && !current.deleted && !current.archived
    }

    static func addresses(_ values: [String], owner: String?) throws -> [String] {
        let owner = owner?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized = values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard !normalized.isEmpty, normalized.count <= 100,
              normalized.allSatisfy({ $0.utf8.count <= 254 && $0.range(of: #"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#, options: .regularExpression) != nil && $0 != owner }) else {
            throw ProjectCreationInviteError.invalidRecipients
        }
        return Array(Set(normalized)).sorted()
    }

    static func validLocalEmails(_ person: Person) -> [String] {
        Array(Set(person.emails.compactMap { try? addresses([$0], owner: nil).first }.compactMap { $0 })).sorted()
    }

    static func selectedLocalEmails(_ people: [Person], selectedPeople: Set<String>, chosenEmails: Set<String>) -> [String] {
        people.filter { selectedPeople.contains($0.id) && !$0.isArchived }.flatMap { person -> [String] in
            let emails = validLocalEmails(person)
            return emails.count == 1 ? emails : emails.filter { chosenEmails.contains($0) }
        }
    }
}

enum ProjectCreationInviteError: LocalizedError {
    case invalidRecipients, pendingDraft, accountChanged, registryMismatch, incomplete, needsReview
    var errorDescription: String? {
        switch self {
        case .invalidRecipients: return PublicUICopy.text("Choose valid recipient email addresses other than your own.", "Elige correos válidos que no sean el tuyo.")
        case .pendingDraft: return PublicUICopy.text("Finish or review the existing invitation draft first.", "Termina o revisa primero las invitaciones pendientes.")
        case .accountChanged: return PublicUICopy.text("The account changed. Return to the original account to continue.", "La cuenta cambió. Vuelve a la cuenta original para continuar.")
        case .registryMismatch: return PublicUICopy.text("The account could not confirm this project. No further invitations were sent. Earlier invitations, if any, remain; review the project and its team.", "La cuenta no pudo confirmar este proyecto. No se enviaron más invitaciones. Las invitaciones anteriores, si las hay, se conservan; revisa el proyecto y su equipo.")
        case .incomplete: return PublicUICopy.text("Some invitations still need attention. Retry only the remaining addresses.", "Algunas invitaciones necesitan atención. Reintenta solo los correos pendientes.")
        case .needsReview: return PublicUICopy.text("Some invitation results are unknown. Check the project team before deciding what to do; Imba-Context will not send them again automatically.", "No se conoce el resultado de algunas invitaciones. Revisa el equipo del proyecto antes de decidir; Imba-Context no las volverá a enviar automáticamente.")
        }
    }
}

struct ProjectCreationInviteStore {
    var root: URL = AppPaths.appSupport.appendingPathComponent("ProjectCreationInvites", isDirectory: true)
    private static let lock = NSLock()
    private func file(_ scope: String) throws -> URL {
        guard scope.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil else { throw ProjectCreationInviteError.accountChanged }
        return root.appendingPathComponent(scope).appendingPathExtension("json")
    }
    func load(scope: String) throws -> ProjectCreationInviteDraft? {
        let url = try file(scope)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let draft = try JSONDecoder().decode(ProjectCreationInviteDraft.self, from: Data(contentsOf: url))
        guard draft.scope == scope else { throw ProjectCreationInviteError.accountChanged }
        return draft
    }
    func save(_ draft: ProjectCreationInviteDraft) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = try file(draft.scope)
        try JSONEncoder().encode(draft).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func create(_ draft: ProjectCreationInviteDraft) throws {
        try Self.lock.withLock {
            guard try load(scope: draft.scope) == nil else { throw ProjectCreationInviteError.pendingDraft }
            try save(draft)
        }
    }
    func remove(scope: String) throws {
        let url = try file(scope)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

/// One explicit user action; closures make the exact sequencing and failure paths testable without a provider.
@MainActor
struct ProjectCreationInviteWorkflow {
    private static var activeScopes: Set<String> = []
    let store: ProjectCreationInviteStore
    let isCurrent: () -> Bool
    let ensureRegistry: (ProjectCreationInviteDraft) async throws -> AccountProjectRecord
    let saveLocal: (ProjectCreationInviteDraft, AccountProjectRecord) async throws -> Void
    let verifyRegistry: (ProjectCreationInviteDraft, AccountProjectRecord) async throws -> Void
    let recipientAlreadyPresent: (ProjectCreationInviteDraft, String) async throws -> Bool
    let invite: (ProjectCreationInviteDraft, String) async throws -> SharedProjectInvitationResponse

    func run(_ input: ProjectCreationInviteDraft) async throws -> ProjectCreationInviteDraft {
        guard Self.activeScopes.insert(input.scope).inserted else { throw ProjectCreationInviteError.pendingDraft }
        defer { Self.activeScopes.remove(input.scope) }
        guard var draft = try store.load(scope: input.scope), draft.accountProjectID == input.accountProjectID else {
            throw ProjectCreationInviteError.pendingDraft
        }
        guard UUID(uuidString: draft.accountProjectID)?.uuidString.lowercased() == draft.accountProjectID,
              !draft.ownerUserID.isEmpty, !draft.project.isArchived,
              !draft.project.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              draft.project.name.utf16.count <= 120, draft.project.name.rangeOfCharacter(from: .controlCharacters) == nil,
              try ProjectCreationInviteDraft.addresses(draft.recipients.map(\.email), owner: nil) == draft.recipients.map(\.email) else {
            throw ProjectCreationInviteError.registryMismatch
        }
        func current() throws { guard isCurrent() && !Task.isCancelled else { throw ProjectCreationInviteError.accountChanged } }
        try current()
        if draft.record == nil {
            draft.registryAttempted = true
            try store.save(draft)
            let record = try await ensureRegistry(draft)
            try current()
            guard record.id.lowercased() == draft.accountProjectID, record.name == draft.project.name,
                  record.revision == 1, !record.deleted, !record.archived else {
                throw ProjectCreationInviteError.registryMismatch
            }
            draft.record = record
            try store.save(draft)
        }
        guard let record = draft.record else { throw ProjectCreationInviteError.registryMismatch }
        // Verify the current account's registry on every explicit attempt; no reconciliation is run.
        try await verifyRegistry(draft, record)
        try current()
        if !draft.localSaved {
            try await saveLocal(draft, record)
            try current()
            draft.localSaved = true
            try store.save(draft)
        }
        for index in draft.recipients.indices {
            try current()
            guard [.pending, .rejected].contains(draft.recipients[index].delivery) else { continue }
            let email = draft.recipients[index].email
            try await verifyRegistry(draft, record)
            try current()
            let present = try await recipientAlreadyPresent(draft, email)
            try current()
            if present {
                // Email-only team data cannot prove that an existing grant has this scope.
                draft.recipients[index].delivery = .review
                try store.save(draft)
                continue
            }
            draft.recipients[index].delivery = .sending
            try store.save(draft) // A lost response must never be replayed blindly.
            do {
                let response = try await invite(draft, email)
                try current()
                guard response.ok, response.ownerUserId == draft.ownerUserID, response.projectId.lowercased() == draft.accountProjectID,
                      response.targetEmail.lowercased() == email, response.role == .member,
                      response.historicalScope == .fromJoin, !response.requiresApproval,
                      response.explicitItemIds.isEmpty, response.historyCutoffAt == nil,
                      !response.invitationId.isEmpty, response.expiresAt > Date().timeIntervalSince1970 * 1_000 else { throw ProjectCreationInviteError.needsReview }
                draft.recipients[index].delivery = .confirmed
                draft.recipients[index].invitationID = response.invitationId
                try store.save(draft)
            } catch {
                // Only a definitive client rejection is safe to repeat. Everything else may have been accepted.
                if isCurrent(), case ProjectContextClientError.apiError(409, "invitation_no_longer_active") = error {
                    draft.recipients[index].delivery = .review
                    try store.save(draft)
                } else if isCurrent(), case ProjectContextClientError.apiError(let status, _) = error,
                   (400..<500).contains(status), status != 408 {
                    draft.recipients[index].delivery = .rejected
                    try store.save(draft)
                }
                throw error
            }
        }
        if draft.isComplete { try store.remove(scope: draft.scope) }
        return draft
    }
}
