import Foundation

/// Lightweight organization/client grouping above projects (optional per project).
struct OrganizationRecord: Codable, Identifiable, Hashable {
    enum Kind: String, Codable {
        case company, client, personal
    }

    var id: String
    var name: String
    var kind: Kind = .company
    var notes: String = ""
    var isArchived: Bool = false
    var revision: Int = 1
    var updatedAt: Date = Date()
}

/// Per-project disambiguation card used by the AI Context Engine to separate
/// projects shared by the exact same team members.
struct ProjectCardRecord: Codable, Identifiable, Hashable {
    var id: String { projectId }
    var projectId: String
    var organizationId: String?
    var summary: String = ""
    var activeGoals: [String] = []
    var keyEntities: [String] = []
    var disambiguationHints: String = ""
    var antiSignals: [String] = []
    var revision: Int = 1
    var updatedAt: Date = Date()
}

/// Role a person holds within a specific project (e.g. PM, Dev, Lawyer, Secretary, Client).
struct PersonProjectRoleRecord: Codable, Hashable {
    var personId: String
    var projectId: String
    var role: String
    var updatedAt: Date = Date()
}

/// Mapping from diarized speaker label ("Speaker 1") to an inferred or user-confirmed person.
struct MeetingSpeakerBindingRecord: Codable, Hashable {
    enum Source: String, Codable {
        case inferred, userConfirmed = "user_confirmed"
    }

    var meetingId: String
    var speakerLabel: String
    var personId: String?
    var displayName: String
    var confidence: Double
    var source: Source = .inferred
    var updatedAt: Date = Date()
}

/// A single thematic slice extracted from a meeting transcript (1 meeting -> N segments).
struct MeetingTopicSegmentRecord: Codable, Identifiable, Hashable {
    enum Kind: String, Codable {
        case projectTopic = "project_topic"
        case banter
        case logistics
        case unassigned
    }

    enum RoutingStatus: String, Codable {
        case autoAssigned = "auto_assigned"
        case needsReview = "needs_review"
        case userConfirmed = "user_confirmed"
        case dismissed
    }

    var id: String
    var meetingId: String
    var ordinal: Int
    var startMs: Int?
    var endMs: Int?
    var segmentKind: Kind
    var projectId: String?
    var initiativeTag: String?
    var suggestedNewProjectName: String?
    var confidence: Double
    var routingStatus: RoutingStatus
    var title: String
    var summary: String
    var cleanExcerptMarkdown: String
    var revision: Int = 1
    var updatedAt: Date = Date()
}

/// Canonical project task with owner, status, source meeting traceability, and audit actor.
struct ProjectTaskRecord: Codable, Identifiable, Hashable {
    enum Status: String, Codable {
        case open
        case inProgress = "in_progress"
        case done
        case blocked
        case dropped
    }

    enum Priority: String, Codable {
        case high, medium, low
    }

    var id: String
    var projectId: String
    var title: String
    var details: String = ""
    var ownerPersonId: String?
    var ownerNameRaw: String = ""
    var status: Status = .open
    var priority: Priority = .medium
    var dependsOn: [String] = []
    var githubIssueURL: String?
    var dueDate: String?
    var sourceMeetingId: String?
    var sourceSegmentId: String?
    var sourceQuote: String = ""
    var updatedBy: String = "halle_ai"
    var updatedAt: Date = Date()
    var revision: Int = 1
}

/// Canonical project decision log entry with rationale and source meeting citation.
struct ProjectDecisionRecord: Codable, Identifiable, Hashable {
    var id: String
    var projectId: String
    var decision: String
    var rationale: String = ""
    var decidedBy: String = ""
    var decidedAt: Date = Date()
    var sourceMeetingId: String?
    var sourceSegmentId: String?
    var updatedBy: String = "halle_ai"
    var revision: Int = 1
}

/// Living executive context synthesized per project and mirrored to CONTEXT.md & MCP.
struct ProjectLivingContextRecord: Codable, Identifiable, Hashable {
    var id: String { projectId }
    var projectId: String
    var executiveSummary: String = ""
    var activeGoals: [String] = []
    var blockersAndRisks: [String] = []
    var openQuestions: [String] = []
    var keyPeopleSummary: String = ""
    var lastMeetingId: String?
    var sourceRevision: String = ""
    var generatedAt: Date = Date()
}

/// Permanent, auditable correction rule taught by the user (e.g. "Autositu y Habu -> Southwest AI").
struct ContextCorrectionRuleRecord: Codable, Identifiable, Hashable {
    enum MatchKind: String, Codable {
        case keyword, domain, email, calendarId = "calendar_id", suggestedProject = "suggested_project"
    }

    var id: String
    var matchPhrase: String
    var matchKind: MatchKind = .keyword
    var targetProjectId: String
    var initiativeTag: String?
    var notes: String = ""
    var createdAt: Date = Date()
}

/// Sanitized, read-only digest of a selective project-relevant email thread (Gmail / Outlook).
struct ProjectEmailDigestRecord: Codable, Identifiable, Hashable {
    enum Provider: String, Codable {
        case gmail, outlook
    }

    var id: String
    var provider: Provider
    var threadId: String
    var accountEmail: String
    var projectId: String
    var initiativeTag: String?
    var subject: String
    var participants: [String] = []
    var summary: String
    var lastMessageAt: Date = Date()
    var updatedAt: Date = Date()
}

/// Exploratory idea ("soñar un proyecto") tracked loosely without polluting prioritized tasks.
struct ProjectIdeaRecord: Codable, Identifiable, Hashable {
    enum Status: String, Codable {
        case idea, exploring, promoted, parked, discarded
    }

    var id: String
    var projectId: String
    var title: String
    var notes: String = ""
    var status: Status = .idea
    var initiativeTag: String?
    var sourceMeetingId: String?
    var sourceQuote: String = ""
    var updatedBy: String = "halle_ai"
    var updatedAt: Date = Date()
}

/// GitHub/local repository linked to a Imba-Context project (1 project -> N repos).
struct ProjectRepositoryRecord: Codable, Identifiable, Hashable {
    var id: String
    var projectId: String
    var repoFullName: String
    var repoURL: String = ""
    var localPath: String = ""
    var defaultBranch: String = "main"
    var linkedBy: String = "user"
    var updatedAt: Date = Date()
}
