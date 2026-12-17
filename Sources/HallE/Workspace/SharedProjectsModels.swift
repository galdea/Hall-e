import Foundation

/// Evaluates whether the shared-projects UI should be visible.
/// Effective flag = `serverFeatures.sharedProjects || localSharedProjectsPreview` (OFF by default).
enum SharedProjectsFeatureGate {
    static func isUIEnabled(
        serverFeatures: AccountFeatures,
        defaults: UserDefaults = .standard
    ) -> Bool {
        serverFeatures.sharedProjects || defaults.bool(forKey: AppPreferences.localSharedProjectsPreviewKey)
    }

    static func isUIEnabled(
        serverEnabled: Bool,
        localPreviewEnabled: Bool
    ) -> Bool {
        serverEnabled || localPreviewEnabled
    }
}

/// Role in a shared project (`/account/v1/context/projects/:id/...`).
enum SharedProjectRole: String, Codable, CaseIterable, Identifiable, Sendable {
    case owner
    case admin
    case member
    case guest

    var id: String { rawValue }

    /// Roles assignable in invitations or role changes (ownership changes via `transfer-ownership`).
    static let assignableRoles: [SharedProjectRole] = [.admin, .member, .guest]

    var displayName: String {
        switch self {
        case .owner: PublicUICopy.text("Owner", "Propietario")
        case .admin: PublicUICopy.text("Co-admin", "Co-administrador")
        case .member: PublicUICopy.text("Member", "Miembro")
        case .guest: PublicUICopy.text("Guest", "Invitado")
        }
    }

    var canManageMembers: Bool { self == .owner || self == .admin }
    var canWriteContext: Bool { self != .guest }
    var canPublish: Bool { self != .guest }
    var canExport: Bool { self != .guest }
}

/// Historical visibility scope granted when joining or updating a member.
enum SharedProjectHistoricalScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case fromJoin = "from_join"
    case explicitSubset = "explicit_subset"
    case fullProject = "full_project"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fromJoin: PublicUICopy.text("From join", "Desde ingreso")
        case .explicitSubset: PublicUICopy.text("Subset", "Subconjunto")
        case .fullProject: PublicUICopy.text("Full history", "Historial completo")
        }
    }

    var detailDescription: String {
        switch self {
        case .fromJoin:
            PublicUICopy.text("Access only content from join date onward.",
                              "Accede solo al contenido desde la fecha de ingreso.")
        case .explicitSubset:
            PublicUICopy.text("Access only explicitly selected items.",
                              "Accede únicamente a los elementos seleccionados.")
        case .fullProject:
            PublicUICopy.text("Access the complete project history.",
                              "Accede al historial completo del proyecto.")
        }
    }
}

enum SharedProjectMembershipStatus: String, Codable, Equatable, Sendable {
    case active
    case pendingApproval = "pending_approval"
    case revoked

    var displayName: String {
        switch self {
        case .active: PublicUICopy.text("Active", "Activo")
        case .pendingApproval: PublicUICopy.text("Pending approval", "Pendiente de aprobación")
        case .revoked: PublicUICopy.text("Revoked", "Revocado")
        }
    }
}

struct SharedProjectMembership: Codable, Equatable, Identifiable, Sendable {
    var memberUserId: String
    var memberEmail: String?
    var role: SharedProjectRole
    var status: SharedProjectMembershipStatus
    var historicalScope: SharedProjectHistoricalScope
    var historyCutoffAt: String?
    var explicitItemIds: [String]
    var revision: Int
    var updatedAt: String
    var revokedAt: String?

    var id: String { memberUserId }
}

struct SharedProjectMembershipsResponse: Codable, Equatable, Sendable {
    var projectId: String
    var ownerUserId: String
    var role: SharedProjectRole
    var historicalScope: SharedProjectHistoricalScope
    var memberships: [SharedProjectMembership]
    var pendingInvitationEmails: [String]? = nil
}

struct SharedProjectInvitationRequest: Equatable, Sendable {
    var ownerUserId: String?
    var targetEmail: String
    var role: SharedProjectRole
    var historicalScope: SharedProjectHistoricalScope
    var historyCutoffAt: String?
    var explicitItemIds: [String]
    var requiresApproval: Bool
    var ttlMs: Int?
    /// Which of the inviter's own addresses the invitation is shown as coming from: the one they
    /// signed in with, when the app knows it.
    var inviterEmail: String? = nil

    init(
        ownerUserId: String? = nil,
        targetEmail: String,
        role: SharedProjectRole = .member,
        historicalScope: SharedProjectHistoricalScope = .fromJoin,
        historyCutoffAt: String? = nil,
        explicitItemIds: [String] = [],
        requiresApproval: Bool = false,
        ttlMs: Int? = nil,
        inviterEmail: String? = nil
    ) {
        self.ownerUserId = ownerUserId
        self.targetEmail = targetEmail
        self.role = role
        self.historicalScope = historicalScope
        self.historyCutoffAt = historyCutoffAt
        self.explicitItemIds = explicitItemIds
        self.requiresApproval = requiresApproval
        self.ttlMs = ttlMs
        self.inviterEmail = inviterEmail
    }
}

struct SharedProjectInvitationResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var invitationId: String
    var token: String
    var ownerUserId: String
    var projectId: String
    var targetEmail: String
    var role: SharedProjectRole
    var historicalScope: SharedProjectHistoricalScope
    var historyCutoffAt: String?
    var explicitItemIds: [String]
    var requiresApproval: Bool
    var expiresAt: Double
    /// The web link to hand to the invited person; absent when the service has no public origin.
    var url: String? = nil
}

struct AcceptInvitationResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var ownerUserId: String
    var projectId: String
    var memberUserId: String
    var role: SharedProjectRole
    var status: SharedProjectMembershipStatus
    var historicalScope: SharedProjectHistoricalScope
    var historyCutoffAt: String?
    var explicitItemIds: [String]
}

struct ApproveMembershipResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var projectId: String
    var ownerUserId: String
    var memberUserId: String
    var status: SharedProjectMembershipStatus
}

struct UpdateMembershipResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var projectId: String
    var ownerUserId: String
    var memberUserId: String
    var role: SharedProjectRole
    var historicalScope: SharedProjectHistoricalScope
    var historyCutoffAt: String?
    var explicitItemIds: [String]
    var revision: Int
}

struct TransferOwnershipResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var projectId: String
    var ownerUserId: String
    var previousOwnerUserId: String
    var newOwnerUserId: String
    var previousOwnerRole: SharedProjectRole
}

struct LeaveOrOffboardResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var projectId: String
    var ownerUserId: String
    var memberUserId: String
    var status: SharedProjectMembershipStatus
    var revision: Int
    var purgeCaches: Bool
    var revokedProjectId: String?
    var revokedShareTokens: [String]
}

struct ProjectAutoShareState: Codable, Equatable, Sendable {
    var ok: Bool?
    var projectId: String
    var ownerUserId: String
    var userId: String
    var autoShareProjectMeetings: Bool
    var internalDomains: [String]
    var updatedAt: String?
}

enum MeetingVisibilityMode: String, Codable, CaseIterable, Sendable {
    case privateDraft = "private_draft"
    case projectShared = "project_shared"
    case privateOverride = "private_override"

    var isPrivateException: Bool { self == .privateOverride }
}

enum CalendarAudienceNature: String, Codable, CaseIterable, Sendable {
    case unknown
    case `internal`
    case external

    var displayName: String {
        switch self {
        case .internal: PublicUICopy.text("Internal", "Interna")
        case .external: PublicUICopy.text("External", "Externa")
        case .unknown: PublicUICopy.text("No signal", "Sin señal")
        }
    }
}

struct CalendarSignalPayload: Codable, Equatable, Sendable {
    var invitedEmails: [String]
    var confirmedAttendees: [String]

    init(invitedEmails: [String] = [], confirmedAttendees: [String] = []) {
        self.invitedEmails = invitedEmails
        self.confirmedAttendees = confirmedAttendees
    }

    /// Deterministic local classification matching backend `classifyCalendarAudience`.
    func classifyAudience(internalDomains: [String], activeMemberEmails: [String]) -> CalendarAudienceNature {
        let invited = invitedEmails
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { $0.contains("@") }
        guard !invited.isEmpty else { return .unknown }
        let domainSet = Set(internalDomains.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "^@+", with: "", options: .regularExpression)
        }.filter { $0.contains(".") })
        let memberSet = Set(activeMemberEmails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        for email in invited {
            let domain = email.split(separator: "@").dropFirst().first.map(String.init) ?? ""
            if !memberSet.contains(email) && !domainSet.contains(domain) {
                return .external
            }
        }
        return .internal
    }
}

struct MeetingVisibilityState: Codable, Equatable, Sendable {
    var ok: Bool?
    var ownerUserId: String
    var projectOwnerUserId: String
    var projectId: String
    var meetingId: String
    var visibilityMode: MeetingVisibilityMode
    var audienceNature: CalendarAudienceNature
    var calendarInvitedEmails: [String]
    var confirmedAttendees: [String]
    var updatedAt: String?
}

/// Strictly separated epistemic categories (commercial/stakeholder interviews vs technical decisions vs GitHub technical evidence).
enum EpistemicArtifactKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case stakeholderInterview = "stakeholder_interview"
    case technicalDecision = "technical_decision"
    case technicalEvidence = "technical_evidence"

    var id: String { rawValue }

    var sectionTitle: String {
        switch self {
        case .stakeholderInterview:
            PublicUICopy.text("Commercial & stakeholder interviews", "Entrevistas comerciales")
        case .technicalDecision:
            PublicUICopy.text("Technical decisions", "Decisiones técnicas")
        case .technicalEvidence:
            PublicUICopy.text("Technical evidence · GitHub", "Evidencia técnica · GitHub")
        }
    }

    var badgeText: String {
        switch self {
        case .stakeholderInterview:
            PublicUICopy.text("Commercial interview", "Entrevista comercial")
        case .technicalDecision:
            PublicUICopy.text("Technical decision", "Decisión técnica")
        case .technicalEvidence:
            PublicUICopy.text("Technical evidence · GitHub", "Evidencia técnica · GitHub")
        }
    }

    var allowedClaimStatuses: [EpistemicClaimStatus] {
        switch self {
        case .stakeholderInterview:
            // Stakeholder interviews can never be marked accepted, pr_open, or implemented_verified.
            [.observedNeed, .hypothesis, .proposed, .superseded]
        case .technicalDecision:
            [.proposed, .accepted, .superseded, .hypothesis]
        case .technicalEvidence:
            [.prOpen, .implementedVerified, .superseded, .proposed]
        }
    }

    var defaultClaimStatus: EpistemicClaimStatus {
        switch self {
        case .stakeholderInterview: .observedNeed
        case .technicalDecision: .proposed
        case .technicalEvidence: .implementedVerified
        }
    }

    func isValid(claimStatus: EpistemicClaimStatus) -> Bool {
        allowedClaimStatuses.contains(claimStatus)
    }
}

enum EpistemicClaimStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case observedNeed = "observed_need"
    case hypothesis
    case proposed
    case accepted
    case superseded
    case prOpen = "pr_open"
    case implementedVerified = "implemented_verified"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .observedNeed: PublicUICopy.text("Observed need", "Necesidad observada")
        case .hypothesis: PublicUICopy.text("Hypothesis", "Hipótesis")
        case .proposed: PublicUICopy.text("Proposed", "Propuesta")
        case .accepted: PublicUICopy.text("Accepted", "Aceptada")
        case .superseded: PublicUICopy.text("Superseded", "Reemplazada")
        case .prOpen: PublicUICopy.text("PR open", "PR abierto")
        case .implementedVerified: PublicUICopy.text("Verified in code", "Verificada en código")
        }
    }
}

enum EpistemicItemVisibility: String, Codable, CaseIterable, Sendable {
    case privateDraft = "private_draft"
    case projectShared = "project_shared"
    case privateOverride = "private_override"
}

struct EpistemicContextItem: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var ownerUserId: String
    var projectId: String
    var artifactKind: EpistemicArtifactKind
    var claimStatus: EpistemicClaimStatus
    var title: String
    var bodyMd: String
    var supersedesItemId: String?
    var addressesItemId: String?
    var sourceType: String
    var sourceId: String
    var sourceRef: String
    var repoFullName: String
    var excerptQuote: String
    var untrustedEvidence: Bool
    var authorUserId: String
    var occurredAt: String
    var visibility: EpistemicItemVisibility
    var revokedAt: String?
    var revision: Int
    var createdAt: String
    var updatedAt: String
    var isImplementationVerified: Bool?
    var isClosedDecision: Bool?
}

struct EpistemicHierarchyBlock: Codable, Equatable, Sendable {
    var implementationVerified: Bool
    var technicalEvidence: [EpistemicContextItem]
    var technicalDecisions: [EpistemicContextItem]
    var stakeholderInterviews: [EpistemicContextItem]

    enum CodingKeys: String, CodingKey {
        case implementationVerified
        case technicalEvidence = "technical_evidence"
        case technicalDecisions = "technical_decisions"
        case stakeholderInterviews = "stakeholder_interviews"
    }

    init(
        implementationVerified: Bool = false,
        technicalEvidence: [EpistemicContextItem] = [],
        technicalDecisions: [EpistemicContextItem] = [],
        stakeholderInterviews: [EpistemicContextItem] = []
    ) {
        self.implementationVerified = implementationVerified
        self.technicalEvidence = technicalEvidence
        self.technicalDecisions = technicalDecisions
        self.stakeholderInterviews = stakeholderInterviews
    }
}

struct ProjectContextItemsResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var projectId: String
    var ownerUserId: String
    var role: SharedProjectRole
    var historicalScope: SharedProjectHistoricalScope
    var implementationVerified: Bool
    var technicalEvidence: [EpistemicContextItem]
    var technicalDecisions: [EpistemicContextItem]
    var stakeholderInterviews: [EpistemicContextItem]
    var items: [EpistemicContextItem]

    enum CodingKeys: String, CodingKey {
        case ok, projectId, ownerUserId, role, historicalScope, implementationVerified, items
        case technicalEvidence = "technical_evidence"
        case technicalDecisions = "technical_decisions"
        case stakeholderInterviews = "stakeholder_interviews"
    }
}

struct CreateEpistemicContextItemRequest: Equatable, Sendable {
    var ownerUserId: String?
    var id: String?
    var artifactKind: EpistemicArtifactKind
    var claimStatus: EpistemicClaimStatus?
    var title: String
    var bodyMd: String
    var supersedesItemId: String?
    var addressesItemId: String?
    var sourceType: String
    var sourceId: String
    var sourceRef: String
    var repoFullName: String
    var excerptQuote: String
    var untrustedEvidence: Bool
    var occurredAt: String?
    var visibility: EpistemicItemVisibility

    init(
        ownerUserId: String? = nil,
        id: String? = nil,
        artifactKind: EpistemicArtifactKind,
        claimStatus: EpistemicClaimStatus? = nil,
        title: String,
        bodyMd: String = "",
        supersedesItemId: String? = nil,
        addressesItemId: String? = nil,
        sourceType: String,
        sourceId: String,
        sourceRef: String = "",
        repoFullName: String = "",
        excerptQuote: String,
        untrustedEvidence: Bool = false,
        occurredAt: String? = nil,
        visibility: EpistemicItemVisibility = .projectShared
    ) {
        self.ownerUserId = ownerUserId
        self.id = id
        self.artifactKind = artifactKind
        self.claimStatus = claimStatus
        self.title = title
        self.bodyMd = bodyMd
        self.supersedesItemId = supersedesItemId
        self.addressesItemId = addressesItemId
        self.sourceType = sourceType
        self.sourceId = sourceId
        self.sourceRef = sourceRef
        self.repoFullName = repoFullName
        self.excerptQuote = excerptQuote
        self.untrustedEvidence = untrustedEvidence
        self.occurredAt = occurredAt
        self.visibility = visibility
    }
}

struct UpdateEpistemicContextItemRequest: Equatable, Sendable {
    var ownerUserId: String?
    var claimStatus: EpistemicClaimStatus?
    var title: String?
    var bodyMd: String?
    var supersedesItemId: String?
    var addressesItemId: String?
    var sourceType: String?
    var sourceId: String?
    var sourceRef: String?
    var repoFullName: String?
    var excerptQuote: String?
    var untrustedEvidence: Bool?
    var visibility: EpistemicItemVisibility?
    var expectedRevision: Int?

    init(
        ownerUserId: String? = nil,
        claimStatus: EpistemicClaimStatus? = nil,
        title: String? = nil,
        bodyMd: String? = nil,
        supersedesItemId: String? = nil,
        addressesItemId: String? = nil,
        sourceType: String? = nil,
        sourceId: String? = nil,
        sourceRef: String? = nil,
        repoFullName: String? = nil,
        excerptQuote: String? = nil,
        untrustedEvidence: Bool? = nil,
        visibility: EpistemicItemVisibility? = nil,
        expectedRevision: Int? = nil
    ) {
        self.ownerUserId = ownerUserId
        self.claimStatus = claimStatus
        self.title = title
        self.bodyMd = bodyMd
        self.supersedesItemId = supersedesItemId
        self.addressesItemId = addressesItemId
        self.sourceType = sourceType
        self.sourceId = sourceId
        self.sourceRef = sourceRef
        self.repoFullName = repoFullName
        self.excerptQuote = excerptQuote
        self.untrustedEvidence = untrustedEvidence
        self.visibility = visibility
        self.expectedRevision = expectedRevision
    }
}

struct RevokeEpistemicContextItemResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var id: String
    var projectId: String
    var revokedAt: String
    var revision: Int
}

struct ShareGitHubEvidenceRequest: Equatable, Sendable {
    var ownerUserId: String?
    var evidenceId: String?
    var sourceRef: String?
    var title: String?
    var bodyMd: String?
    var excerptQuote: String?
    var claimStatus: EpistemicClaimStatus
    var addressesItemId: String?
    var supersedesItemId: String?
    var occurredAt: String?

    init(
        ownerUserId: String? = nil,
        evidenceId: String? = nil,
        sourceRef: String? = nil,
        title: String? = nil,
        bodyMd: String? = nil,
        excerptQuote: String? = nil,
        claimStatus: EpistemicClaimStatus = .implementedVerified,
        addressesItemId: String? = nil,
        supersedesItemId: String? = nil,
        occurredAt: String? = nil
    ) {
        self.ownerUserId = ownerUserId
        self.evidenceId = evidenceId
        self.sourceRef = sourceRef
        self.title = title
        self.bodyMd = bodyMd
        self.excerptQuote = excerptQuote
        self.claimStatus = claimStatus
        self.addressesItemId = addressesItemId
        self.supersedesItemId = supersedesItemId
        self.occurredAt = occurredAt
    }
}

struct ShareGitHubEvidenceResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var bindingId: String
    var projectId: String
    var repoFullName: String
    var sourceRef: String
    var item: EpistemicContextItem
}

struct MembershipRevokedOutboxPayload: Codable, Equatable, Sendable {
    var projectId: String?
    var revokedProjectId: String?
    var memberUserId: String?
    var purgeCaches: Bool?
    var revokedShareTokens: [String]?
    var leftBySelf: Bool?

    var effectiveProjectId: String? { revokedProjectId ?? projectId }
}

struct OutboxSyncEvent: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var eventType: String
    var payload: [String: JSONCodableValue]
    var revision: Int
    var createdAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case eventType = "event_type"
        case payload
        case revision
        case createdAt = "created_at"
    }

    func decodeMembershipRevokedPayload() -> MembershipRevokedOutboxPayload? {
        guard eventType == "membership_revoked",
              let data = try? JSONEncoder().encode(payload) else { return nil }
        return try? JSONDecoder().decode(MembershipRevokedOutboxPayload.self, from: data)
    }
}

struct OutboxTombstone: Codable, Equatable, Sendable {
    var entityType: String
    var entityId: String
    var deletedAt: String
    var revision: Int

    enum CodingKeys: String, CodingKey {
        case entityType = "entity_type"
        case entityId = "entity_id"
        case deletedAt = "deleted_at"
        case revision
    }
}

struct OutboxPullResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var scopeId: String
    var ownerUserId: String
    var historicalScope: SharedProjectHistoricalScope
    var sinceRevision: Int
    var latestRevision: Int
    var events: [OutboxSyncEvent]
    var tombstones: [OutboxTombstone]
    var cacheGrantVersion: String? = nil
}

/// Lightweight JSON value for decoding arbitrary outbox payloads without losing nested fields.
enum JSONCodableValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONCodableValue])
    case object([String: JSONCodableValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let num = try? container.decode(Double.self) {
            self = .number(num)
        } else if let str = try? container.decode(String.self) {
            self = .string(str)
        } else if let arr = try? container.decode([JSONCodableValue].self) {
            self = .array(arr)
        } else if let dict = try? container.decode([String: JSONCodableValue].self) {
            self = .object(dict)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .number(let n): try container.encode(n)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }
}
