package app.halle.companion

import org.json.JSONArray
import org.json.JSONObject
import java.util.Locale

internal enum class SharedProjectRole(val wire: String, val labelEs: String) {
    OWNER("owner", "Propietario"),
    ADMIN("admin", "Admin"),
    MEMBER("member", "Miembro"),
    GUEST("guest", "Invitado");

    companion object {
        fun fromWire(raw: String?): SharedProjectRole? =
            entries.firstOrNull { it.wire.equals(raw?.trim(), ignoreCase = true) }

        val INVITABLE: List<SharedProjectRole> = listOf(ADMIN, MEMBER, GUEST)
    }
}

internal enum class HistoricalScope(val wire: String, val labelEs: String) {
    FROM_JOIN("from_join", "Desde que se une"),
    EXPLICIT_SUBSET("explicit_subset", "Elementos elegidos"),
    FULL_PROJECT("full_project", "Todo el proyecto");

    companion object {
        fun fromWire(raw: String?): HistoricalScope? =
            entries.firstOrNull { it.wire.equals(raw?.trim(), ignoreCase = true) }
    }
}

internal enum class MeetingVisibilityMode(val wire: String, val labelEs: String) {
    PRIVATE_DRAFT("private_draft", "Borrador privado"),
    PROJECT_SHARED("project_shared", "Compartida con el proyecto"),
    PRIVATE_OVERRIDE("private_override", "Mantener privada (excepción)");

    companion object {
        fun fromWire(raw: String?): MeetingVisibilityMode =
            entries.firstOrNull { it.wire.equals(raw?.trim(), ignoreCase = true) } ?: PRIVATE_DRAFT
    }
}

internal data class IncomingProjectInvitation(
    val invitationId: String, val projectId: String, val projectName: String,
    val ownerUserId: String, val inviterEmail: String?, val inviterName: String?,
    val role: String, val requiresApproval: Boolean, val sharesMeetings: Boolean,
) {
    val displayTitle: String get() = "$projectName · ${inviterName ?: inviterEmail ?: "Equipo"}"
    companion object {
        fun fromJson(json: JSONObject) = IncomingProjectInvitation(
            invitationId = json.optString("invitationId"), projectId = json.optString("projectId"),
            projectName = json.optString("projectName").ifBlank { "Proyecto compartido" },
            ownerUserId = json.optString("ownerUserId"), inviterEmail = json.optNullableString("inviterEmail"),
            inviterName = json.optNullableString("inviterName"), role = json.optString("role", "member"),
            requiresApproval = json.optBoolean("requiresApproval"), sharesMeetings = json.optBoolean("sharesMeetings"),
        )
    }
}

internal data class IncomingProjectMembership(
    val projectId: String, val projectName: String, val ownerUserId: String,
    val sharedBy: String?, val status: String, val role: String,
) {
    val displayTitle: String get() = "$projectName · ${sharedBy ?: "Equipo"}"
    companion object {
        fun fromJson(json: JSONObject) = IncomingProjectMembership(
            projectId = json.optString("projectId"), projectName = json.optString("projectName").ifBlank { "Proyecto compartido" },
            ownerUserId = json.optString("ownerUserId"), sharedBy = json.optNullableString("sharedByName") ?: json.optNullableString("sharedByEmail"),
            status = json.optString("status", "active"), role = json.optString("role", "member"),
        )
    }
}

internal data class IncomingSharedMeeting(val meetingId: String, val title: String, val startAt: String) {
    val displayTitle get() = title.ifBlank { "Reunión" }
    companion object {
        fun fromJson(json: JSONObject) = IncomingSharedMeeting(json.optString("meetingId"), json.optString("title"), json.optString("startAt"))
    }
}

internal data class IncomingSharedMeetingDetail(val meetingId: String, val title: String, val transcriptText: String, val summaryMd: String?) {
    companion object {
        fun fromJson(json: JSONObject) = IncomingSharedMeetingDetail(
            json.optString("meetingId"), json.optString("title"), json.optString("transcriptText"), json.optNullableString("summaryMd"),
        )
    }
}

internal enum class CalendarAudienceNature(val wire: String, val labelEs: String) {
    UNKNOWN("unknown", "Sin señal"),
    INTERNAL("internal", "Interna"),
    EXTERNAL("external", "Externa");

    companion object {
        fun fromWire(raw: String?): CalendarAudienceNature =
            entries.firstOrNull { it.wire.equals(raw?.trim(), ignoreCase = true) } ?: UNKNOWN
    }
}

internal enum class ContextArtifactKind(val wire: String, val badgeEs: String) {
    STAKEHOLDER_INTERVIEW("stakeholder_interview", "Entrevista"),
    TECHNICAL_DECISION("technical_decision", "Decisión"),
    TECHNICAL_EVIDENCE("technical_evidence", "Evidencia técnica · GitHub");

    companion object {
        fun fromWire(raw: String?): ContextArtifactKind? =
            entries.firstOrNull { it.wire.equals(raw?.trim(), ignoreCase = true) }
    }
}

internal data class SharedContextStatus(
    val sharedProjects: Boolean,
    val versionedSync: Boolean,
    val plannerReview: Boolean,
    val explicitPublication: Boolean,
    val mcpReadOnlyByDefault: Boolean,
) {
    companion object {
        fun fromJson(json: JSONObject): SharedContextStatus = SharedContextStatus(
            sharedProjects = json.optBoolean("sharedProjects", false),
            versionedSync = json.optBoolean("versionedSync", false),
            plannerReview = json.optBoolean("plannerReview", false),
            explicitPublication = json.optBoolean("explicitPublication", false),
            mcpReadOnlyByDefault = json.optBoolean("mcpReadOnlyByDefault", true),
        )
    }
}

internal data class SharedProjectInvitationRequest(
    val projectId: String,
    val targetEmail: String,
    val role: SharedProjectRole = SharedProjectRole.MEMBER,
    val historicalScope: HistoricalScope = HistoricalScope.FROM_JOIN,
    val historyCutoffAt: String? = null,
    val explicitItemIds: List<String> = emptyList(),
    val requiresApproval: Boolean = false,
    val ownerUserId: String? = null,
) {
    init {
        require(projectId.isNotBlank()) { "El proyecto es obligatorio." }
        require(role != SharedProjectRole.OWNER) { "Usa transferir propiedad para asignar otro propietario." }
        val email = targetEmail.trim().lowercase(Locale.ROOT)
        require(email.isNotEmpty() && email.contains("@")) { "Ingresa un correo válido." }
    }

    fun toJson(): JSONObject = JSONObject()
        .put("targetEmail", targetEmail.trim().lowercase(Locale.ROOT))
        .put("role", role.wire)
        .put("historicalScope", historicalScope.wire)
        .put("requiresApproval", requiresApproval)
        .apply {
            historyCutoffAt?.takeIf { it.isNotBlank() }?.let { put("historyCutoffAt", it) }
            if (explicitItemIds.isNotEmpty()) put("explicitItemIds", JSONArray(explicitItemIds))
            ownerUserId?.takeIf { it.isNotBlank() }?.let { put("ownerUserId", it) }
        }
}

internal data class SharedProjectInvitation(
    val invitationId: String,
    val token: String,
    val ownerUserId: String,
    val projectId: String,
    val targetEmail: String,
    val role: SharedProjectRole,
    val historicalScope: HistoricalScope,
    val historyCutoffAt: String?,
    val explicitItemIds: List<String>,
    val requiresApproval: Boolean,
    val expiresAt: Long,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("invitationId", invitationId)
        .put("token", token)
        .put("ownerUserId", ownerUserId)
        .put("projectId", projectId)
        .put("targetEmail", targetEmail)
        .put("role", role.wire)
        .put("historicalScope", historicalScope.wire)
        .put("historyCutoffAt", historyCutoffAt ?: JSONObject.NULL)
        .put("explicitItemIds", JSONArray(explicitItemIds))
        .put("requiresApproval", requiresApproval)
        .put("expiresAt", expiresAt)

    companion object {
        fun fromJson(json: JSONObject): SharedProjectInvitation = SharedProjectInvitation(
            invitationId = json.optString("invitationId"),
            token = json.optString("token"),
            ownerUserId = json.optString("ownerUserId"),
            projectId = json.optString("projectId"),
            targetEmail = json.optString("targetEmail"),
            role = SharedProjectRole.fromWire(json.optString("role")) ?: SharedProjectRole.GUEST,
            historicalScope = HistoricalScope.fromWire(json.optString("historicalScope")) ?: HistoricalScope.FROM_JOIN,
            historyCutoffAt = json.optNullableString("historyCutoffAt"),
            explicitItemIds = json.optStringList("explicitItemIds"),
            requiresApproval = json.optBoolean("requiresApproval", false),
            expiresAt = json.optLong("expiresAt", 0L),
        )
    }
}

internal data class SharedProjectMembership(
    val memberUserId: String,
    val memberEmail: String?,
    val role: SharedProjectRole,
    val status: String,
    val historicalScope: HistoricalScope,
    val historyCutoffAt: String?,
    val explicitItemIds: List<String>,
    val revision: Int,
    val updatedAt: String?,
    val revokedAt: String?,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("memberUserId", memberUserId)
        .apply { memberEmail?.let { put("memberEmail", it) } }
        .put("role", role.wire)
        .put("status", status)
        .put("historicalScope", historicalScope.wire)
        .put("historyCutoffAt", historyCutoffAt ?: JSONObject.NULL)
        .put("explicitItemIds", JSONArray(explicitItemIds))
        .put("revision", revision)
        .put("updatedAt", updatedAt ?: JSONObject.NULL)
        .put("revokedAt", revokedAt ?: JSONObject.NULL)

    companion object {
        fun fromJson(json: JSONObject): SharedProjectMembership = SharedProjectMembership(
            memberUserId = json.optString("memberUserId"),
            memberEmail = json.optNullableString("memberEmail"),
            role = SharedProjectRole.fromWire(json.optString("role")) ?: SharedProjectRole.GUEST,
            status = json.optString("status", "active"),
            historicalScope = HistoricalScope.fromWire(json.optString("historicalScope")) ?: HistoricalScope.FROM_JOIN,
            historyCutoffAt = json.optNullableString("historyCutoffAt"),
            explicitItemIds = json.optStringList("explicitItemIds"),
            revision = json.optInt("revision", 1),
            updatedAt = json.optNullableString("updatedAt"),
            revokedAt = json.optNullableString("revokedAt"),
        )
    }
}

internal data class SharedProjectMembershipsResponse(
    val projectId: String,
    val ownerUserId: String,
    val role: SharedProjectRole,
    val historicalScope: HistoricalScope,
    val memberships: List<SharedProjectMembership>,
    val pendingInvitationEmails: List<String> = emptyList(),
) {
    val canInvite: Boolean get() = role == SharedProjectRole.OWNER ||
        (role == SharedProjectRole.ADMIN && historicalScope == HistoricalScope.FULL_PROJECT)
    val canContribute: Boolean get() = role != SharedProjectRole.GUEST

    val activeAdminsCount: Int
        get() = memberships.count {
            it.status == "active" && (it.role == SharedProjectRole.OWNER || it.role == SharedProjectRole.ADMIN)
        }.coerceAtLeast(1)

    val otherActiveMembers: List<SharedProjectMembership>
        get() = memberships.filter { it.status == "active" && it.memberUserId != ownerUserId }

    fun isLastAdminWithOtherMembers(actorUserId: String): Boolean {
        val activeMembers = memberships.filter { it.status == "active" }
        if (activeMembers.size <= 1) return false
        val activeAdminIds = activeMembers
            .filter { it.role == SharedProjectRole.OWNER || it.role == SharedProjectRole.ADMIN }
            .map { it.memberUserId }
            .toSet() + ownerUserId
        return actorUserId in activeAdminIds && activeAdminIds.size <= 1
    }

    fun toJson(): JSONObject = JSONObject()
        .put("projectId", projectId)
        .put("ownerUserId", ownerUserId)
        .put("role", role.wire)
        .put("historicalScope", historicalScope.wire)
        .put("memberships", JSONArray(memberships.map { it.toJson() }))
        .put("pendingInvitationEmails", JSONArray(pendingInvitationEmails))

    companion object {
        fun fromJson(json: JSONObject): SharedProjectMembershipsResponse {
            val rows = json.optJSONArray("memberships")?.objects().orEmpty()
                .map(SharedProjectMembership::fromJson)
            return SharedProjectMembershipsResponse(
                projectId = json.optString("projectId"),
                ownerUserId = json.optString("ownerUserId"),
                role = SharedProjectRole.fromWire(json.optString("role")) ?: SharedProjectRole.GUEST,
                historicalScope = HistoricalScope.fromWire(json.optString("historicalScope")) ?: HistoricalScope.FROM_JOIN,
                memberships = rows,
                pendingInvitationEmails = json.optJSONArray("pendingInvitationEmails")?.toNonBlankStringList().orEmpty(),
            )
        }
    }
}

internal data class SharedProjectAutoShare(
    val projectId: String,
    val ownerUserId: String,
    val userId: String,
    val autoShareProjectMeetings: Boolean,
    val internalDomains: List<String>,
    val updatedAt: String?,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("projectId", projectId)
        .put("ownerUserId", ownerUserId)
        .put("userId", userId)
        .put("autoShareProjectMeetings", autoShareProjectMeetings)
        .put("internalDomains", JSONArray(internalDomains))
        .put("updatedAt", updatedAt ?: JSONObject.NULL)

    companion object {
        fun fromJson(json: JSONObject): SharedProjectAutoShare = SharedProjectAutoShare(
            projectId = json.optString("projectId"),
            ownerUserId = json.optString("ownerUserId"),
            userId = json.optString("userId"),
            autoShareProjectMeetings = json.optBoolean("autoShareProjectMeetings", false),
            internalDomains = json.optStringList("internalDomains"),
            updatedAt = json.optNullableString("updatedAt"),
        )
    }
}

internal data class CalendarSignal(
    val invitedEmails: List<String> = emptyList(),
    val confirmedAttendees: List<String> = emptyList(),
    val audienceNature: CalendarAudienceNature? = null,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("invitedEmails", JSONArray(invitedEmails.map { it.trim().lowercase(Locale.ROOT) }.filter { it.isNotEmpty() }))
        .put("confirmedAttendees", JSONArray(confirmedAttendees.map { it.trim().lowercase(Locale.ROOT) }.filter { it.isNotEmpty() }))
        .apply { audienceNature?.let { put("audienceNature", it.wire) } }
}

internal data class MeetingVisibilityState(
    val ownerUserId: String,
    val projectOwnerUserId: String,
    val projectId: String,
    val meetingId: String,
    val visibilityMode: MeetingVisibilityMode,
    val audienceNature: CalendarAudienceNature,
    val calendarInvitedEmails: List<String>,
    val confirmedAttendees: List<String>,
    val updatedAt: String?,
) {
    val isPrivateOverride: Boolean get() = visibilityMode == MeetingVisibilityMode.PRIVATE_OVERRIDE

    fun toJson(): JSONObject = JSONObject()
        .put("ownerUserId", ownerUserId)
        .put("projectOwnerUserId", projectOwnerUserId)
        .put("projectId", projectId)
        .put("meetingId", normalizeMeetingId(meetingId))
        .put("visibilityMode", visibilityMode.wire)
        .put("audienceNature", audienceNature.wire)
        .put("audienceNatureLabel", audienceNature.labelEs)
        .put("calendarInvitedEmails", JSONArray(calendarInvitedEmails))
        .put("confirmedAttendees", JSONArray(confirmedAttendees))
        .put("updatedAt", updatedAt ?: JSONObject.NULL)

    companion object {
        fun fromJson(json: JSONObject): MeetingVisibilityState = MeetingVisibilityState(
            ownerUserId = json.optString("ownerUserId"),
            projectOwnerUserId = json.optString("projectOwnerUserId"),
            projectId = json.optString("projectId"),
            meetingId = normalizeMeetingId(json.optString("meetingId")),
            visibilityMode = MeetingVisibilityMode.fromWire(json.optString("visibilityMode")),
            audienceNature = CalendarAudienceNature.fromWire(json.optString("audienceNature")),
            calendarInvitedEmails = json.optStringList("calendarInvitedEmails"),
            confirmedAttendees = json.optStringList("confirmedAttendees"),
            updatedAt = json.optNullableString("updatedAt"),
        )
    }
}

internal data class ContextItem(
    val id: String,
    val ownerUserId: String,
    val projectId: String,
    val artifactKind: ContextArtifactKind,
    val claimStatus: String,
    val title: String,
    val bodyMd: String,
    val supersedesItemId: String?,
    val addressesItemId: String?,
    val sourceType: String,
    val sourceId: String,
    val sourceRef: String,
    val repoFullName: String,
    val excerptQuote: String,
    val untrustedEvidence: Boolean,
    val authorUserId: String,
    val occurredAt: String?,
    val visibility: String,
    val revision: Int,
) {
    fun badgeLabel(): String = artifactKind.badgeEs

    fun toJson(): JSONObject = JSONObject()
        .put("id", id)
        .put("ownerUserId", ownerUserId)
        .put("projectId", projectId)
        .put("artifactKind", artifactKind.wire)
        .put("badgeLabel", badgeLabel())
        .put("claimStatus", claimStatus)
        .put("title", title)
        .put("bodyMd", bodyMd)
        .put("supersedesItemId", supersedesItemId ?: JSONObject.NULL)
        .put("addressesItemId", addressesItemId ?: JSONObject.NULL)
        .put("sourceType", sourceType)
        .put("sourceId", sourceId)
        .put("sourceRef", sourceRef)
        .put("repoFullName", repoFullName)
        .put("excerptQuote", excerptQuote)
        .put("untrustedEvidence", untrustedEvidence)
        .put("authorUserId", authorUserId)
        .put("occurredAt", occurredAt ?: JSONObject.NULL)
        .put("visibility", visibility)
        .put("revision", revision)

    companion object {
        fun fromJson(json: JSONObject): ContextItem? {
            val kind = ContextArtifactKind.fromWire(json.optString("artifactKind")) ?: return null
            return ContextItem(
                id = json.optString("id"),
                ownerUserId = json.optString("ownerUserId"),
                projectId = json.optString("projectId"),
                artifactKind = kind,
                claimStatus = json.optString("claimStatus"),
                title = json.optString("title"),
                bodyMd = json.optString("bodyMd"),
                supersedesItemId = json.optNullableString("supersedesItemId"),
                addressesItemId = json.optNullableString("addressesItemId"),
                sourceType = json.optString("sourceType"),
                sourceId = json.optString("sourceId"),
                sourceRef = json.optString("sourceRef"),
                repoFullName = json.optString("repoFullName"),
                excerptQuote = json.optString("excerptQuote"),
                untrustedEvidence = json.optBoolean("untrustedEvidence", false),
                authorUserId = json.optString("authorUserId"),
                occurredAt = json.optNullableString("occurredAt"),
                visibility = json.optString("visibility", "project_shared"),
                revision = json.optInt("revision", 1),
            )
        }
    }
}

internal data class SharedProjectBundle(
    val projectId: String,
    val projectName: String,
    val ownerUserId: String,
    val role: SharedProjectRole,
    val historicalScope: HistoricalScope,
    val publicationsCount: Int,
    val implementationVerified: Boolean,
    val technicalEvidence: List<ContextItem>,
    val technicalDecisions: List<ContextItem>,
    val stakeholderInterviews: List<ContextItem>,
    val contextMarkdown: String,
    val tasksMarkdown: String,
    val decisionsMarkdown: String,
    val projectMarkdown: String,
) {
    val allItems: List<ContextItem>
        get() = technicalEvidence + technicalDecisions + stakeholderInterviews

    fun toJson(): JSONObject = JSONObject()
        .put("projectId", projectId)
        .put("projectName", projectName)
        .put("ownerUserId", ownerUserId)
        .put("role", role.wire)
        .put("historicalScope", historicalScope.wire)
        .put("publicationsCount", publicationsCount)
        .put("implementationVerified", implementationVerified)
        .put("technical_evidence", JSONArray(technicalEvidence.map { it.toJson() }))
        .put("technical_decisions", JSONArray(technicalDecisions.map { it.toJson() }))
        .put("stakeholder_interviews", JSONArray(stakeholderInterviews.map { it.toJson() }))
        .put("contextMarkdown", contextMarkdown)
        .put("tasksMarkdown", tasksMarkdown)
        .put("decisionsMarkdown", decisionsMarkdown)
        .put("projectMarkdown", projectMarkdown)

    companion object {
        fun fromJson(json: JSONObject): SharedProjectBundle {
            val hierarchy = json.optJSONObject("epistemicHierarchy")
            val evidenceJson = json.optJSONArray("technical_evidence")
                ?: hierarchy?.optJSONArray("technical_evidence")
            val decisionsJson = json.optJSONArray("technical_decisions")
                ?: hierarchy?.optJSONArray("technical_decisions")
            val interviewsJson = json.optJSONArray("stakeholder_interviews")
                ?: hierarchy?.optJSONArray("stakeholder_interviews")
            return SharedProjectBundle(
                projectId = json.optString("projectId"),
                projectName = json.optString("projectName"),
                ownerUserId = json.optString("ownerUserId"),
                role = SharedProjectRole.fromWire(json.optString("role")) ?: SharedProjectRole.GUEST,
                historicalScope = HistoricalScope.fromWire(json.optString("historicalScope")) ?: HistoricalScope.FROM_JOIN,
                publicationsCount = json.optInt("publicationsCount", 0),
                implementationVerified = json.optBoolean("implementationVerified",
                    hierarchy?.optBoolean("implementationVerified", false) == true),
                technicalEvidence = evidenceJson?.objects().orEmpty().mapNotNull(ContextItem::fromJson),
                technicalDecisions = decisionsJson?.objects().orEmpty().mapNotNull(ContextItem::fromJson),
                stakeholderInterviews = interviewsJson?.objects().orEmpty().mapNotNull(ContextItem::fromJson),
                contextMarkdown = json.optString("contextMarkdown"),
                tasksMarkdown = json.optString("tasksMarkdown"),
                decisionsMarkdown = json.optString("decisionsMarkdown"),
                projectMarkdown = json.optString("projectMarkdown"),
            )
        }
    }
}

internal data class OutboxEvent(
    val id: String,
    val eventType: String,
    val payload: JSONObject,
    val revision: Int,
    val createdAt: String?,
) {
    val triggersCachePurge: Boolean
        get() = eventType == "membership_revoked" || payload.optBoolean("purgeCaches", false)

    val projectId: String?
        get() = payload.optNullableString("projectId") ?: payload.optNullableString("revokedProjectId")

    val revokedShareTokens: List<String>
        get() = payload.optStringList("revokedShareTokens")

    companion object {
        fun fromJson(json: JSONObject): OutboxEvent = OutboxEvent(
            id = json.optString("id"),
            eventType = json.optString("event_type").ifEmpty { json.optString("eventType") },
            payload = json.optJSONObject("payload") ?: runCatching {
                JSONObject(json.optString("payload_json", "{}"))
            }.getOrDefault(JSONObject()),
            revision = json.optInt("revision", 0),
            createdAt = json.optNullableString("created_at") ?: json.optNullableString("createdAt"),
        )
    }
}

internal data class OutboxPullResult(
    val scopeId: String,
    val ownerUserId: String,
    val historicalScope: HistoricalScope,
    val sinceRevision: Int,
    val latestRevision: Int,
    val events: List<OutboxEvent>,
    val cacheGrantVersion: String? = null,
) {
    companion object {
        fun fromJson(json: JSONObject): OutboxPullResult = OutboxPullResult(
            scopeId = json.optString("scopeId"),
            ownerUserId = json.optString("ownerUserId"),
            historicalScope = HistoricalScope.fromWire(json.optString("historicalScope")) ?: HistoricalScope.FROM_JOIN,
            sinceRevision = json.optInt("sinceRevision", 0),
            latestRevision = json.optInt("latestRevision", 0),
            events = json.optJSONArray("events")?.objects().orEmpty().map(OutboxEvent::fromJson),
            cacheGrantVersion = json.optNullableString("cacheGrantVersion"),
        )
    }
}

internal fun normalizeMeetingId(meetingId: String): String =
    meetingId.trim().lowercase(Locale.ROOT)

internal fun JSONArray.toNonBlankStringList(): List<String> =
    (0 until length()).mapNotNull { idx ->
        if (isNull(idx)) null else optString(idx).trim().takeIf { it.isNotEmpty() }
    }

private fun JSONObject.optStringList(key: String): List<String> =
    optJSONArray(key)?.toNonBlankStringList().orEmpty()

/**
 * The shared-project view the WebView renders. When neither the service nor the cache could supply the
 * memberships or the bundle, nothing is known about this project: say it is unavailable rather than fall
 * back to OWNER over the whole project, which would show owner-only controls to a member or a stranger.
 */
internal fun sharedProjectPayload(
    projectId: String,
    currentUserId: String,
    ownerUserId: String?,
    memberships: SharedProjectMembershipsResponse?,
    autoShare: SharedProjectAutoShare?,
    bundle: SharedProjectBundle?,
    items: List<ContextItem>,
): JSONObject {
    if (memberships == null && bundle == null) {
        return JSONObject().put("sharedProject", JSONObject()
            .put("projectId", projectId)
            .put("currentUserId", currentUserId)
            .put("unavailable", true))
    }
    val state = JSONObject()
        .put("projectId", projectId)
        .put("ownerUserId", memberships?.ownerUserId ?: bundle?.ownerUserId ?: ownerUserId ?: currentUserId)
        .put("currentUserId", currentUserId)
        .put("role", (memberships?.role ?: bundle?.role ?: SharedProjectRole.OWNER).wire)
        .put("historicalScope", (memberships?.historicalScope ?: bundle?.historicalScope ?: HistoricalScope.FULL_PROJECT).wire)
        .put("isLastAdmin", memberships?.isLastAdminWithOtherMembers(currentUserId) == true)
        .put("memberships", JSONArray(memberships?.memberships.orEmpty().map { it.toJson() }))
        .put("autoShare", autoShare?.toJson() ?: JSONObject().put("projectId", projectId).put("autoShareProjectMeetings", false))
        .put("items", JSONArray(items.map { it.toJson() }))
        .put("publicationsCount", bundle?.publicationsCount ?: 0)
        .put("implementationVerified", bundle?.implementationVerified == true)
    return JSONObject().put("sharedProject", state)
}
