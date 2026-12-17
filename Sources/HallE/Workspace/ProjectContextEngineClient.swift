import Foundation

/// Response returned by POST /account/v1/context/recommend-pre-meeting.
struct PreMeetingRecommendation: Codable, Equatable {
    var recommendedProjectId: String?
    var confidence: Double
    var suggestNewProjectName: String?
    var reasons: [String]
}

/// Response returned by GET /account/v1/context/meetings/:id.
struct MeetingContextPayload: Codable, Equatable {
    var meetingId: String
    var segments: [MeetingTopicSegmentRecord]
    var speakers: [MeetingSpeakerBindingRecord]
    var needsUserConfirmation: Bool
}

/// Candidate scheduled meeting near a local/WhatsApp recording sent to ImbaBrain
/// so the brain can evaluate substantive person/topic overlap (never time alone).
struct NearbyScheduledMeeting: Codable, Equatable, Sendable {
    struct AttendeeInfo: Codable, Equatable, Sendable {
        var name: String?
        var email: String?
    }

    var dedupKey: String
    var title: String
    var startTs: String
    var endTs: String
    var minutesDelta: Double
    var attendees: [AttendeeInfo]
    var organizerEmail: String
    var recommendedProjectId: String?
    var recommendedProjectName: String?
}

/// Server-verified scheduled-meeting link verdict returned inside ImbaBrain analysis.
struct MatchedScheduledMeeting: Decodable, Equatable, Sendable {
    var dedupKey: String?
    var confidence: Double
    var evidenceSignals: [String]
    var evidence: String
    var linkDecision: String

    enum CodingKeys: String, CodingKey {
        case dedupKey = "dedup_key"
        case confidence
        case evidenceSignals = "evidence_signals"
        case evidence
        case linkDecision = "link_decision"
    }

    init(
        dedupKey: String? = nil,
        confidence: Double = 0,
        evidenceSignals: [String] = [],
        evidence: String = "",
        linkDecision: String = "none"
    ) {
        self.dedupKey = dedupKey
        self.confidence = confidence
        self.evidenceSignals = evidenceSignals
        self.evidence = evidence
        self.linkDecision = linkDecision
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dedupKey = try container.decodeIfPresent(String.self, forKey: .dedupKey)
        confidence = try container.decodeIfPresent(Double.self, forKey: .confidence) ?? 0
        evidenceSignals = try container.decodeIfPresent([String].self, forKey: .evidenceSignals) ?? []
        evidence = try container.decodeIfPresent(String.self, forKey: .evidence) ?? ""
        linkDecision = try container.decodeIfPresent(String.self, forKey: .linkDecision) ?? "none"
    }
}

/// Request body for POST /account/v1/context/meetings/:id/analyze.
struct MeetingContextAnalysisRequest: Codable, Equatable, Sendable {
    var transcriptText: String
    var title: String
    var date: String
    var startedAt: String?
    var currentProject: String
    var attendees: [String]
    var organizerEmail: String
    var winnerAccountEmail: String
    var calendarId: String
    var descriptionText: String
    var nearbyMeetings: [NearbyScheduledMeeting]?

    init(
        transcriptText: String,
        title: String = "",
        date: String = "",
        startedAt: String? = nil,
        currentProject: String = "Unclassified",
        attendees: [String] = [],
        organizerEmail: String = "",
        winnerAccountEmail: String = "",
        calendarId: String = "",
        descriptionText: String = "",
        nearbyMeetings: [NearbyScheduledMeeting]? = nil
    ) {
        self.transcriptText = transcriptText
        self.title = title
        self.date = date
        self.startedAt = startedAt
        self.currentProject = currentProject
        self.attendees = attendees
        self.organizerEmail = organizerEmail
        self.winnerAccountEmail = winnerAccountEmail
        self.calendarId = calendarId
        self.descriptionText = descriptionText
        self.nearbyMeetings = nearbyMeetings
    }
}

/// Response returned by POST /account/v1/context/meetings/:id/analyze.
struct MeetingContextAnalysisResponse: Decodable, Equatable, Sendable {
    struct AnalysisSummary: Decodable, Equatable, Sendable {
        var assignedProjects: [String]
        var needsUserConfirmation: Bool
        var chunksProcessed: Int?
        var matchedScheduledMeeting: MatchedScheduledMeeting?

        enum CodingKeys: String, CodingKey {
            case assignedProjects = "assigned_projects"
            case needsUserConfirmation = "needs_user_confirmation"
            case chunksProcessed = "chunks_processed"
            case matchedScheduledMeeting = "matched_scheduled_meeting"
        }

        init(
            assignedProjects: [String] = [],
            needsUserConfirmation: Bool = false,
            chunksProcessed: Int? = nil,
            matchedScheduledMeeting: MatchedScheduledMeeting? = nil
        ) {
            self.assignedProjects = assignedProjects
            self.needsUserConfirmation = needsUserConfirmation
            self.chunksProcessed = chunksProcessed
            self.matchedScheduledMeeting = matchedScheduledMeeting
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            assignedProjects = try container.decodeIfPresent([String].self, forKey: .assignedProjects) ?? []
            needsUserConfirmation = try container.decodeIfPresent(Bool.self, forKey: .needsUserConfirmation) ?? false
            chunksProcessed = try container.decodeIfPresent(Int.self, forKey: .chunksProcessed)
            matchedScheduledMeeting = try container.decodeIfPresent(MatchedScheduledMeeting.self, forKey: .matchedScheduledMeeting)
        }
    }

    struct PersistedSummary: Decodable, Equatable, Sendable {
        var segmentsSaved: Int
        var tasksCreated: Int
        var decisionsCreated: Int
        var findingsSaved: Int
        var heldBack: Int

        enum CodingKeys: String, CodingKey {
            case segmentsSaved = "segments_saved"
            case tasksCreated = "tasks_created"
            case decisionsCreated = "decisions_created"
            case findingsSaved = "findings_saved"
            case heldBack = "held_back"
        }

        init(
            segmentsSaved: Int = 0,
            tasksCreated: Int = 0,
            decisionsCreated: Int = 0,
            findingsSaved: Int = 0,
            heldBack: Int = 0
        ) {
            self.segmentsSaved = segmentsSaved
            self.tasksCreated = tasksCreated
            self.decisionsCreated = decisionsCreated
            self.findingsSaved = findingsSaved
            self.heldBack = heldBack
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            segmentsSaved = try container.decodeIfPresent(Int.self, forKey: .segmentsSaved) ?? 0
            tasksCreated = try container.decodeIfPresent(Int.self, forKey: .tasksCreated) ?? 0
            decisionsCreated = try container.decodeIfPresent(Int.self, forKey: .decisionsCreated) ?? 0
            findingsSaved = try container.decodeIfPresent(Int.self, forKey: .findingsSaved) ?? 0
            heldBack = try container.decodeIfPresent(Int.self, forKey: .heldBack) ?? 0
        }
    }

    struct DecisionsPassSummary: Decodable, Equatable, Sendable {
        var attempted: Bool
        var resolved: Int
        var remaining: Int
        var skippedReason: String?
        var error: String?
        var revisionId: String?
        var suggestions: [String]
        var contradictions: [String]

        enum CodingKeys: String, CodingKey {
            case attempted, resolved, remaining, skippedReason, error, revisionId, suggestions, contradictions
        }

        private enum SnakeCodingKeys: String, CodingKey {
            case skippedReason = "skipped_reason"
            case revisionId = "revision_id"
        }

        init(
            attempted: Bool = false,
            resolved: Int = 0,
            remaining: Int = 0,
            skippedReason: String? = nil,
            error: String? = nil,
            revisionId: String? = nil,
            suggestions: [String] = [],
            contradictions: [String] = []
        ) {
            self.attempted = attempted
            self.resolved = resolved
            self.remaining = remaining
            self.skippedReason = skippedReason
            self.error = error
            self.revisionId = revisionId
            self.suggestions = suggestions
            self.contradictions = contradictions
        }

        init(from decoder: Decoder) throws {
            let camel = try decoder.container(keyedBy: CodingKeys.self)
            let snake = try decoder.container(keyedBy: SnakeCodingKeys.self)
            attempted = (try? camel.decodeIfPresent(Bool.self, forKey: .attempted)) ?? false
            resolved = (try? camel.decodeIfPresent(Int.self, forKey: .resolved)) ?? 0
            remaining = (try? camel.decodeIfPresent(Int.self, forKey: .remaining)) ?? 0
            skippedReason = (try? camel.decodeIfPresent(String.self, forKey: .skippedReason))
                ?? (try? snake.decodeIfPresent(String.self, forKey: .skippedReason))
            error = try? camel.decodeIfPresent(String.self, forKey: .error)
            revisionId = (try? camel.decodeIfPresent(String.self, forKey: .revisionId))
                ?? (try? snake.decodeIfPresent(String.self, forKey: .revisionId))
            suggestions = (try? camel.decodeIfPresent([String].self, forKey: .suggestions)) ?? []
            contradictions = (try? camel.decodeIfPresent([String].self, forKey: .contradictions)) ?? []
        }
    }

    struct PlannerDraftSummary: Decodable, Equatable, Sendable {
        struct Evidence: Decodable, Equatable, Sendable {
            var sourceRef: String
            var quote: String
            var startMs: Int?
            var endMs: Int?
            var hasEvidence: Bool

            enum CodingKeys: String, CodingKey {
                case sourceRef, quote, startMs, endMs, hasEvidence
            }

            init(
                sourceRef: String = "",
                quote: String = "",
                startMs: Int? = nil,
                endMs: Int? = nil,
                hasEvidence: Bool = false
            ) {
                self.sourceRef = sourceRef
                self.quote = quote
                self.startMs = startMs
                self.endMs = endMs
                self.hasEvidence = hasEvidence
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                sourceRef = (try? c.decodeIfPresent(String.self, forKey: .sourceRef)) ?? ""
                quote = (try? c.decodeIfPresent(String.self, forKey: .quote)) ?? ""
                startMs = try? c.decodeIfPresent(Int.self, forKey: .startMs)
                endMs = try? c.decodeIfPresent(Int.self, forKey: .endMs)
                hasEvidence = (try? c.decodeIfPresent(Bool.self, forKey: .hasEvidence)) ?? false
            }
        }

        struct TaskDraft: Decodable, Equatable, Sendable, Identifiable {
            var id: String
            var title: String
            var status: String
            var ownerDisplay: String?
            var ownerPersonId: String?
            var ownerConfirmed: Bool
            var dueDate: String?
            var ambiguousDate: Bool
            var conditional: Bool
            var requiresHumanConfirmation: Bool
            var evidence: Evidence?

            enum CodingKeys: String, CodingKey {
                case id, title, status, ownerDisplay, ownerPersonId, ownerConfirmed
                case dueDate, ambiguousDate, conditional, requiresHumanConfirmation, evidence
            }

            init(
                id: String = "",
                title: String = "",
                status: String = "needs_confirmation",
                ownerDisplay: String? = nil,
                ownerPersonId: String? = nil,
                ownerConfirmed: Bool = false,
                dueDate: String? = nil,
                ambiguousDate: Bool = true,
                conditional: Bool = false,
                requiresHumanConfirmation: Bool = true,
                evidence: Evidence? = nil
            ) {
                self.id = id
                self.title = title
                self.status = status
                self.ownerDisplay = ownerDisplay
                self.ownerPersonId = ownerPersonId
                self.ownerConfirmed = ownerConfirmed
                self.dueDate = dueDate
                self.ambiguousDate = ambiguousDate
                self.conditional = conditional
                self.requiresHumanConfirmation = requiresHumanConfirmation
                self.evidence = evidence
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
                title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
                status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "needs_confirmation"
                ownerDisplay = try? c.decodeIfPresent(String.self, forKey: .ownerDisplay)
                ownerPersonId = try? c.decodeIfPresent(String.self, forKey: .ownerPersonId)
                ownerConfirmed = (try? c.decodeIfPresent(Bool.self, forKey: .ownerConfirmed)) ?? false
                dueDate = try? c.decodeIfPresent(String.self, forKey: .dueDate)
                ambiguousDate = (try? c.decodeIfPresent(Bool.self, forKey: .ambiguousDate)) ?? false
                conditional = (try? c.decodeIfPresent(Bool.self, forKey: .conditional)) ?? false
                requiresHumanConfirmation = (try? c.decodeIfPresent(Bool.self, forKey: .requiresHumanConfirmation)) ?? true
                evidence = try? c.decodeIfPresent(Evidence.self, forKey: .evidence)
            }
        }

        struct DecisionDraft: Decodable, Equatable, Sendable, Identifiable {
            var id: String
            var decision: String
            var status: String
            var requiresHumanConfirmation: Bool
            var evidence: Evidence?

            enum CodingKeys: String, CodingKey {
                case id, decision, status, requiresHumanConfirmation, evidence
            }

            init(
                id: String = "",
                decision: String = "",
                status: String = "pending_human_review",
                requiresHumanConfirmation: Bool = true,
                evidence: Evidence? = nil
            ) {
                self.id = id
                self.decision = decision
                self.status = status
                self.requiresHumanConfirmation = requiresHumanConfirmation
                self.evidence = evidence
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
                decision = (try? c.decodeIfPresent(String.self, forKey: .decision)) ?? ""
                status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "pending_human_review"
                requiresHumanConfirmation = (try? c.decodeIfPresent(Bool.self, forKey: .requiresHumanConfirmation)) ?? true
                evidence = try? c.decodeIfPresent(Evidence.self, forKey: .evidence)
            }
        }

        struct GeminiDecisions: Decodable, Equatable, Sendable {
            var enabled: Bool
            var executed: Bool
            var suggestions: [String]
            var contradictions: [String]
            var skippedReason: String?
            var overwroteTranscript: Bool

            enum CodingKeys: String, CodingKey {
                case enabled, executed, suggestions, contradictions, skippedReason, overwroteTranscript
            }

            init(
                enabled: Bool = false,
                executed: Bool = false,
                suggestions: [String] = [],
                contradictions: [String] = [],
                skippedReason: String? = nil,
                overwroteTranscript: Bool = false
            ) {
                self.enabled = enabled
                self.executed = executed
                self.suggestions = suggestions
                self.contradictions = contradictions
                self.skippedReason = skippedReason
                self.overwroteTranscript = overwroteTranscript
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
                executed = (try? c.decodeIfPresent(Bool.self, forKey: .executed)) ?? false
                suggestions = (try? c.decodeIfPresent([String].self, forKey: .suggestions)) ?? []
                contradictions = (try? c.decodeIfPresent([String].self, forKey: .contradictions)) ?? []
                skippedReason = try? c.decodeIfPresent(String.self, forKey: .skippedReason)
                overwroteTranscript = (try? c.decodeIfPresent(Bool.self, forKey: .overwroteTranscript)) ?? false
            }
        }

        var sessionId: String
        var reviewState: String
        var tasks: [TaskDraft]
        var decisions: [DecisionDraft]
        var geminiDecisions: GeminiDecisions?
        var transcriptPreservedUntouched: Bool

        enum CodingKeys: String, CodingKey {
            case sessionId, reviewState, tasks, decisions, geminiDecisions, transcriptPreservedUntouched
        }

        init(
            sessionId: String = "",
            reviewState: String = "draft",
            tasks: [TaskDraft] = [],
            decisions: [DecisionDraft] = [],
            geminiDecisions: GeminiDecisions? = nil,
            transcriptPreservedUntouched: Bool = true
        ) {
            self.sessionId = sessionId
            self.reviewState = reviewState
            self.tasks = tasks
            self.decisions = decisions
            self.geminiDecisions = geminiDecisions
            self.transcriptPreservedUntouched = transcriptPreservedUntouched
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sessionId = (try? c.decodeIfPresent(String.self, forKey: .sessionId)) ?? ""
            reviewState = (try? c.decodeIfPresent(String.self, forKey: .reviewState)) ?? "draft"
            tasks = (try? c.decodeIfPresent([TaskDraft].self, forKey: .tasks)) ?? []
            decisions = (try? c.decodeIfPresent([DecisionDraft].self, forKey: .decisions)) ?? []
            geminiDecisions = try? c.decodeIfPresent(GeminiDecisions.self, forKey: .geminiDecisions)
            transcriptPreservedUntouched = (try? c.decodeIfPresent(Bool.self, forKey: .transcriptPreservedUntouched)) ?? true
        }
    }

    var meetingId: String
    var analysis: AnalysisSummary
    var persisted: PersistedSummary
    var pendingReviewFindings: [MeetingFindingRecord]?
    var decisionsPass: DecisionsPassSummary?
    var planner: PlannerDraftSummary?

    enum CodingKeys: String, CodingKey {
        case meetingId, analysis, persisted
        case pendingReviewFindings = "pending_review_findings"
        case decisionsPass = "decisions_pass"
        case planner
    }

    private enum CamelCodingKeys: String, CodingKey {
        case decisionsPass
    }

    init(
        meetingId: String,
        analysis: AnalysisSummary = AnalysisSummary(),
        persisted: PersistedSummary = PersistedSummary(),
        pendingReviewFindings: [MeetingFindingRecord]? = nil,
        decisionsPass: DecisionsPassSummary? = nil,
        planner: PlannerDraftSummary? = nil
    ) {
        self.meetingId = meetingId
        self.analysis = analysis
        self.persisted = persisted
        self.pendingReviewFindings = pendingReviewFindings
        self.decisionsPass = decisionsPass
        self.planner = planner
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try decoder.container(keyedBy: CamelCodingKeys.self)
        meetingId = try container.decode(String.self, forKey: .meetingId)
        analysis = try container.decodeIfPresent(AnalysisSummary.self, forKey: .analysis) ?? AnalysisSummary()
        persisted = try container.decodeIfPresent(PersistedSummary.self, forKey: .persisted) ?? PersistedSummary()
        pendingReviewFindings = try container.decodeIfPresent([MeetingFindingRecord].self, forKey: .pendingReviewFindings)
        decisionsPass = (try? container.decodeIfPresent(DecisionsPassSummary.self, forKey: .decisionsPass))
            ?? (try? camel.decodeIfPresent(DecisionsPassSummary.self, forKey: .decisionsPass))
        planner = try? container.decodeIfPresent(PlannerDraftSummary.self, forKey: .planner)
    }
}

/// Individual finding persisted in D1 `meeting_findings` by ImbaBrain analysis.
struct MeetingFindingRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var meetingId: String
    var segmentId: String?
    var projectId: String?
    var kind: String
    var title: String
    var detailText: String
    var sourceQuote: String
    var quoteVerified: Bool
    var claimStatus: String
    var routingConfidence: Double?
    var supersedesDecisionId: String?
    var promotedEntityId: String?

    var isPendingReview: Bool {
        claimStatus == "conditional" || claimStatus == "held_unverified" || claimStatus == "supersedes_candidate"
    }

    enum CodingKeys: String, CodingKey {
        case id
        case meetingId = "meeting_id"
        case segmentId = "segment_id"
        case projectId = "project_id"
        case kind
        case title
        case detailText = "detail_text"
        case sourceQuote = "source_quote"
        case quoteVerified = "quote_verified"
        case claimStatus = "claim_status"
        case routingConfidence = "routing_confidence"
        case supersedesDecisionId = "supersedes_decision_id"
        case promotedEntityId = "promoted_entity_id"
    }

    private enum CamelCodingKeys: String, CodingKey {
        case meetingId, segmentId, projectId, detailText, sourceQuote
        case quoteVerified, claimStatus, routingConfidence, supersedesDecisionId, promotedEntityId
    }

    init(
        id: String,
        meetingId: String,
        segmentId: String? = nil,
        projectId: String? = nil,
        kind: String,
        title: String,
        detailText: String = "",
        sourceQuote: String = "",
        quoteVerified: Bool = false,
        claimStatus: String = "confirmed",
        routingConfidence: Double? = nil,
        supersedesDecisionId: String? = nil,
        promotedEntityId: String? = nil
    ) {
        self.id = id
        self.meetingId = meetingId
        self.segmentId = segmentId
        self.projectId = projectId
        self.kind = kind
        self.title = title
        self.detailText = detailText
        self.sourceQuote = sourceQuote
        self.quoteVerified = quoteVerified
        self.claimStatus = claimStatus
        self.routingConfidence = routingConfidence
        self.supersedesDecisionId = supersedesDecisionId
        self.promotedEntityId = promotedEntityId
    }

    init(from decoder: Decoder) throws {
        let snake = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try decoder.container(keyedBy: CamelCodingKeys.self)

        id = try snake.decode(String.self, forKey: .id)
        meetingId = try snake.decodeIfPresent(String.self, forKey: .meetingId)
            ?? camel.decodeIfPresent(String.self, forKey: .meetingId)
            ?? ""
        segmentId = try snake.decodeIfPresent(String.self, forKey: .segmentId)
            ?? camel.decodeIfPresent(String.self, forKey: .segmentId)
        projectId = try snake.decodeIfPresent(String.self, forKey: .projectId)
            ?? camel.decodeIfPresent(String.self, forKey: .projectId)
        kind = try snake.decodeIfPresent(String.self, forKey: .kind) ?? "idea"
        title = try snake.decodeIfPresent(String.self, forKey: .title) ?? ""
        detailText = try snake.decodeIfPresent(String.self, forKey: .detailText)
            ?? camel.decodeIfPresent(String.self, forKey: .detailText)
            ?? ""
        sourceQuote = try snake.decodeIfPresent(String.self, forKey: .sourceQuote)
            ?? camel.decodeIfPresent(String.self, forKey: .sourceQuote)
            ?? ""

        if let boolVal = try? snake.decodeIfPresent(Bool.self, forKey: .quoteVerified) {
            quoteVerified = boolVal
        } else if let intVal = try? snake.decodeIfPresent(Int.self, forKey: .quoteVerified) {
            quoteVerified = intVal != 0
        } else if let boolVal = try? camel.decodeIfPresent(Bool.self, forKey: .quoteVerified) {
            quoteVerified = boolVal
        } else if let intVal = try? camel.decodeIfPresent(Int.self, forKey: .quoteVerified) {
            quoteVerified = intVal != 0
        } else {
            quoteVerified = false
        }

        claimStatus = try snake.decodeIfPresent(String.self, forKey: .claimStatus)
            ?? camel.decodeIfPresent(String.self, forKey: .claimStatus)
            ?? "confirmed"
        routingConfidence = try snake.decodeIfPresent(Double.self, forKey: .routingConfidence)
            ?? camel.decodeIfPresent(Double.self, forKey: .routingConfidence)
        supersedesDecisionId = try snake.decodeIfPresent(String.self, forKey: .supersedesDecisionId)
            ?? camel.decodeIfPresent(String.self, forKey: .supersedesDecisionId)
        promotedEntityId = try snake.decodeIfPresent(String.self, forKey: .promotedEntityId)
            ?? camel.decodeIfPresent(String.self, forKey: .promotedEntityId)
    }
}

/// Response returned by GET /account/v1/context/meetings/:id/findings.
struct MeetingFindingsResponse: Codable, Equatable, Sendable {
    var meetingId: String
    var findings: [MeetingFindingRecord]
    var segmentsNeedingReview: [MeetingTopicSegmentRecord]
    var pendingCount: Int

    enum CodingKeys: String, CodingKey {
        case meetingId
        case findings
        case segmentsNeedingReview
        case pendingCount
    }

    private enum SnakeCodingKeys: String, CodingKey {
        case meetingId = "meeting_id"
        case segmentsNeedingReview = "segments_needing_review"
        case pendingCount = "pending_count"
    }

    private struct FlexibleTopicSegment: Decodable {
        let record: MeetingTopicSegmentRecord

        enum SnakeKeys: String, CodingKey {
            case id
            case meetingId = "meeting_id"
            case ordinal
            case startMs = "start_ms"
            case endMs = "end_ms"
            case segmentKind = "segment_kind"
            case projectId = "project_id"
            case initiativeTag = "initiative_tag"
            case suggestedNewProjectName = "suggested_new_project_name"
            case confidence
            case routingStatus = "routing_status"
            case title
            case summary
            case cleanExcerptMd = "clean_excerpt_md"
            case cleanExcerptMarkdown = "clean_excerpt_markdown"
            case revision
        }

        enum CamelKeys: String, CodingKey {
            case meetingId, startMs, endMs, segmentKind, projectId
            case initiativeTag, suggestedNewProjectName, routingStatus, cleanExcerptMarkdown
        }

        init(from decoder: Decoder) throws {
            let snake = try decoder.container(keyedBy: SnakeKeys.self)
            let camel = try decoder.container(keyedBy: CamelKeys.self)
            let id = try snake.decode(String.self, forKey: .id)
            let meetingId = try snake.decodeIfPresent(String.self, forKey: .meetingId)
                ?? camel.decodeIfPresent(String.self, forKey: .meetingId)
                ?? ""
            let ordinal = try snake.decodeIfPresent(Int.self, forKey: .ordinal) ?? 0
            let startMs = try snake.decodeIfPresent(Int.self, forKey: .startMs)
                ?? camel.decodeIfPresent(Int.self, forKey: .startMs)
            let endMs = try snake.decodeIfPresent(Int.self, forKey: .endMs)
                ?? camel.decodeIfPresent(Int.self, forKey: .endMs)
            let kindRaw = try snake.decodeIfPresent(String.self, forKey: .segmentKind)
                ?? camel.decodeIfPresent(String.self, forKey: .segmentKind)
                ?? MeetingTopicSegmentRecord.Kind.projectTopic.rawValue
            let segmentKind = MeetingTopicSegmentRecord.Kind(rawValue: kindRaw) ?? .projectTopic
            let projectId = try snake.decodeIfPresent(String.self, forKey: .projectId)
                ?? camel.decodeIfPresent(String.self, forKey: .projectId)
            let initiativeTag = try snake.decodeIfPresent(String.self, forKey: .initiativeTag)
                ?? camel.decodeIfPresent(String.self, forKey: .initiativeTag)
            let suggestedNewProjectName = try snake.decodeIfPresent(String.self, forKey: .suggestedNewProjectName)
                ?? camel.decodeIfPresent(String.self, forKey: .suggestedNewProjectName)
            let confidence = try snake.decodeIfPresent(Double.self, forKey: .confidence) ?? 0
            let statusRaw = try snake.decodeIfPresent(String.self, forKey: .routingStatus)
                ?? camel.decodeIfPresent(String.self, forKey: .routingStatus)
                ?? MeetingTopicSegmentRecord.RoutingStatus.needsReview.rawValue
            let routingStatus = MeetingTopicSegmentRecord.RoutingStatus(rawValue: statusRaw) ?? .needsReview
            let title = try snake.decodeIfPresent(String.self, forKey: .title) ?? ""
            let summary = try snake.decodeIfPresent(String.self, forKey: .summary) ?? ""
            let cleanExcerptMarkdown = try snake.decodeIfPresent(String.self, forKey: .cleanExcerptMd)
                ?? snake.decodeIfPresent(String.self, forKey: .cleanExcerptMarkdown)
                ?? camel.decodeIfPresent(String.self, forKey: .cleanExcerptMarkdown)
                ?? ""
            let revision = try snake.decodeIfPresent(Int.self, forKey: .revision) ?? 1

            record = MeetingTopicSegmentRecord(
                id: id,
                meetingId: meetingId,
                ordinal: ordinal,
                startMs: startMs,
                endMs: endMs,
                segmentKind: segmentKind,
                projectId: projectId,
                initiativeTag: initiativeTag,
                suggestedNewProjectName: suggestedNewProjectName,
                confidence: confidence,
                routingStatus: routingStatus,
                title: title,
                summary: summary,
                cleanExcerptMarkdown: cleanExcerptMarkdown,
                revision: revision
            )
        }
    }

    init(
        meetingId: String,
        findings: [MeetingFindingRecord] = [],
        segmentsNeedingReview: [MeetingTopicSegmentRecord] = [],
        pendingCount: Int = 0
    ) {
        self.meetingId = meetingId
        self.findings = findings
        self.segmentsNeedingReview = segmentsNeedingReview
        self.pendingCount = pendingCount
    }

    init(from decoder: Decoder) throws {
        let camel = try decoder.container(keyedBy: CodingKeys.self)
        let snake = try decoder.container(keyedBy: SnakeCodingKeys.self)
        meetingId = try camel.decodeIfPresent(String.self, forKey: .meetingId)
            ?? snake.decodeIfPresent(String.self, forKey: .meetingId)
            ?? ""
        findings = try camel.decodeIfPresent([MeetingFindingRecord].self, forKey: .findings) ?? []
        let decodedSegments = try camel.decodeIfPresent([FlexibleTopicSegment].self, forKey: .segmentsNeedingReview)
            ?? snake.decodeIfPresent([FlexibleTopicSegment].self, forKey: .segmentsNeedingReview)
            ?? []
        segmentsNeedingReview = decodedSegments.map(\.record)
        let explicitPending = try camel.decodeIfPresent(Int.self, forKey: .pendingCount)
            ?? snake.decodeIfPresent(Int.self, forKey: .pendingCount)
        pendingCount = explicitPending ?? (findings.filter(\.isPendingReview).count + segmentsNeedingReview.count)
    }
}

/// Response returned by POST /account/v1/context/meetings/:id/findings/:findingId/resolve.
struct ResolveMeetingFindingResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var promotedEntityId: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case promotedEntityId
    }

    private enum SnakeCodingKeys: String, CodingKey {
        case promotedEntityId = "promoted_entity_id"
    }

    init(ok: Bool, promotedEntityId: String? = nil) {
        self.ok = ok
        self.promotedEntityId = promotedEntityId
    }

    init(from decoder: Decoder) throws {
        let camel = try decoder.container(keyedBy: CodingKeys.self)
        let snake = try decoder.container(keyedBy: SnakeCodingKeys.self)
        ok = try camel.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        promotedEntityId = try camel.decodeIfPresent(String.self, forKey: .promotedEntityId)
            ?? snake.decodeIfPresent(String.self, forKey: .promotedEntityId)
    }
}

struct ProjectContextV2Project: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var org: String?
    var role: String?
    var historicalScope: String?
    var summary: String?
    var activeGoals: [String]?
    var keyEntities: [String]?
    var disambiguationHints: String?
    var domains: [String]?
    var aliases: [String]?
    var initiatives: [String]?
}

struct ProjectContextV2Counts: Codable, Equatable, Sendable {
    var blocked: Int?
    var openTasks: Int?
    var completedTasks: Int?
    var activeDecisions: Int?
    var unverifiedClaims: Int?
    var ideas: Int?
    var pendingReview: Int?
    var meetings: Int?
    var emails: Int?
}

struct ProjectContextV2Capabilities: Codable, Equatable, Sendable {
    var read: Bool?
    var export: Bool?
    var write: Bool?
    var publish: Bool?
}

struct ProjectContextV2SourceRef: Codable, Equatable, Sendable {
    var type: String?
    var id: String?
    var segmentId: String?
    var occurredAt: String?
    var quote: String?
}

struct ProjectContextV2Entity: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String?
    var subject: String?
    var summary: String?
    var date: String?
    var status: String?
    var kind: String?
    var claimStatus: String?
    var priority: String?
    var ownerId: String?
    var ownerPersonId: String?
    var ownerName: String?
    var dependsOn: [String]?
    var blocks: [String]?
    var supersedesId: String?
    var addressesId: String?
    var verifiedByIds: [String]?
    var repoFullName: String?
    var sourceRef: String?
    var excerptQuote: String?
    var untrusted: Bool?
    var source: ProjectContextV2SourceRef?
}

struct ProjectContextV2Meeting: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String?
    var date: String?
    var source: String?
    var initiatives: [String]?
}

struct ProjectContextV2Entities: Codable, Equatable, Sendable {
    var tasks: [ProjectContextV2Entity]?
    var decisions: [ProjectContextV2Entity]?
    var evidence: [ProjectContextV2Entity]?
    var interviews: [ProjectContextV2Entity]?
    var ideas: [ProjectContextV2Entity]?
    var meetings: [ProjectContextV2Meeting]?
    var emails: [ProjectContextV2Entity]?
}

struct ProjectContextV2StructuredContent: Codable, Equatable, Sendable {
    var schema: String?
    var project: ProjectContextV2Project?
    var implementationVerified: Bool?
    var counts: ProjectContextV2Counts?
    var entities: ProjectContextV2Entities?
    var truncated: [String: Int]?
    var capabilities: ProjectContextV2Capabilities?
}

/// Response returned by GET /account/v1/context/projects/:id/bundle.
struct ProjectLivingBundlePayload: Codable, Equatable, Sendable {
    var schema: String?
    var projectId: String
    var projectName: String
    var contextMarkdown: String?
    var tasksMarkdown: String?
    var decisionsMarkdown: String?
    var projectMarkdown: String?
    var ownerUserId: String?
    var role: SharedProjectRole?
    var historicalScope: SharedProjectHistoricalScope?
    var publicationsCount: Int?
    var implementationVerified: Bool?
    var epistemicHierarchy: EpistemicHierarchyBlock?
    var project: ProjectContextV2Project?
    var counts: ProjectContextV2Counts?
    var entities: ProjectContextV2Entities?
    var truncated: [String: Int]?
    var capabilities: ProjectContextV2Capabilities?
    var structuredContent: ProjectContextV2StructuredContent?

    var effectiveSchema: String? { schema ?? structuredContent?.schema }
    var effectiveCounts: ProjectContextV2Counts? { counts ?? structuredContent?.counts }
    var effectiveEntities: ProjectContextV2Entities? { entities ?? structuredContent?.entities }
    var effectiveTruncated: [String: Int]? { truncated ?? structuredContent?.truncated }

    init(
        schema: String? = nil,
        projectId: String,
        projectName: String,
        contextMarkdown: String? = nil,
        tasksMarkdown: String? = nil,
        decisionsMarkdown: String? = nil,
        projectMarkdown: String? = nil,
        ownerUserId: String? = nil,
        role: SharedProjectRole? = nil,
        historicalScope: SharedProjectHistoricalScope? = nil,
        publicationsCount: Int? = nil,
        implementationVerified: Bool? = nil,
        epistemicHierarchy: EpistemicHierarchyBlock? = nil,
        project: ProjectContextV2Project? = nil,
        counts: ProjectContextV2Counts? = nil,
        entities: ProjectContextV2Entities? = nil,
        truncated: [String: Int]? = nil,
        capabilities: ProjectContextV2Capabilities? = nil,
        structuredContent: ProjectContextV2StructuredContent? = nil
    ) {
        self.schema = schema
        self.projectId = projectId
        self.projectName = projectName
        self.contextMarkdown = contextMarkdown
        self.tasksMarkdown = tasksMarkdown
        self.decisionsMarkdown = decisionsMarkdown
        self.projectMarkdown = projectMarkdown
        self.ownerUserId = ownerUserId
        self.role = role
        self.historicalScope = historicalScope
        self.publicationsCount = publicationsCount
        self.implementationVerified = implementationVerified
        self.epistemicHierarchy = epistemicHierarchy
        self.project = project
        self.counts = counts
        self.entities = entities
        self.truncated = truncated
        self.capabilities = capabilities
        self.structuredContent = structuredContent
    }
}

enum ProjectContextClientError: LocalizedError, Equatable {
    case membershipRevoked(projectId: String, purgeCaches: Bool)
    case apiError(status: Int, code: String)
    case invalidRequest(String)
    case invalidResponse
    case epistemicValidation(String)

    var errorDescription: String? {
        switch self {
        case .membershipRevoked:
            return PublicUICopy.text(
                "Your access to this shared project was revoked. Local shared caches have been purged while keeping your personal recordings.",
                "Se revocó tu acceso a este proyecto compartido. Se purgaron las cachés compartidas conservando tus grabaciones personales."
            )
        case .apiError(_, let code) where code == "last_admin_required":
            return PublicUICopy.text(
                "Transfer ownership or assign another co-admin before leaving while other members remain.",
                "Transfiere la propiedad o asigna otro co-administrador antes de salir mientras queden otros miembros."
            )
        case .apiError(_, let code) where code == "shared_projects_disabled":
            return PublicUICopy.text(
                "Shared projects are disabled on this server.",
                "Los proyectos compartidos están desactivados en este servidor."
            )
        case .apiError(_, let code) where code == "project_required":
            return PublicUICopy.text(
                "Choose a project before confirming this finding.",
                "Elige un proyecto antes de confirmar este hallazgo."
            )
        case .apiError(_, let code) where code == "project_not_found":
            return PublicUICopy.text(
                "That project is not synced to your account yet. Sync projects or choose another project.",
                "Ese proyecto aún no está sincronizado con tu cuenta. Sincroniza tus proyectos o elige otro."
            )
        case .apiError(_, let code) where code == "project_identity_conflict":
            return PublicUICopy.text(
                "Another project in your account already uses this name. Nothing was assigned — rename the project or choose the existing one.",
                "Otro proyecto de tu cuenta ya usa este nombre. No se asignó nada: cambia el nombre del proyecto o elige el existente."
            )
        case .apiError(_, let code) where code == "finding_not_found":
            return PublicUICopy.text(
                "This finding was already resolved or no longer exists.",
                "Este hallazgo ya fue resuelto o dejó de existir."
            )
        case .apiError(_, let code) where InvitationErrorCopy.message(forCode: code) != nil:
            return InvitationErrorCopy.message(forCode: code)
        case .apiError(let status, let code):
            return PublicUICopy.text(
                "Context service error HTTP \(status) (\(code)).",
                "Error del servicio de contexto HTTP \(status) (\(code))."
            )
        case .invalidRequest(let message), .epistemicValidation(let message):
            return message
        case .invalidResponse:
            return PublicUICopy.text("Unexpected response from context service.", "Respuesta inesperada del servicio de contexto.")
        }
    }
}

typealias MembershipRevocationHandler = @Sendable (_ projectId: String, _ revokedShareTokens: [String]) async -> Void

/// Thin authenticated client for Imba-Context's Coordinator Context Engine routes,
/// plus local disk materialization under ~/Library/Application Support/Hall-e/Projects/.
enum ProjectContextEngineClient {
    static var localProjectsDirectory: URL {
        AppPaths.appSupport.appendingPathComponent("Projects", isDirectory: true)
    }

    static func projectFolderURL(for projectName: String, root: URL = localProjectsDirectory) -> URL {
        root.appendingPathComponent(safeFolderName(projectName), isDirectory: true)
    }

    static func projectFileURL(for projectName: String, root: URL = localProjectsDirectory) -> URL? {
        let url = projectFolderURL(for: projectName, root: root).appendingPathComponent("PROJECT.md")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func contextFileURL(for projectName: String, root: URL = localProjectsDirectory) -> URL? {
        let url = projectFolderURL(for: projectName, root: root).appendingPathComponent("CONTEXT.md")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func tasksFileURL(for projectName: String, root: URL = localProjectsDirectory) -> URL? {
        let url = projectFolderURL(for: projectName, root: root).appendingPathComponent("TASKS.md")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Fast deterministic local pre-meeting recommendation using title, description,
    /// organizer email, and attendee domains (mirrors Coordinator recommendPreMeetingProject).
    static func recommendPreMeetingLocal(
        event: UnifiedEvent,
        projects: [Project],
        people: [Person] = []
    ) -> PreMeetingRecommendation {
        let normalize: (String) -> String = { raw in
            raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let effectiveTitle = GenericCallTitles.isGeneric(event.title) ? "" : event.title
        let haystack = normalize("\(effectiveTitle) \(event.descriptionText ?? "")")
        let attendeeEmails = (event.attendees.compactMap(\.email) + [event.organizerEmail].compactMap { $0 })
            .map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let genericDomains: Set<String> = ["gmail.com", "hotmail.com", "outlook.com", "icloud.com", "yahoo.com"]
        let attendeeDomains = Set(attendeeEmails.compactMap { email -> String? in
            let parts = email.split(separator: "@")
            guard parts.count == 2 else { return nil }
            let domain = String(parts[1])
            return genericDomains.contains(domain) ? nil : domain
        })

        var scores: [String: (score: Double, reasons: [String])] = [:]
        func add(_ id: String, _ points: Double, _ reason: String) {
            var entry = scores[id] ?? (0, [])
            entry.score += points
            entry.reasons.append(reason)
            scores[id] = entry
        }

        for project in projects where !project.isArchived {
            let normName = normalize(project.name)
            if !normName.isEmpty && haystack.contains(normName) {
                add(project.id, 0.75, PublicUICopy.text("Title mentions \"\(project.name)\"", "El título menciona \"\(project.name)\""))
            }
            for alias in project.aliases {
                let normAlias = normalize(alias.text)
                if alias.kind == .domain, attendeeDomains.contains(alias.text.lowercased()) {
                    add(project.id, 0.65, PublicUICopy.text("Attendee domain @\(alias.text)", "Dominio de invitado @\(alias.text)"))
                } else if alias.kind == .email, attendeeEmails.contains(alias.text.lowercased()) {
                    add(project.id, 0.70, PublicUICopy.text("Known contact \(alias.text)", "Contacto conocido \(alias.text)"))
                } else if alias.kind.isTextSignal, normAlias.count >= 3, haystack.contains(normAlias) {
                    add(project.id, 0.35 * alias.strength.multiplier, PublicUICopy.text("Matches \"\(alias.text)\"", "Coincide con \"\(alias.text)\""))
                }
            }
        }

        for person in people where !person.isArchived {
            let matchesEmail = person.emails.contains { attendeeEmails.contains($0.lowercased()) }
            guard matchesEmail else { continue }
            if person.projectIds.count == 1, let onlyId = person.projectIds.first {
                add(onlyId, 0.45, PublicUICopy.text("Attendee \(person.name)", "Asistente \(person.name)"))
            } else if person.projectIds.count > 1 {
                let shared = 0.15 / Double(person.projectIds.count)
                for pid in person.projectIds {
                    add(pid, shared, PublicUICopy.text("Shared team member \(person.name)", "Miembro compartido \(person.name)"))
                }
            }
        }

        let ranked = scores.sorted { $0.value.score > $1.value.score }
        guard let best = ranked.first else {
            if let unknownDomain = attendeeDomains.sorted().first {
                let suggested = unknownDomain.split(separator: ".").first.map { String($0).capitalized }
                return PreMeetingRecommendation(
                    recommendedProjectId: nil,
                    confidence: 0,
                    suggestNewProjectName: suggested,
                    reasons: [PublicUICopy.text("New external domain @\(unknownDomain)", "Dominio externo nuevo @\(unknownDomain)")]
                )
            }
            return PreMeetingRecommendation(recommendedProjectId: nil, confidence: 0, suggestNewProjectName: nil, reasons: [])
        }
        let secondScore = ranked.dropFirst().first?.value.score ?? 0
        let margin = best.value.score - secondScore
        let confidence = min(0.98, min(1.0, best.value.score) * (margin < 0.15 ? 0.65 : 1.0))
        return PreMeetingRecommendation(
            recommendedProjectId: best.key,
            confidence: confidence,
            suggestNewProjectName: nil,
            reasons: Array(best.value.reasons.prefix(2))
        )
    }

    /// Writes CONTEXT.md, TASKS.md, and DECISIONS.md (plus PROJECT.md when present) locally
    /// so Obsidian, Antigravity, Codex, and Claude Code can read them directly with zero API setup.
    @discardableResult
    static func writeLocalBundle(_ bundle: ProjectLivingBundlePayload, root: URL = localProjectsDirectory) throws -> URL {
        let folderName = safeFolderName(bundle.projectName)
        let projectDir = root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        if let contextMarkdown = bundle.contextMarkdown {
            try contextMarkdown.write(to: projectDir.appendingPathComponent("CONTEXT.md"), atomically: true, encoding: .utf8)
        }
        if let tasksMarkdown = bundle.tasksMarkdown {
            try tasksMarkdown.write(to: projectDir.appendingPathComponent("TASKS.md"), atomically: true, encoding: .utf8)
        }
        if let decisionsMarkdown = bundle.decisionsMarkdown {
            try decisionsMarkdown.write(to: projectDir.appendingPathComponent("DECISIONS.md"), atomically: true, encoding: .utf8)
        }
        if let projectMarkdown = bundle.projectMarkdown, !projectMarkdown.isEmpty {
            try projectMarkdown.write(to: projectDir.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
        }
        return projectDir
    }

    static func recommendPreMeeting(
        origin: URL,
        bearerToken: String,
        event: UnifiedEvent,
        session: URLSession = .shared
    ) async throws -> PreMeetingRecommendation {
        let url = origin.appendingPathComponent("account/v1/context/recommend-pre-meeting")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "title": event.title,
            "description": event.descriptionText ?? "",
            "attendees": event.attendees.map(\.email),
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(PreMeetingRecommendation.self, from: data)
    }

    private struct ApplyCorrectionResponse: Decodable {
        var ok: Bool?
    }

    static func applyCorrection(
        origin: URL,
        bearerToken: String,
        meetingId: String?,
        segmentIds: [String],
        targetProjectId: String,
        initiativeTag: String? = nil,
        matchPhrases: [String],
        notes: String = "",
        session: URLSession = .shared
    ) async throws {
        var body: [String: Any] = [
            "segmentIds": segmentIds,
            "targetProjectId": targetProjectId,
            "matchPhrases": matchPhrases,
            "notes": notes,
        ]
        if let meetingId {
            let normalized = normalizeMeetingId(meetingId)
            if !normalized.isEmpty {
                body["meetingId"] = normalized
            }
        }
        if let initiativeTag { body["initiativeTag"] = initiativeTag }
        _ = try await sendJSON(
            ApplyCorrectionResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/corrections",
            body: body,
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        )
    }

    /// Safe ceiling below the Coordinator Worker's 512 KiB request-body limit.
    static let maxAnalyzePayloadBytes = 508 * 1024
    static let analyzeTimeoutInterval: TimeInterval = 120
    private static let analyzeTruncationSuffix = "\n\n[transcript truncated to fit 512 KiB limit]"

    static let analyzeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = analyzeTimeoutInterval
        config.timeoutIntervalForResource = analyzeTimeoutInterval
        return URLSession(configuration: config, delegate: AccountRedirectPolicy(), delegateQueue: nil)
    }()

    /// Triggers 2-layer ImbaBrain cloud context analysis for a completed meeting transcript.
    /// Truncates oversized transcripts cleanly to stay under the Worker's 512 KiB body limit.
    static func analyzeMeeting(
        origin: URL,
        bearerToken: String,
        meetingId: String,
        request: MeetingContextAnalysisRequest,
        session: URLSession = analyzeSession,
        maxPayloadBytes: Int = maxAnalyzePayloadBytes
    ) async throws -> MeetingContextAnalysisResponse {
        let normalizedMeetingId = try requirePathID(normalizeMeetingId(meetingId), label: "meetingId")
        let body = try boundedAnalyzeBody(request: request, maxPayloadBytes: maxPayloadBytes)
        return try await sendJSON(
            MeetingContextAnalysisResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/meetings/\(normalizedMeetingId)/analyze",
            body: body,
            projectIdForPurge: nil,
            timeoutInterval: analyzeTimeoutInterval,
            session: session,
            onMembershipRevoked: nil
        )
    }

    /// Fetches persisted ImbaBrain findings and segments needing review for a meeting.
    static func fetchMeetingFindings(
        origin: URL,
        bearerToken: String,
        meetingId: String,
        session: URLSession = .shared
    ) async throws -> MeetingFindingsResponse {
        let normalizedMeetingId = try requirePathID(normalizeMeetingId(meetingId), label: "meetingId")
        return try await sendJSON(
            MeetingFindingsResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/meetings/\(normalizedMeetingId)/findings",
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        )
    }

    /// Resolves a pending meeting finding by confirming (promoting) or dismissing it.
    static func resolveMeetingFinding(
        origin: URL,
        bearerToken: String,
        meetingId: String,
        findingId: String,
        action: String,
        projectId: String? = nil,
        session: URLSession = .shared
    ) async throws -> ResolveMeetingFindingResponse {
        let normalizedMeetingId = try requirePathID(normalizeMeetingId(meetingId), label: "meetingId")
        let safeFindingId = try requirePathID(findingId, label: "findingId")
        let cleanAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanAction == "confirm" || cleanAction == "dismiss" else {
            throw ProjectContextClientError.invalidRequest("Action must be \"confirm\" or \"dismiss\".")
        }
        var body: [String: Any] = ["action": cleanAction]
        if let projectId {
            let trimmedProject = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedProject.isEmpty {
                body["projectId"] = trimmedProject
            }
        }
        return try await sendJSON(
            ResolveMeetingFindingResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/meetings/\(normalizedMeetingId)/findings/\(safeFindingId)/resolve",
            body: body,
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        )
    }

    /// Idempotently ensures a local project exists in the user's cloud project catalog
    /// (`PUT /account/v1/projects/:id`), returning the canonical cloud project ID.
    @discardableResult
    static func ensureCloudProjectExists(
        origin: URL,
        bearerToken: String,
        candidateCloudId: String,
        projectName: String,
        session: URLSession = .shared
    ) async throws -> String {
        let safeId = try requirePathID(candidateCloudId, label: "projectId")
        let trimmedName = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ProjectContextClientError.invalidRequest("Project name is required.")
        }
        let api = AccountAPI(origin: origin, session: session)
        struct ProjectPutReply: Decodable {
            let project: AccountProjectRecord?
            let error: String?
        }
        let (status, data) = try await api.result(
            "PUT",
            "projects/\(safeId)",
            token: bearerToken,
            body: ["baseRevision": 0, "name": trimmedName, "archived": false]
        )
        let reply = try? JSONDecoder().decode(ProjectPutReply.self, from: data)
        return try acceptedCloudProjectID(
            status: status,
            errorCode: reply?.error,
            record: reply?.project,
            candidateCloudId: safeId
        )
    }

    /// Decides whether a `PUT /projects/:id` reply confirms *this* project.
    /// A 409 `name_taken` carries whichever record already holds the name; adopting
    /// it would silently move findings/segments into another project. Only a record
    /// whose id is the one requested is accepted; anything else is a conflict the
    /// person has to resolve before assigning.
    static func acceptedCloudProjectID(
        status: Int,
        errorCode: String?,
        record: AccountProjectRecord?,
        candidateCloudId: String
    ) throws -> String {
        let candidate = candidateCloudId.trimmingCharacters(in: .whitespacesAndNewlines)
        let acceptable = (200..<300).contains(status)
            || (status == 409 && (errorCode == "name_taken" || errorCode == "revision_conflict"))
        // Without a live record the reply says nothing about identity: same
        // failure as before this check existed.
        guard acceptable, let record, !record.deleted else {
            throw ProjectContextClientError.apiError(status: status, code: errorCode ?? "project_not_found")
        }
        let returned = record.id.trimmingCharacters(in: .whitespacesAndNewlines)
        // Same comparison as `namesSameProject`: ids are matched ignoring case.
        guard !candidate.isEmpty, returned.caseInsensitiveCompare(candidate) == .orderedSame else {
            throw ProjectContextClientError.apiError(status: status, code: "project_identity_conflict")
        }
        return returned
    }

    private static func serializeNearbyMeetings(_ meetings: [NearbyScheduledMeeting], includeAttendees: Bool) -> [[String: Any]] {
        meetings.prefix(5).map { meeting in
            var item: [String: Any] = [
                "dedupKey": meeting.dedupKey,
                "title": meeting.title,
                "startTs": meeting.startTs,
                "endTs": meeting.endTs,
                "minutesDelta": meeting.minutesDelta,
                "organizerEmail": meeting.organizerEmail,
            ]
            if includeAttendees && !meeting.attendees.isEmpty {
                item["attendees"] = meeting.attendees.prefix(20).map { attendee -> [String: Any] in
                    var dict: [String: Any] = [:]
                    if let name = attendee.name { dict["name"] = name }
                    if let email = attendee.email { dict["email"] = email }
                    return dict
                }
            } else {
                item["attendees"] = [] as [[String: Any]]
            }
            if let recId = meeting.recommendedProjectId { item["recommendedProjectId"] = recId }
            if let recName = meeting.recommendedProjectName { item["recommendedProjectName"] = recName }
            return item
        }
    }

    static func boundedAnalyzeBody(
        request: MeetingContextAnalysisRequest,
        maxPayloadBytes: Int = maxAnalyzePayloadBytes
    ) throws -> [String: Any] {
        let trimmedTranscript = request.transcriptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTranscript.isEmpty else {
            throw ProjectContextClientError.invalidRequest("Transcript text is required.")
        }
        let cleanProject = request.currentProject.trimmingCharacters(in: .whitespacesAndNewlines)
        var body: [String: Any] = [
            "transcriptText": trimmedTranscript,
            "title": request.title,
            "date": request.date,
            "currentProject": cleanProject.isEmpty ? "Unclassified" : cleanProject,
            "attendees": request.attendees,
            "organizerEmail": request.organizerEmail,
            "winnerAccountEmail": request.winnerAccountEmail,
            "calendarId": request.calendarId,
        ]
        if let startedAt = request.startedAt?.trimmingCharacters(in: .whitespacesAndNewlines), !startedAt.isEmpty {
            body["startedAt"] = startedAt
        }
        if !request.descriptionText.isEmpty {
            body["descriptionText"] = request.descriptionText
        }
        if let nearbyMeetings = request.nearbyMeetings, !nearbyMeetings.isEmpty {
            body["nearbyMeetings"] = serializeNearbyMeetings(nearbyMeetings, includeAttendees: true)
        }

        if try JSONSerialization.data(withJSONObject: body).count <= maxPayloadBytes {
            return body
        }

        if let desc = body["descriptionText"] as? String {
            let maxDescChars = min(8_000, max(0, maxPayloadBytes / 8))
            if desc.count > maxDescChars {
                if maxDescChars == 0 {
                    body.removeValue(forKey: "descriptionText")
                } else {
                    body["descriptionText"] = String(desc.prefix(maxDescChars))
                }
                if try JSONSerialization.data(withJSONObject: body).count <= maxPayloadBytes {
                    return body
                }
            }
        }

        // If nearbyMeetings alone prevents leaving room for at least a minimal transcript,
        // first compact (strip attendee details) and then drop if the budget is very tight.
        let utf8 = trimmedTranscript.utf8
        let firstCharacterEnd = trimmedTranscript.index(after: trimmedTranscript.startIndex)
        let minPrefixBytes = max(1, utf8.distance(from: utf8.startIndex, to: firstCharacterEnd))

        func minimalBodyFits() -> Bool {
            var probe = body
            probe["transcriptText"] = String(trimmedTranscript[..<firstCharacterEnd])
            return ((try? JSONSerialization.data(withJSONObject: probe).count) ?? Int.max) <= maxPayloadBytes
        }

        if let nearbyMeetings = request.nearbyMeetings, !nearbyMeetings.isEmpty, !minimalBodyFits() {
            body["nearbyMeetings"] = serializeNearbyMeetings(nearbyMeetings, includeAttendees: false)
            if !minimalBodyFits() {
                body.removeValue(forKey: "nearbyMeetings")
            }
        }
        if !minimalBodyFits() {
            body.removeValue(forKey: "descriptionText")
            if !minimalBodyFits() {
                body.removeValue(forKey: "startedAt")
            }
        }

        var low = minPrefixBytes
        var high = utf8.count
        var bestPrefixEnd: String.Index?

        func makeCandidate(upTo endIndex: String.Index, includeSuffix: Bool) -> String {
            let prefix = String(trimmedTranscript[..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prefix.isEmpty else { return "" }
            return includeSuffix ? prefix + analyzeTruncationSuffix : prefix
        }

        while low <= high {
            let mid = (low + high) / 2
            var endIndex = utf8.index(utf8.startIndex, offsetBy: mid)
            while endIndex > trimmedTranscript.startIndex,
                  endIndex.samePosition(in: trimmedTranscript) == nil {
                endIndex = utf8.index(before: endIndex)
            }
            let candidate = makeCandidate(upTo: endIndex, includeSuffix: true)
            if candidate.isEmpty {
                low = mid + 1
                continue
            }
            body["transcriptText"] = candidate
            let size = (try? JSONSerialization.data(withJSONObject: body).count) ?? Int.max
            if size <= maxPayloadBytes {
                bestPrefixEnd = endIndex
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        if let bestPrefixEnd {
            var snapped = trimmedTranscript[..<bestPrefixEnd]
            if let lastBreak = snapped.lastIndex(where: { $0 == "\n" || $0 == " " }),
               snapped.distance(from: lastBreak, to: snapped.endIndex) <= 120,
               lastBreak > snapped.startIndex {
                snapped = snapped[..<lastBreak]
            }
            let finalText = String(snapped).trimmingCharacters(in: .whitespacesAndNewlines) + analyzeTruncationSuffix
            body["transcriptText"] = finalText
            if try JSONSerialization.data(withJSONObject: body).count <= maxPayloadBytes {
                return body
            }
        }

        // Fallback when maxPayloadBytes is too tight for the truncation notice itself.
        low = minPrefixBytes
        high = utf8.count
        var fallbackText: String?
        while low <= high {
            let mid = (low + high) / 2
            var endIndex = utf8.index(utf8.startIndex, offsetBy: mid)
            while endIndex > trimmedTranscript.startIndex,
                  endIndex.samePosition(in: trimmedTranscript) == nil {
                endIndex = utf8.index(before: endIndex)
            }
            let candidate = makeCandidate(upTo: endIndex, includeSuffix: false)
            if candidate.isEmpty {
                low = mid + 1
                continue
            }
            body["transcriptText"] = candidate
            let size = (try? JSONSerialization.data(withJSONObject: body).count) ?? Int.max
            if size <= maxPayloadBytes {
                fallbackText = candidate
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard let fallbackText else {
            throw ProjectContextClientError.invalidRequest("Meeting analysis request exceeds payload size limit.")
        }
        body["transcriptText"] = fallbackText
        return body
    }

    /// Normalizes meeting UUIDs to trimmed lowercase to match Coordinator visibility/publication keys.
    static func normalizeMeetingId(_ meetingId: String) -> String {
        meetingId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: - Invitations & Memberships

    static func createInvitation(
        origin: URL,
        bearerToken: String,
        projectId: String,
        request: SharedProjectInvitationRequest,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> SharedProjectInvitationResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let cleanEmail = request.targetEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanEmail.contains("@") else {
            throw ProjectContextClientError.invalidRequest(
                PublicUICopy.text("Enter a valid email address.", "Introduce un correo válido.")
            )
        }
        guard SharedProjectRole.assignableRoles.contains(request.role) else {
            throw ProjectContextClientError.invalidRequest(
                PublicUICopy.text("Invitations must use admin, member, or guest role.",
                                  "Las invitaciones deben usar rol admin, member o guest.")
            )
        }
        var body: [String: Any] = [
            "targetEmail": cleanEmail,
            "role": request.role.rawValue,
            "historicalScope": request.historicalScope.rawValue,
            "explicitItemIds": request.explicitItemIds,
            "requiresApproval": request.requiresApproval,
        ]
        if let ownerUserId = request.ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        if let cutoff = request.historyCutoffAt, !cutoff.isEmpty { body["historyCutoffAt"] = cutoff }
        if let ttlMs = request.ttlMs { body["ttlMs"] = ttlMs }

        func send(_ body: [String: Any]) async throws -> SharedProjectInvitationResponse {
            try await sendJSON(
                SharedProjectInvitationResponse.self,
                origin: origin,
                bearerToken: bearerToken,
                method: "POST",
                path: "account/v1/context/projects/\(safeProject)/invitations",
                body: body,
                projectIdForPurge: safeProject,
                session: session,
                onMembershipRevoked: onMembershipRevoked
            )
        }
        let inviterEmail = request.inviterEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !inviterEmail.isEmpty else { return try await send(body) }
        var named = body
        named["inviterEmail"] = inviterEmail
        do {
            return try await send(named)
        } catch ProjectContextClientError.apiError(_, "invalid_inviter_email") {
            // The address this Mac remembers from sign-in is no longer one of the account's. The
            // service refused before writing anything, so ask again and let it pick the address.
            return try await send(body)
        }
    }

    /// Invitations an admin sent for a project, live ones first. Follows the service's pages to
    /// the end (bounded, so a service that never stops paging cannot hold the app).
    static func listInvitations(
        origin: URL,
        bearerToken: String,
        projectId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> ProjectSentInvitationsPage {
        let safeProject = try requirePathID(projectId, label: "projectId")
        var all: ProjectSentInvitationsPage?
        var cursor: String?
        for _ in 0..<invitationPageLimit {
            var query = [URLQueryItem(name: "limit", value: "200")]
            if let ownerUserId, !ownerUserId.isEmpty { query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId)) }
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let page = try await sendJSON(
                ProjectSentInvitationsPage.self,
                origin: origin,
                bearerToken: bearerToken,
                method: "GET",
                path: "account/v1/context/projects/\(safeProject)/invitations",
                query: query,
                projectIdForPurge: safeProject,
                session: session,
                onMembershipRevoked: onMembershipRevoked
            )
            if all == nil { all = page } else { all?.invitations.append(contentsOf: page.invitations) }
            guard let next = page.nextCursor, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        all?.nextCursor = nil
        guard let all else { throw ProjectContextClientError.invalidResponse }
        return all
    }

    /// Removes an invitation: its link stops working. Safe to repeat.
    static func revokeInvitation(
        origin: URL,
        bearerToken: String,
        projectId: String,
        invitationId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> RevokeProjectInvitationResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let safeInvitation = try requirePathID(invitationId, label: "invitationId")
        var query: [URLQueryItem] = []
        if let ownerUserId, !ownerUserId.isEmpty { query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId)) }
        return try await sendJSON(
            RevokeProjectInvitationResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "DELETE",
            path: "account/v1/context/projects/\(safeProject)/invitations/\(safeInvitation)",
            query: query,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    /// A new link for the same invitation, good for 7 more days. The previous link stops working.
    static func resendInvitation(
        origin: URL,
        bearerToken: String,
        projectId: String,
        invitationId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> SharedProjectInvitationResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let safeInvitation = try requirePathID(invitationId, label: "invitationId")
        var body: [String: Any] = [:]
        if let ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        return try await sendJSON(
            SharedProjectInvitationResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/projects/\(safeProject)/invitations/\(safeInvitation)/resend",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    /// Live invitations addressed to the signed-in person, all pages (bounded).
    static func pendingInvitations(
        origin: URL,
        bearerToken: String,
        session: URLSession = .shared
    ) async throws -> [PendingProjectInvitation] {
        var all: [PendingProjectInvitation] = []
        var cursor: String?
        for _ in 0..<invitationPageLimit {
            var query = [URLQueryItem(name: "limit", value: "100")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let page = try await sendJSON(
                PendingProjectInvitationsPage.self,
                origin: origin,
                bearerToken: bearerToken,
                method: "GET",
                path: "account/v1/context/invitations/pending",
                query: query,
                projectIdForPurge: nil,
                session: session,
                onMembershipRevoked: nil
            )
            all.append(contentsOf: page.invitations)
            guard let next = page.nextCursor, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return all
    }

    /// Who invites and to what, for the token of a link. Reads only: it never joins anyone.
    static func previewInvitation(
        origin: URL,
        bearerToken: String,
        token: String,
        session: URLSession = .shared
    ) async throws -> PendingProjectInvitation {
        guard ProjectInvitationLink.isToken(token) else {
            throw ProjectContextClientError.apiError(status: 404, code: "invalid_invitation")
        }
        return try await sendJSON(
            ProjectInvitationPreviewResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/invitations/preview",
            body: ["token": token],
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        ).invitation
    }

    /// Accepts one of the signed-in person's own pending invitations by its identifier.
    static func acceptInvitation(
        origin: URL,
        bearerToken: String,
        invitationId: String,
        session: URLSession = .shared
    ) async throws -> AcceptInvitationResponse {
        let safeInvitation = try requirePathID(invitationId, label: "invitationId")
        return try await sendJSON(
            AcceptInvitationResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/invitations/accept",
            body: ["invitationId": safeInvitation],
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        )
    }

    /// The name the signed-in person chose to be shown as in invitations, or nil when unset.
    static func displayName(
        origin: URL,
        bearerToken: String,
        session: URLSession = .shared
    ) async throws -> String? {
        try await sendJSON(
            AccountDisplayNameResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/profile/display-name",
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        ).displayName
    }

    @discardableResult
    static func setDisplayName(
        origin: URL,
        bearerToken: String,
        displayName: String,
        session: URLSession = .shared
    ) async throws -> String? {
        try await sendJSON(
            AccountDisplayNameResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "PUT",
            path: "account/v1/context/profile/display-name",
            body: ["displayName": displayName],
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        ).displayName
    }

    // MARK: - Shared with me (reads only)

    /// Other people's projects the signed-in person belongs to. A read: it changes nothing, and it
    /// carries no revocation handler, so no answer to it can reach the person's own project data.
    static func myMemberships(
        origin: URL,
        bearerToken: String,
        session: URLSession = .shared
    ) async throws -> [SharedWithMeProject] {
        try await sendJSON(
            SharedWithMeMembershipsResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/memberships/mine",
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        ).memberships
    }

    /// What the service hands a member for one shared project, always asked of its owner by name.
    /// A read, with no revocation handler and nothing written to the notes folder.
    static func sharedWithMeBundle(
        origin: URL,
        bearerToken: String,
        project: SharedWithMeProject,
        session: URLSession = .shared
    ) async throws -> SharedWithMeBundle {
        let safeProject = try requirePathID(project.projectId, label: "projectId")
        let safeOwner = try requirePathID(project.ownerUserId, label: "ownerUserId")
        return try await sendJSON(
            SharedWithMeBundle.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/projects/\(safeProject)/bundle",
            query: [URLQueryItem(name: "ownerUserId", value: safeOwner)],
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        )
    }

    // MARK: - Meetings shared with a project (ADR 0012 revision 4)

    /// What the signed-in person shares from the projects they own, and what they marked private.
    static func mySharingStatus(
        origin: URL,
        bearerToken: String,
        session: URLSession = .shared
    ) async throws -> OwnerSharingStatus {
        try await sendJSON(
            OwnerSharingStatus.self, origin: origin, bearerToken: bearerToken, method: "GET",
            path: "account/v1/context/shared-meetings/mine",
            projectIdForPurge: nil, session: session, onMembershipRevoked: nil
        )
    }

    private struct SharedMeetingAcknowledgment: Decodable { var meetingId: String }

    /// Lets the members of the owner's project read one meeting: the transcript the account
    /// already stores, and this summary when there is one. No transcript text is sent.
    static func shareMeeting(
        origin: URL,
        bearerToken: String,
        projectId: String,
        meetingId: String,
        recordingId: String,
        summary: String?,
        session: URLSession = .shared
    ) async throws {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let safeMeeting = try requirePathID(meetingId, label: "meetingId")
        var body: [String: Any] = ["recordingId": try requirePathID(recordingId, label: "recordingId")]
        if let summary, !summary.isEmpty { body["summaryMd"] = summary }
        _ = try await sendJSON(
            SharedMeetingAcknowledgment.self, origin: origin, bearerToken: bearerToken, method: "PUT",
            path: "account/v1/context/projects/\(safeProject)/meetings/\(safeMeeting)/share",
            body: body, projectIdForPurge: nil, session: session, onMembershipRevoked: nil
        )
    }

    /// The meetings of someone else's project the signed-in person may read: titles and dates.
    static func sharedWithMeMeetings(
        origin: URL,
        bearerToken: String,
        project: SharedWithMeProject,
        session: URLSession = .shared
    ) async throws -> [SharedWithMeMeeting] {
        let safeProject = try requirePathID(project.projectId, label: "projectId")
        let safeOwner = try requirePathID(project.ownerUserId, label: "ownerUserId")
        return try await sendJSON(
            SharedWithMeMeetingsResponse.self, origin: origin, bearerToken: bearerToken, method: "GET",
            path: "account/v1/context/projects/\(safeProject)/meetings/shared",
            query: [URLQueryItem(name: "ownerUserId", value: safeOwner)],
            projectIdForPurge: nil, session: session, onMembershipRevoked: nil
        ).meetings
    }

    /// One of those meetings: its summary, if the owner had one, and its transcript, as text.
    static func sharedWithMeMeeting(
        origin: URL,
        bearerToken: String,
        project: SharedWithMeProject,
        meetingId: String,
        session: URLSession = .shared
    ) async throws -> SharedWithMeMeetingText {
        let safeProject = try requirePathID(project.projectId, label: "projectId")
        let safeOwner = try requirePathID(project.ownerUserId, label: "ownerUserId")
        let safeMeeting = try requirePathID(meetingId, label: "meetingId")
        return try await sendJSON(
            SharedWithMeMeetingResponse.self, origin: origin, bearerToken: bearerToken, method: "GET",
            path: "account/v1/context/projects/\(safeProject)/meetings/shared/\(safeMeeting)",
            query: [URLQueryItem(name: "ownerUserId", value: safeOwner)],
            projectIdForPurge: nil, session: session, onMembershipRevoked: nil
        ).meeting
    }

    /// Most pages either invitation list will follow.
    private static let invitationPageLimit = 20

    static func acceptInvitation(
        origin: URL,
        bearerToken: String,
        token: String,
        session: URLSession = .shared
    ) async throws -> AcceptInvitationResponse {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            throw ProjectContextClientError.invalidRequest(
                PublicUICopy.text("Invitation token is required.", "El token de invitación es obligatorio.")
            )
        }
        return try await sendJSON(
            AcceptInvitationResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/invitations/accept",
            body: ["token": cleanToken],
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        )
    }

    static func listMemberships(
        origin: URL,
        bearerToken: String,
        projectId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> SharedProjectMembershipsResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        var query: [URLQueryItem] = []
        if let ownerUserId, !ownerUserId.isEmpty {
            query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId))
        }
        return try await sendJSON(
            SharedProjectMembershipsResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/projects/\(safeProject)/memberships",
            query: query,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func approveMembership(
        origin: URL,
        bearerToken: String,
        projectId: String,
        memberUserId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> ApproveMembershipResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let safeMember = try requirePathID(memberUserId, label: "memberUserId")
        var body: [String: Any] = [:]
        if let ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        return try await sendJSON(
            ApproveMembershipResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/projects/\(safeProject)/memberships/\(safeMember)/approve",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func updateMembership(
        origin: URL,
        bearerToken: String,
        projectId: String,
        memberUserId: String,
        ownerUserId: String? = nil,
        role: SharedProjectRole? = nil,
        historicalScope: SharedProjectHistoricalScope? = nil,
        historyCutoffAt: String? = nil,
        explicitItemIds: [String]? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> UpdateMembershipResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let safeMember = try requirePathID(memberUserId, label: "memberUserId")
        var body: [String: Any] = [:]
        if let ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        if let role {
            guard SharedProjectRole.assignableRoles.contains(role) else {
                throw ProjectContextClientError.invalidRequest(
                    PublicUICopy.text("Use transfer ownership to assign owner role.",
                                      "Usa transferir propiedad para asignar el rol de propietario.")
                )
            }
            body["role"] = role.rawValue
        }
        if let historicalScope { body["historicalScope"] = historicalScope.rawValue }
        if let historyCutoffAt { body["historyCutoffAt"] = historyCutoffAt }
        if let explicitItemIds { body["explicitItemIds"] = explicitItemIds }

        return try await sendJSON(
            UpdateMembershipResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "PATCH",
            path: "account/v1/context/projects/\(safeProject)/memberships/\(safeMember)",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func revokeMembership(
        origin: URL,
        bearerToken: String,
        projectId: String,
        memberUserId: String,
        ownerUserId: String? = nil,
        currentUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> LeaveOrOffboardResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let safeMember = try requirePathID(memberUserId, label: "memberUserId")
        var query: [URLQueryItem] = []
        if let ownerUserId, !ownerUserId.isEmpty {
            query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId))
        }
        let result = try await sendJSON(
            LeaveOrOffboardResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "DELETE",
            path: "account/v1/context/projects/\(safeProject)/memberships/\(safeMember)",
            query: query,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
        if result.purgeCaches, let currentUserId, safeMember == currentUserId, let onMembershipRevoked {
            await onMembershipRevoked(safeProject, result.revokedShareTokens)
        }
        return result
    }

    static func transferOwnership(
        origin: URL,
        bearerToken: String,
        projectId: String,
        newOwnerUserId: String,
        previousOwnerRole: SharedProjectRole = .admin,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> TransferOwnershipResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let cleanNewOwner = newOwnerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanNewOwner.isEmpty else {
            throw ProjectContextClientError.invalidRequest(
                PublicUICopy.text("Select a member to receive ownership.", "Selecciona un miembro para transferir la propiedad.")
            )
        }
        guard previousOwnerRole == .admin || previousOwnerRole == .member else {
            throw ProjectContextClientError.invalidRequest(
                PublicUICopy.text("Previous owner role must be admin or member.",
                                  "El rol del propietario anterior debe ser admin o member.")
            )
        }
        var body: [String: Any] = [
            "newOwnerUserId": cleanNewOwner,
            "previousOwnerRole": previousOwnerRole.rawValue,
        ]
        if let ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        return try await sendJSON(
            TransferOwnershipResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/projects/\(safeProject)/transfer-ownership",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func leaveProject(
        origin: URL,
        bearerToken: String,
        projectId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> LeaveOrOffboardResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        var body: [String: Any] = [:]
        if let ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        let response = try await sendJSON(
            LeaveOrOffboardResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/projects/\(safeProject)/leave",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
        if response.purgeCaches, let onMembershipRevoked {
            await onMembershipRevoked(safeProject, response.revokedShareTokens)
        }
        return response
    }

    static func offboardMember(
        origin: URL,
        bearerToken: String,
        projectId: String,
        memberUserId: String,
        ownerUserId: String? = nil,
        currentUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> LeaveOrOffboardResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        var body: [String: Any] = ["memberUserId": memberUserId]
        if let ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        let response = try await sendJSON(
            LeaveOrOffboardResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/projects/\(safeProject)/offboard",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
        if response.purgeCaches, let currentUserId, memberUserId == currentUserId, let onMembershipRevoked {
            await onMembershipRevoked(safeProject, response.revokedShareTokens)
        }
        return response
    }

    // MARK: - Auto-share & Meeting Visibility / Calendar Signal

    static func getAutoShare(
        origin: URL,
        bearerToken: String,
        projectId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> ProjectAutoShareState {
        let safeProject = try requirePathID(projectId, label: "projectId")
        var query: [URLQueryItem] = []
        if let ownerUserId, !ownerUserId.isEmpty {
            query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId))
        }
        return try await sendJSON(
            ProjectAutoShareState.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/projects/\(safeProject)/auto-share",
            query: query,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func setAutoShare(
        origin: URL,
        bearerToken: String,
        projectId: String,
        autoShareProjectMeetings: Bool,
        internalDomains: [String]? = nil,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> ProjectAutoShareState {
        let safeProject = try requirePathID(projectId, label: "projectId")
        var body: [String: Any] = [
            "autoShareProjectMeetings": autoShareProjectMeetings,
        ]
        if let internalDomains { body["internalDomains"] = internalDomains }
        if let ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        return try await sendJSON(
            ProjectAutoShareState.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "PUT",
            path: "account/v1/context/projects/\(safeProject)/auto-share",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func getMeetingVisibility(
        origin: URL,
        bearerToken: String,
        projectId: String,
        meetingId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> MeetingVisibilityState {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let normalizedMeetingId = try requirePathID(normalizeMeetingId(meetingId), label: "meetingId")
        var query: [URLQueryItem] = []
        if let ownerUserId, !ownerUserId.isEmpty {
            query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId))
        }
        return try await sendJSON(
            MeetingVisibilityState.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/projects/\(safeProject)/meetings/\(normalizedMeetingId)/visibility",
            query: query,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func setMeetingVisibility(
        origin: URL,
        bearerToken: String,
        projectId: String,
        meetingId: String,
        visibilityMode: MeetingVisibilityMode? = nil,
        calendarSignal: CalendarSignalPayload? = nil,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> MeetingVisibilityState {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let normalizedMeetingId = try requirePathID(normalizeMeetingId(meetingId), label: "meetingId")
        var body: [String: Any] = [:]
        if let ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        if let visibilityMode { body["visibilityMode"] = visibilityMode.rawValue }
        if let calendarSignal {
            body["calendarSignal"] = [
                "invitedEmails": calendarSignal.invitedEmails,
                "confirmedAttendees": calendarSignal.confirmedAttendees,
            ]
        }
        return try await sendJSON(
            MeetingVisibilityState.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "PUT",
            path: "account/v1/context/projects/\(safeProject)/meetings/\(normalizedMeetingId)/visibility",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    // MARK: - Epistemic Context Items, Bundle & GitHub Evidence

    static func listContextItems(
        origin: URL,
        bearerToken: String,
        projectId: String,
        ownerUserId: String? = nil,
        artifactKind: EpistemicArtifactKind? = nil,
        includeOwnDrafts: Bool = false,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> ProjectContextItemsResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        var query: [URLQueryItem] = []
        if let ownerUserId, !ownerUserId.isEmpty {
            query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId))
        }
        if let artifactKind {
            query.append(URLQueryItem(name: "artifactKind", value: artifactKind.rawValue))
        }
        if includeOwnDrafts {
            query.append(URLQueryItem(name: "includeOwnDrafts", value: "true"))
        }
        return try await sendJSON(
            ProjectContextItemsResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/projects/\(safeProject)/context-items",
            query: query,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func createContextItem(
        origin: URL,
        bearerToken: String,
        projectId: String,
        request: CreateEpistemicContextItemRequest,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> EpistemicContextItem {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let status = request.claimStatus ?? request.artifactKind.defaultClaimStatus
        guard request.artifactKind.isValid(claimStatus: status) else {
            throw ProjectContextClientError.epistemicValidation(
                PublicUICopy.text(
                    "Commercial interviews cannot be marked as accepted or verified implementation.",
                    "Las entrevistas comerciales no pueden marcarse como decisión cerrada ni implementación verificada."
                )
            )
        }
        let cleanTitle = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanQuote = request.excerptQuote.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSourceType = request.sourceType.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSourceId = request.sourceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !cleanQuote.isEmpty, !cleanSourceType.isEmpty, !cleanSourceId.isEmpty else {
            throw ProjectContextClientError.epistemicValidation(
                PublicUICopy.text("Title, source, and citation quote are required.",
                                  "El título, la fuente y la cita de respaldo son obligatorios.")
            )
        }

        var body: [String: Any] = [
            "artifactKind": request.artifactKind.rawValue,
            "claimStatus": status.rawValue,
            "title": cleanTitle,
            "bodyMd": request.bodyMd,
            "sourceType": cleanSourceType,
            "sourceId": cleanSourceId,
            "sourceRef": request.sourceRef,
            "repoFullName": request.repoFullName,
            "excerptQuote": cleanQuote,
            "untrustedEvidence": request.untrustedEvidence,
            "visibility": request.visibility.rawValue,
        ]
        if let id = request.id, !id.isEmpty { body["id"] = id }
        if let ownerUserId = request.ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        if let supersedes = request.supersedesItemId, !supersedes.isEmpty { body["supersedesItemId"] = supersedes }
        if let addresses = request.addressesItemId, !addresses.isEmpty { body["addressesItemId"] = addresses }
        if let occurredAt = request.occurredAt, !occurredAt.isEmpty { body["occurredAt"] = occurredAt }

        struct Wrapper: Decodable { let item: EpistemicContextItem }
        return try await sendJSON(
            Wrapper.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/projects/\(safeProject)/context-items",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        ).item
    }

    static func updateContextItem(
        origin: URL,
        bearerToken: String,
        projectId: String,
        itemId: String,
        request: UpdateEpistemicContextItemRequest,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> EpistemicContextItem {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let safeItem = try requirePathID(itemId, label: "itemId")
        var body: [String: Any] = [:]
        if let ownerUserId = request.ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        if let claimStatus = request.claimStatus { body["claimStatus"] = claimStatus.rawValue }
        if let title = request.title {
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty else {
                throw ProjectContextClientError.epistemicValidation(
                    PublicUICopy.text("Title cannot be empty.", "El título no puede estar vacío.")
                )
            }
            body["title"] = cleanTitle
        }
        if let bodyMd = request.bodyMd { body["bodyMd"] = bodyMd }
        if let supersedes = request.supersedesItemId { body["supersedesItemId"] = supersedes }
        if let addresses = request.addressesItemId { body["addressesItemId"] = addresses }
        if let sourceType = request.sourceType { body["sourceType"] = sourceType }
        if let sourceId = request.sourceId { body["sourceId"] = sourceId }
        if let sourceRef = request.sourceRef { body["sourceRef"] = sourceRef }
        if let repoFullName = request.repoFullName { body["repoFullName"] = repoFullName }
        if let excerptQuote = request.excerptQuote {
            let cleanQuote = excerptQuote.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanQuote.isEmpty else {
                throw ProjectContextClientError.epistemicValidation(
                    PublicUICopy.text("Citation quote cannot be empty.", "La cita de respaldo no puede estar vacía.")
                )
            }
            body["excerptQuote"] = cleanQuote
        }
        if let untrustedEvidence = request.untrustedEvidence { body["untrustedEvidence"] = untrustedEvidence }
        if let visibility = request.visibility { body["visibility"] = visibility.rawValue }
        if let expectedRevision = request.expectedRevision { body["expectedRevision"] = expectedRevision }

        struct Wrapper: Decodable { let item: EpistemicContextItem }
        return try await sendJSON(
            Wrapper.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "PATCH",
            path: "account/v1/context/projects/\(safeProject)/context-items/\(safeItem)",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        ).item
    }

    @discardableResult
    static func revokeContextItem(
        origin: URL,
        bearerToken: String,
        projectId: String,
        itemId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> RevokeEpistemicContextItemResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let safeItem = try requirePathID(itemId, label: "itemId")
        var query: [URLQueryItem] = []
        if let ownerUserId, !ownerUserId.isEmpty {
            query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId))
        }
        return try await sendJSON(
            RevokeEpistemicContextItemResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "DELETE",
            path: "account/v1/context/projects/\(safeProject)/context-items/\(safeItem)",
            query: query,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func fetchProjectBundle(
        origin: URL,
        bearerToken: String,
        projectId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> ProjectLivingBundlePayload {
        let safeProject = try requirePathID(projectId, label: "projectId")
        var query: [URLQueryItem] = []
        if let ownerUserId, !ownerUserId.isEmpty {
            query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId))
        }
        return try await sendJSON(
            ProjectLivingBundlePayload.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/projects/\(safeProject)/bundle",
            query: query,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    // MARK: - Ontology Sync: Project Cards, Organizations, and People

    struct CloudProjectCard: Codable, Equatable, Sendable {
        var projectId: String
        var organizationId: String?
        var summary: String
        var activeGoals: [String]
        var keyEntities: [String]
        var domains: [String]
        var aliases: [String]
        var disambiguationHints: String
        var antiSignals: [String]
        var revision: Int
        var updatedAt: String
    }

    struct CloudProjectCardResponse: Codable, Equatable, Sendable {
        var ok: Bool
        var projectId: String
        var ownerUserId: String
        var restricted: Bool?
        var card: CloudProjectCard?
    }

    struct UpsertCloudProjectCardRequest: Equatable, Sendable {
        var ownerUserId: String?
        var organizationId: String?
        var clearOrganization: Bool
        var summary: String?
        var activeGoals: [String]?
        var keyEntities: [String]?
        var domains: [String]?
        var aliases: [String]?
        var disambiguationHints: String?
        var antiSignals: [String]?

        init(
            ownerUserId: String? = nil,
            organizationId: String? = nil,
            clearOrganization: Bool = false,
            summary: String? = nil,
            activeGoals: [String]? = nil,
            keyEntities: [String]? = nil,
            domains: [String]? = nil,
            aliases: [String]? = nil,
            disambiguationHints: String? = nil,
            antiSignals: [String]? = nil
        ) {
            self.ownerUserId = ownerUserId
            self.organizationId = organizationId
            self.clearOrganization = clearOrganization
            self.summary = summary
            self.activeGoals = activeGoals
            self.keyEntities = keyEntities
            self.domains = domains
            self.aliases = aliases
            self.disambiguationHints = disambiguationHints
            self.antiSignals = antiSignals
        }
    }

    struct CloudOrganization: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        var kind: String
        var notes: String
        var archived: Bool?
        var revision: Int?
        var updatedAt: String?

        init(
            id: String = UUID().uuidString.lowercased(),
            name: String,
            kind: String = "client",
            notes: String = "",
            archived: Bool? = false,
            revision: Int? = nil,
            updatedAt: String? = nil
        ) {
            self.id = id
            self.name = name
            self.kind = kind
            self.notes = notes
            self.archived = archived
            self.revision = revision
            self.updatedAt = updatedAt
        }
    }

    struct CloudPersonProjectRole: Codable, Equatable, Sendable {
        var projectId: String
        var role: String
        var updatedAt: String?

        init(projectId: String, role: String, updatedAt: String? = nil) {
            self.projectId = projectId
            self.role = role
            self.updatedAt = updatedAt
        }
    }

    struct CloudPerson: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        var aliases: [String]
        var emails: [String]
        var archived: Bool
        var notes: String
        var revision: Int?
        var projectRoles: [CloudPersonProjectRole]
        var updatedAt: String?

        init(
            id: String = UUID().uuidString.lowercased(),
            name: String,
            aliases: [String] = [],
            emails: [String] = [],
            archived: Bool = false,
            notes: String = "",
            revision: Int? = nil,
            projectRoles: [CloudPersonProjectRole] = [],
            updatedAt: String? = nil
        ) {
            self.id = id
            self.name = name
            self.aliases = aliases
            self.emails = emails
            self.archived = archived
            self.notes = notes
            self.revision = revision
            self.projectRoles = projectRoles
            self.updatedAt = updatedAt
        }
    }

    struct CloudPeopleSyncResponse: Codable, Equatable, Sendable {
        var ok: Bool
        var syncedCount: Int
        var people: [CloudPerson]
    }

    static func fetchProjectCard(
        origin: URL,
        bearerToken: String,
        projectId: String,
        ownerUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> CloudProjectCardResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        var query: [URLQueryItem] = []
        if let ownerUserId, !ownerUserId.isEmpty {
            query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId))
        }
        return try await sendJSON(
            CloudProjectCardResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/projects/\(safeProject)/card",
            query: query,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func upsertProjectCard(
        origin: URL,
        bearerToken: String,
        projectId: String,
        request: UpsertCloudProjectCardRequest,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> CloudProjectCardResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        var body: [String: Any] = [:]
        if let ownerUserId = request.ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        if request.clearOrganization {
            body["organizationId"] = NSNull()
        } else if let organizationId = request.organizationId {
            body["organizationId"] = organizationId
        }
        if let summary = request.summary { body["summary"] = summary }
        if let activeGoals = request.activeGoals { body["activeGoals"] = activeGoals }
        if let keyEntities = request.keyEntities { body["keyEntities"] = keyEntities }
        if let domains = request.domains { body["domains"] = domains }
        if let aliases = request.aliases { body["aliases"] = aliases }
        if let hints = request.disambiguationHints { body["disambiguationHints"] = hints }
        if let antiSignals = request.antiSignals { body["antiSignals"] = antiSignals }
        return try await sendJSON(
            CloudProjectCardResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "PUT",
            path: "account/v1/context/projects/\(safeProject)/card",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    static func listOrganizations(
        origin: URL,
        bearerToken: String,
        session: URLSession = .shared
    ) async throws -> [CloudOrganization] {
        struct Wrapper: Decodable { let organizations: [CloudOrganization] }
        return try await sendJSON(
            Wrapper.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/organizations",
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        ).organizations
    }

    static func upsertOrganization(
        origin: URL,
        bearerToken: String,
        organization: CloudOrganization,
        session: URLSession = .shared
    ) async throws -> CloudOrganization {
        let cleanName = organization.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            throw ProjectContextClientError.invalidRequest("Organization name is required.")
        }
        let safeId = try requirePathID(organization.id, label: "organizationId")
        var body: [String: Any] = [
            "id": safeId,
            "name": cleanName,
            "kind": organization.kind,
            "notes": organization.notes,
        ]
        if let archived = organization.archived {
            body["archived"] = archived
        }
        struct Wrapper: Decodable { let organization: CloudOrganization }
        return try await sendJSON(
            Wrapper.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/organizations",
            body: body,
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        ).organization
    }

    static func listPeople(
        origin: URL,
        bearerToken: String,
        includeArchived: Bool = false,
        session: URLSession = .shared
    ) async throws -> [CloudPerson] {
        struct Wrapper: Decodable { let people: [CloudPerson] }
        let query = includeArchived ? [URLQueryItem(name: "includeArchived", value: "true")] : []
        return try await sendJSON(
            Wrapper.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/people",
            query: query,
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        ).people
    }

    static func upsertPerson(
        origin: URL,
        bearerToken: String,
        person: CloudPerson,
        session: URLSession = .shared
    ) async throws -> CloudPerson {
        let cleanName = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            throw ProjectContextClientError.invalidRequest("Person name is required.")
        }
        let safeId = try requirePathID(person.id, label: "personId")
        let body: [String: Any] = [
            "id": safeId,
            "name": cleanName,
            "aliases": person.aliases,
            "emails": person.emails,
            "archived": person.archived,
            "notes": person.notes,
            "projectRoles": person.projectRoles.map {
                ["projectId": $0.projectId, "role": $0.role]
            },
        ]
        struct Wrapper: Decodable { let person: CloudPerson }
        return try await sendJSON(
            Wrapper.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/people",
            body: body,
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        ).person
    }

    static func syncPeople(
        origin: URL,
        bearerToken: String,
        people: [CloudPerson],
        replaceMissing: Bool = false,
        session: URLSession = .shared
    ) async throws -> CloudPeopleSyncResponse {
        let entries: [[String: Any]] = people.map { person in
            [
                "id": person.id,
                "name": person.name,
                "aliases": person.aliases,
                "emails": person.emails,
                "archived": person.archived,
                "notes": person.notes,
                "projectRoles": person.projectRoles.map {
                    ["projectId": $0.projectId, "role": $0.role]
                },
            ]
        }
        let body: [String: Any] = [
            "people": entries,
            "replaceMissing": replaceMissing,
        ]
        return try await sendJSON(
            CloudPeopleSyncResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/people/sync",
            body: body,
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        )
    }

    static func upsertPersonProjectRole(
        origin: URL,
        bearerToken: String,
        personId: String,
        projectId: String,
        role: String,
        session: URLSession = .shared
    ) async throws -> CloudPersonProjectRole {
        let safePerson = try requirePathID(personId, label: "personId")
        let safeProject = try requirePathID(projectId, label: "projectId")
        let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRole.isEmpty else {
            throw ProjectContextClientError.invalidRequest("Role is required.")
        }
        struct Wrapper: Decodable { let role: CloudPersonProjectRole }
        return try await sendJSON(
            Wrapper.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "PUT",
            path: "account/v1/context/people/\(safePerson)/roles/\(safeProject)",
            body: ["role": cleanRole],
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        ).role
    }

    static func shareGitHubEvidence(
        origin: URL,
        bearerToken: String,
        projectId: String,
        bindingId: String,
        request: ShareGitHubEvidenceRequest,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> ShareGitHubEvidenceResponse {
        let safeProject = try requirePathID(projectId, label: "projectId")
        let safeBinding = try requirePathID(bindingId, label: "bindingId")
        var body: [String: Any] = [
            "claimStatus": request.claimStatus.rawValue,
        ]
        if let ownerUserId = request.ownerUserId, !ownerUserId.isEmpty { body["ownerUserId"] = ownerUserId }
        if let evidenceId = request.evidenceId, !evidenceId.isEmpty { body["evidenceId"] = evidenceId }
        if let sourceRef = request.sourceRef, !sourceRef.isEmpty { body["sourceRef"] = sourceRef }
        if let title = request.title, !title.isEmpty { body["title"] = title }
        if let bodyMd = request.bodyMd, !bodyMd.isEmpty { body["bodyMd"] = bodyMd }
        if let quote = request.excerptQuote, !quote.isEmpty { body["excerptQuote"] = quote }
        if let addresses = request.addressesItemId, !addresses.isEmpty { body["addressesItemId"] = addresses }
        if let supersedes = request.supersedesItemId, !supersedes.isEmpty { body["supersedesItemId"] = supersedes }
        if let occurredAt = request.occurredAt, !occurredAt.isEmpty { body["occurredAt"] = occurredAt }

        return try await sendJSON(
            ShareGitHubEvidenceResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/projects/\(safeProject)/adapters/github/bindings/\(safeBinding)/share-evidence",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    // MARK: - WhatsApp Web Pilot (HAL-16)

    struct WhatsAppPilotStatusResponse: Decodable, Equatable, Sendable {
        var enabled: Bool
        var status: String
        var gap: String?
        var readOnly: Bool
        var rawHistoryExportAllowed: Bool
    }

    struct WhatsAppPilotSyncResponse: Decodable, Equatable, Sendable {
        var ok: Bool
        var status: String?
        var gap: String?
        var error: String?
        var bindingId: String?
        var projectId: String?
        var chatId: String?
        var readOnly: Bool?
        var partialCoverage: Bool?
        var observedFrom: String?
        var observedTo: String?
        var persistedFindings: Int
        var rawHistoryPersisted: Bool?
    }

    static func whatsappPilotStatus(
        origin: URL,
        bearerToken: String,
        session: URLSession = .shared
    ) async throws -> WhatsAppPilotStatusResponse {
        try await sendJSON(
            WhatsAppPilotStatusResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/whatsapp/status",
            projectIdForPurge: nil,
            session: session,
            onMembershipRevoked: nil
        )
    }

    static func syncWhatsAppPilot(
        origin: URL,
        bearerToken: String,
        binding: WhatsAppChatLinkBinding,
        projectAccountID: String,
        result: WhatsAppPilotSyncResult,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> WhatsAppPilotSyncResponse {
        let safeProject = try requirePathID(projectAccountID, label: "projectId")
        // Send ONLY locally-filtered work facts; never raw chat transcripts, attachments, or personal messages.
        let messagesPayload: [[String: Any]] = result.facts.map { fact in
            [
                "id": fact.opaqueSourceRef,
                "text": fact.finding,
                "observedAt": AccountMeeting.timestamp(fact.observedAt),
                "workRelevant": true,
            ]
        }
        let body: [String: Any] = [
            "bindingId": binding.id,
            "projectId": safeProject,
            "linkedChatId": binding.linkedChatId,
            "requestedChatId": binding.linkedChatId,
            "sessionState": result.coverage.sessionState.rawValue,
            "observedWindow": [
                "from": AccountMeeting.timestamp(result.coverage.observedFrom),
                "to": AccountMeeting.timestamp(result.coverage.observedTo),
            ],
            "messages": messagesPayload,
        ]
        return try await sendJSON(
            WhatsAppPilotSyncResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "POST",
            path: "account/v1/context/whatsapp/sync",
            body: body,
            projectIdForPurge: safeProject,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
    }

    // MARK: - Sync Outbox

    static func pullOutbox(
        origin: URL,
        bearerToken: String,
        scopeId: String,
        sinceRevision: Int = 0,
        ownerUserId: String? = nil,
        currentUserId: String? = nil,
        session: URLSession = .shared,
        onMembershipRevoked: MembershipRevocationHandler? = nil
    ) async throws -> OutboxPullResponse {
        let safeScope = try requirePathID(scopeId, label: "scopeId")
        var query = [URLQueryItem(name: "since", value: String(max(0, sinceRevision)))]
        if let ownerUserId, !ownerUserId.isEmpty {
            query.append(URLQueryItem(name: "ownerUserId", value: ownerUserId))
        }
        let response = try await sendJSON(
            OutboxPullResponse.self,
            origin: origin,
            bearerToken: bearerToken,
            method: "GET",
            path: "account/v1/context/sync/\(safeScope)/outbox",
            query: query,
            projectIdForPurge: safeScope,
            session: session,
            onMembershipRevoked: onMembershipRevoked
        )
        if let onMembershipRevoked {
            for event in response.events where event.eventType == "membership_revoked" {
                guard let payload = event.decodeMembershipRevokedPayload(),
                      payload.purgeCaches == true else { continue }
                // Only this user's revocation, and only for the scope this pull
                // asked for. An event that names nobody, names someone else, or
                // names another project must not delete this Mac's caches.
                let targetMember = payload.memberUserId?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let targetMember, !targetMember.isEmpty,
                      let currentUserId, targetMember == currentUserId else { continue }
                let namedProjectId = payload.effectiveProjectId?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard namesSameProject(namedProjectId, safeScope) else { continue }
                await onMembershipRevoked(safeScope, payload.revokedShareTokens ?? [])
            }
        }
        return response
    }

    // MARK: - Shared HTTP Transport & Revocation Handling

    private static func requirePathID(_ raw: String, label: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: "^[A-Za-z0-9._-]{1,128}$", options: .regularExpression) != nil else {
            throw ProjectContextClientError.invalidRequest("Invalid \(label)")
        }
        return trimmed
    }

    /// Whether a project id named by the service refers to the project this
    /// request asked about. An absent id says nothing and is accepted; case is
    /// ignored so a differently-cased echo cannot skip a legitimate purge.
    private static func namesSameProject(_ named: String?, _ requested: String) -> Bool {
        guard let named, !named.isEmpty else { return true }
        return named.caseInsensitiveCompare(requested) == .orderedSame
    }

    private struct ContextFailurePayload: Decodable {
        var error: String?
        var purgeCaches: Bool?
        var projectId: String?
        var revokedShareTokens: [String]?
    }

    private static func sendJSON<T: Decodable>(
        _ type: T.Type,
        origin: URL,
        bearerToken: String,
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: [String: Any]? = nil,
        projectIdForPurge: String?,
        timeoutInterval: TimeInterval? = nil,
        session: URLSession,
        onMembershipRevoked: MembershipRevocationHandler?
    ) async throws -> T {
        var url = origin.appendingPathComponent(path)
        if !query.isEmpty {
            url = url.appending(queryItems: query)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProjectContextClientError.invalidResponse
        }

        if !(200..<300).contains(http.statusCode) {
            let failure = try? JSONDecoder().decode(ContextFailurePayload.self, from: data)
            let code = failure?.error ?? "request_failed"
            if http.statusCode == 403 && (code == "membership_revoked" || failure?.purgeCaches == true) {
                // Purge what this request asked for, never what the response
                // names: a confused or hostile server must not be able to point
                // a revocation at an unrelated project's local cache. A body
                // naming a different project gets no purge at all.
                let requestedProjectId = projectIdForPurge ?? ""
                let namedProjectId = failure?.projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
                let matchesRequest = namesSameProject(namedProjectId, requestedProjectId)
                let shouldPurge = (failure?.purgeCaches ?? true) && matchesRequest
                if shouldPurge, !requestedProjectId.isEmpty, let onMembershipRevoked {
                    await onMembershipRevoked(requestedProjectId, failure?.revokedShareTokens ?? [])
                }
                throw ProjectContextClientError.membershipRevoked(projectId: requestedProjectId, purgeCaches: shouldPurge)
            }
            throw ProjectContextClientError.apiError(status: http.statusCode, code: code)
        }

        return try JSONDecoder().decode(type, from: data)
    }

    private static func safeFolderName(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Untitled" : cleaned
    }
}
