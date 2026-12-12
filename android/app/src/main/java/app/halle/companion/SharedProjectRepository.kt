package app.halle.companion

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.util.Locale

/** Keep offline access available after transient failures, but honor a live denial of access. */
internal fun <T> sharedProjectCachedFallback(error: Throwable, cached: () -> T): T {
    if (error is SharedProjectAccessChanged) throw error
    if (error is AccountHttpError && (error.status == 401 || error.status == 404 ||
            error.status == 403 && (error.purgeCaches || error.reason in setOf(
                "membership_revoked", "not_a_member", "membership_pending_approval", "shared_projects_disabled",
            )))) throw error
    return cached()
}

/** A shared-project operation must stay in the account and login that launched its screen. */
internal fun boundSharedProjectRepository(
    context: Context,
    sessions: AccountSessions,
    session: AccountSession,
    stamp: String?,
    request: (String, String, JSONObject?, ByteArray?) -> JSONObject = { path, method, body, bytes ->
        AccountTransport.request(session.origin, path, method, session.token, body, bytes)
    },
): SharedProjectRepository {
    fun requireCurrent() {
        if (stamp == null || sessions.activeStamp() != stamp || sessions.current() != session || sessions.activeStamp() != stamp) {
            throw java.io.IOException("Session changed")
        }
    }
    val calendar = AccountCalendar(context, session)
    val localStore = LocalStore(context, session.scope)
    return SharedProjectRepository(calendar, localStore) { path, method, body, bytes ->
        requireCurrent()
        try {
            request(path, method, body, bytes).also { requireCurrent() }
        } catch (error: Exception) {
            requireCurrent()
            throw error
        }
    }
}

/**
 * HTTP repository for `/account/v1/context/...` Phase 2–4 routes:
 * invitations, memberships, ownership transfer/offboarding, auto-share, per-meeting
 * visibility & calendar audience signal, epistemic context items, bundles, GitHub
 * evidence sharing, and versioned sync outbox.
 *
 * Intercepts `membership_revoked` / `purgeCaches: true` (both HTTP 403 errors and outbox events)
 * and immediately triggers [SharedProjectCachePurger].
 */
internal class SharedProjectRepository(
    private val calendar: AccountCalendar,
    private val localStore: LocalStore? = null,
    private val request: (String, String, JSONObject?, ByteArray?) -> JSONObject = { path, method, body, bytes ->
        AccountTransport.request(calendar.session.origin, path, method, calendar.session.token, body, bytes)
    },
) {
    constructor(context: Context, session: AccountSession) : this(
        calendar = AccountCalendar(context, session),
        localStore = LocalStore(context, session.scope),
    )

    fun isEnabled(localPreview: Boolean = localStore?.localSharedProjectsPreview == true): Boolean =
        calendar.features().isSharedProjectsActive(localPreview)

    fun status(): SharedContextStatus =
        SharedContextStatus.fromJson(execute(null) { request("/context/status", "GET", null, null) })

    fun projectInbox(): JSONObject = execute(null) { request("/context/project-inbox", "GET", null, null) }

    /** Pending invitations are addressed to the signed-in user's verified email addresses. */
    fun pendingInvitations(): List<IncomingProjectInvitation> {
        val rows = mutableListOf<IncomingProjectInvitation>()
        var cursor: String? = null
        val seenCursors = mutableSetOf<String>()
        do {
            val currentCursor = cursor?.trim()?.takeIf(String::isNotEmpty)
            val suffix = currentCursor?.let { "?cursor=${encodeQuery(it)}" } ?: ""
            val page = execute(null) { request("/context/invitations/pending$suffix", "GET", null, null) }
            page.optJSONArray("invitations")?.objects()?.mapTo(rows, IncomingProjectInvitation::fromJson)
            cursor = page.optNullableString("nextCursor")?.trim()?.takeIf(String::isNotEmpty)
            cursor?.let { next -> require(seenCursors.add(next)) { "No se pudieron cargar todas las invitaciones. Vuelve a intentarlo." } }
            require(rows.size <= 500) { "Hay demasiadas invitaciones pendientes para mostrar." }
        } while (!cursor.isNullOrBlank())
        return rows
    }

    /** Accept a specific inbox invitation after the user chooses it in the confirmation dialog. */
    fun acceptPendingInvitation(invitationId: String): JSONObject {
        val id = invitationId.trim()
        require(id.isNotEmpty()) { "Selecciona una invitación válida." }
        return execute(null) {
            request("/context/invitations/accept", "POST", JSONObject().put("invitationId", id), null)
        }
    }

    fun membershipsOfMine(): List<IncomingProjectMembership> {
        val reply = execute(null) { request("/context/memberships/mine", "GET", null, null) }
        return reply.optJSONArray("memberships")?.objects()?.map(IncomingProjectMembership::fromJson).orEmpty()
    }

    fun sharedMeetings(projectId: String, ownerUserId: String): List<IncomingSharedMeeting> {
        val path = "/context/projects/${encodeSegment(projectId)}/meetings/shared?ownerUserId=${encodeQuery(ownerUserId)}"
        val reply = execute(projectId) { request(path, "GET", null, null) }
        return reply.optJSONArray("meetings")?.objects()?.map(IncomingSharedMeeting::fromJson).orEmpty()
    }

    fun sharedMeeting(projectId: String, ownerUserId: String, meetingId: String): IncomingSharedMeetingDetail {
        val path = "/context/projects/${encodeSegment(projectId)}/meetings/shared/${encodeSegment(meetingId)}?ownerUserId=${encodeQuery(ownerUserId)}"
        val reply = execute(projectId) { request(path, "GET", null, null) }
        return IncomingSharedMeetingDetail.fromJson(reply.getJSONObject("meeting"))
    }

    fun createInvitation(invitation: SharedProjectInvitationRequest): SharedProjectInvitation {
        val path = "/context/projects/${encodeSegment(invitation.projectId)}/invitations"
        val reply = execute(invitation.projectId) { request(path, "POST", invitation.toJson(), null) }
        return SharedProjectInvitation.fromJson(reply)
    }

    fun acceptInvitation(token: String): JSONObject {
        val clean = token.trim()
        require(clean.isNotEmpty()) { "Ingresa el código o enlace de invitación." }
        return execute(null) {
            request("/context/invitations/accept", "POST", JSONObject().put("token", clean), null)
        }
    }

    fun listMemberships(projectId: String, ownerUserId: String? = null): SharedProjectMembershipsResponse {
        val path = "/context/projects/${encodeSegment(projectId)}/memberships" + ownerQuery(ownerUserId)
        val generation = SharedProjectCachePurger.generation(calendar.session.scope, projectId)
        val reply = execute(projectId) { request(path, "GET", null, null) }
        val parsed = SharedProjectMembershipsResponse.fromJson(reply)
        cacheProjectJson("shared-memberships-", projectId, parsed.toJson(), generation)
        return parsed
    }

    fun cachedMemberships(projectId: String): SharedProjectMembershipsResponse? =
        readCachedProjectJson("shared-memberships-", projectId)?.let(SharedProjectMembershipsResponse::fromJson)

    fun approveMembership(projectId: String, memberUserId: String, ownerUserId: String? = null): JSONObject {
        val path = "/context/projects/${encodeSegment(projectId)}/memberships/${encodeSegment(memberUserId)}/approve"
        val body = JSONObject().apply { ownerUserId?.takeIf { it.isNotBlank() }?.let { put("ownerUserId", it) } }
        return execute(projectId) { request(path, "POST", body, null) }
    }

    fun updateMembership(
        projectId: String,
        memberUserId: String,
        role: SharedProjectRole? = null,
        historicalScope: HistoricalScope? = null,
        historyCutoffAt: String? = null,
        explicitItemIds: List<String>? = null,
        ownerUserId: String? = null,
    ): JSONObject {
        if (role != null) require(role != SharedProjectRole.OWNER) { "Usa transferir propiedad para cambiar el propietario." }
        val path = "/context/projects/${encodeSegment(projectId)}/memberships/${encodeSegment(memberUserId)}"
        val body = JSONObject().apply {
            ownerUserId?.takeIf { it.isNotBlank() }?.let { put("ownerUserId", it) }
            role?.let { put("role", it.wire) }
            historicalScope?.let { put("historicalScope", it.wire) }
            historyCutoffAt?.let { put("historyCutoffAt", it) }
            explicitItemIds?.let { put("explicitItemIds", JSONArray(it)) }
        }
        return execute(projectId) { request(path, "PATCH", body, null) }
    }

    fun revokeMembership(projectId: String, memberUserId: String, ownerUserId: String? = null): JSONObject {
        val path = "/context/projects/${encodeSegment(projectId)}/memberships/${encodeSegment(memberUserId)}" + ownerQuery(ownerUserId)
        val reply = execute(projectId) { request(path, "DELETE", null, null) }
        if (memberUserId == calendar.session.userId) {
            val tokens = reply.optJSONArray("revokedShareTokens")?.toNonBlankStringList().orEmpty()
            SharedProjectCachePurger.purge(calendar, localStore, projectId, revokedShareTokens = tokens)
        }
        return reply
    }

    fun transferOwnership(
        projectId: String,
        newOwnerUserId: String,
        previousOwnerRole: SharedProjectRole = SharedProjectRole.ADMIN,
        ownerUserId: String? = null,
    ): JSONObject {
        require(newOwnerUserId.isNotBlank()) { "Selecciona el nuevo propietario." }
        require(previousOwnerRole == SharedProjectRole.ADMIN || previousOwnerRole == SharedProjectRole.MEMBER) {
            "El rol anterior debe ser admin o miembro."
        }
        val path = "/context/projects/${encodeSegment(projectId)}/transfer-ownership"
        val body = JSONObject()
            .put("newOwnerUserId", newOwnerUserId.trim())
            .put("previousOwnerRole", previousOwnerRole.wire)
            .apply { ownerUserId?.takeIf { it.isNotBlank() }?.let { put("ownerUserId", it) } }
        return execute(projectId) { request(path, "POST", body, null) }
    }

    fun leaveProject(projectId: String, ownerUserId: String? = null): JSONObject {
        val path = "/context/projects/${encodeSegment(projectId)}/leave"
        val body = JSONObject().apply { ownerUserId?.takeIf { it.isNotBlank() }?.let { put("ownerUserId", it) } }
        val reply = execute(projectId) { request(path, "POST", body, null) }
        if (reply.optBoolean("purgeCaches", false) || reply.optString("status") == "revoked") {
            val tokens = reply.optJSONArray("revokedShareTokens")?.toNonBlankStringList().orEmpty()
            SharedProjectCachePurger.purge(calendar, localStore, projectId, revokedShareTokens = tokens)
        }
        return reply
    }

    fun offboardMember(projectId: String, memberUserId: String, ownerUserId: String? = null): JSONObject {
        val path = "/context/projects/${encodeSegment(projectId)}/offboard"
        val body = JSONObject()
            .put("memberUserId", memberUserId.trim())
            .apply { ownerUserId?.takeIf { it.isNotBlank() }?.let { put("ownerUserId", it) } }
        val reply = execute(projectId) { request(path, "POST", body, null) }
        if (memberUserId == calendar.session.userId || reply.optBoolean("purgeCaches", false)) {
            val tokens = reply.optJSONArray("revokedShareTokens")?.toNonBlankStringList().orEmpty()
            if (memberUserId == calendar.session.userId) {
                SharedProjectCachePurger.purge(calendar, localStore, projectId, revokedShareTokens = tokens)
            }
        }
        return reply
    }

    fun getAutoShare(projectId: String, ownerUserId: String? = null): SharedProjectAutoShare {
        val path = "/context/projects/${encodeSegment(projectId)}/auto-share" + ownerQuery(ownerUserId)
        val generation = SharedProjectCachePurger.generation(calendar.session.scope, projectId)
        val reply = execute(projectId) { request(path, "GET", null, null) }
        val parsed = SharedProjectAutoShare.fromJson(reply)
        cacheProjectJson("shared-autoshare-", projectId, parsed.toJson(), generation)
        return parsed
    }

    fun cachedAutoShare(projectId: String): SharedProjectAutoShare? =
        readCachedProjectJson("shared-autoshare-", projectId)?.let(SharedProjectAutoShare::fromJson)

    fun setAutoShare(
        projectId: String,
        autoShareProjectMeetings: Boolean,
        internalDomains: List<String>? = null,
        ownerUserId: String? = null,
    ): SharedProjectAutoShare {
        val path = "/context/projects/${encodeSegment(projectId)}/auto-share"
        val body = JSONObject()
            .put("autoShareProjectMeetings", autoShareProjectMeetings)
            .apply {
                ownerUserId?.takeIf { it.isNotBlank() }?.let { put("ownerUserId", it) }
                internalDomains?.let { domains ->
                    put("internalDomains", JSONArray(domains.map { it.trim().lowercase(Locale.ROOT) }.filter { it.isNotEmpty() }))
                }
            }
        val generation = SharedProjectCachePurger.generation(calendar.session.scope, projectId)
        val reply = execute(projectId) { request(path, "PUT", body, null) }
        val parsed = SharedProjectAutoShare.fromJson(reply)
        cacheProjectJson("shared-autoshare-", projectId, parsed.toJson(), generation)
        return parsed
    }

    fun getMeetingVisibility(
        projectId: String,
        meetingId: String,
        ownerUserId: String? = null,
    ): MeetingVisibilityState {
        val cleanMeetingId = normalizeMeetingId(meetingId)
        require(cleanMeetingId.isNotEmpty()) { "meeting_id_required" }
        val path = "/context/projects/${encodeSegment(projectId)}/meetings/${encodeSegment(cleanMeetingId)}/visibility" + ownerQuery(ownerUserId)
        val generation = SharedProjectCachePurger.generation(calendar.session.scope, projectId)
        val reply = execute(projectId) { request(path, "GET", null, null) }
        val parsed = MeetingVisibilityState.fromJson(reply)
        cacheMeetingVisibility(projectId, cleanMeetingId, parsed, generation)
        return parsed
    }

    fun cachedMeetingVisibility(projectId: String, meetingId: String): MeetingVisibilityState? {
        val cleanMeetingId = normalizeMeetingId(meetingId)
        val raw = calendar.calendarStorage.getString("shared-visibility-${projectId.trim()}-$cleanMeetingId")
            ?: localStore?.cachedMeetingVisibility(projectId, cleanMeetingId)
            ?: return null
        return runCatching { MeetingVisibilityState.fromJson(JSONObject(raw)) }.getOrNull()
    }

    fun setMeetingVisibility(
        projectId: String,
        meetingId: String,
        visibilityMode: MeetingVisibilityMode? = null,
        calendarSignal: CalendarSignal? = null,
        ownerUserId: String? = null,
    ): MeetingVisibilityState {
        val cleanMeetingId = normalizeMeetingId(meetingId)
        require(cleanMeetingId.isNotEmpty()) { "meeting_id_required" }
        val path = "/context/projects/${encodeSegment(projectId)}/meetings/${encodeSegment(cleanMeetingId)}/visibility"
        val body = JSONObject().apply {
            ownerUserId?.takeIf { it.isNotBlank() }?.let { put("ownerUserId", it) }
            visibilityMode?.let { put("visibilityMode", it.wire) }
            calendarSignal?.let { put("calendarSignal", it.toJson()) }
        }
        val generation = SharedProjectCachePurger.generation(calendar.session.scope, projectId)
        val reply = execute(projectId) { request(path, "PUT", body, null) }
        val parsed = MeetingVisibilityState.fromJson(reply)
        cacheMeetingVisibility(projectId, cleanMeetingId, parsed, generation)
        return parsed
    }

    fun listContextItems(
        projectId: String,
        artifactKind: ContextArtifactKind? = null,
        includeOwnDrafts: Boolean = false,
        ownerUserId: String? = null,
    ): List<ContextItem> {
        val query = buildList {
            ownerUserId?.takeIf { it.isNotBlank() }?.let { add("ownerUserId=${encodeQuery(it)}") }
            artifactKind?.let { add("artifactKind=${encodeQuery(it.wire)}") }
            if (includeOwnDrafts) add("includeOwnDrafts=true")
        }.joinToString("&").let { if (it.isEmpty()) "" else "?$it" }
        val path = "/context/projects/${encodeSegment(projectId)}/context-items$query"
        val generation = SharedProjectCachePurger.generation(calendar.session.scope, projectId)
        val reply = execute(projectId) { request(path, "GET", null, null) }
        cacheProjectJson("shared-context-", projectId, reply, generation)
        return reply.optJSONArray("items")?.objects().orEmpty().mapNotNull(ContextItem::fromJson)
    }

    fun createContextItem(
        projectId: String,
        artifactKind: ContextArtifactKind,
        title: String,
        sourceType: String,
        sourceId: String,
        excerptQuote: String,
        bodyMd: String = "",
        claimStatus: String? = null,
        sourceRef: String = "",
        repoFullName: String = "",
        visibility: String = "project_shared",
        supersedesItemId: String? = null,
        addressesItemId: String? = null,
        untrustedEvidence: Boolean = false,
        ownerUserId: String? = null,
    ): ContextItem {
        val cleanTitle = title.trim()
        val cleanQuote = excerptQuote.trim()
        require(cleanTitle.isNotEmpty()) { "El título es obligatorio." }
        require(cleanQuote.isNotEmpty()) { "La cita de respaldo es obligatoria." }
        if (artifactKind == ContextArtifactKind.STAKEHOLDER_INTERVIEW &&
            claimStatus?.trim() in setOf("accepted", "pr_open", "implemented_verified")
        ) {
            throw IllegalArgumentException("Una entrevista no puede marcarse como decisión cerrada o verificada.")
        }
        val path = "/context/projects/${encodeSegment(projectId)}/context-items"
        val body = JSONObject()
            .put("artifactKind", artifactKind.wire)
            .put("title", cleanTitle)
            .put("bodyMd", bodyMd)
            .put("sourceType", sourceType.trim())
            .put("sourceId", sourceId.trim())
            .put("sourceRef", sourceRef.trim())
            .put("repoFullName", repoFullName.trim())
            .put("excerptQuote", cleanQuote)
            .put("untrustedEvidence", untrustedEvidence)
            .put("visibility", visibility)
            .apply {
                ownerUserId?.takeIf { it.isNotBlank() }?.let { put("ownerUserId", it) }
                claimStatus?.takeIf { it.isNotBlank() }?.let { put("claimStatus", it) }
                supersedesItemId?.takeIf { it.isNotBlank() }?.let { put("supersedesItemId", it) }
                addressesItemId?.takeIf { it.isNotBlank() }?.let { put("addressesItemId", it) }
            }
        val reply = execute(projectId) { request(path, "POST", body, null) }
        return requireNotNull(reply.optJSONObject("item")?.let(ContextItem::fromJson)) {
            "La respuesta del servidor no incluyó el elemento de contexto."
        }
    }

    fun getBundle(projectId: String, ownerUserId: String? = null): SharedProjectBundle {
        val path = "/context/projects/${encodeSegment(projectId)}/bundle" + ownerQuery(ownerUserId)
        val generation = SharedProjectCachePurger.generation(calendar.session.scope, projectId)
        val reply = execute(projectId) { request(path, "GET", null, null) }
        val bundle = SharedProjectBundle.fromJson(reply)
        cacheProjectJson("shared-bundle-", projectId, bundle.toJson(), generation)
        return bundle
    }

    fun cachedBundle(projectId: String): SharedProjectBundle? =
        readCachedProjectJson("shared-bundle-", projectId)?.let(SharedProjectBundle::fromJson)

    fun shareGitHubEvidence(
        projectId: String,
        bindingId: String,
        title: String? = null,
        bodyMd: String? = null,
        sourceRef: String? = null,
        excerptQuote: String? = null,
        evidenceId: String? = null,
        claimStatus: String = "implemented_verified",
        ownerUserId: String? = null,
    ): JSONObject {
        val path = "/context/projects/${encodeSegment(projectId)}/adapters/github/bindings/${encodeSegment(bindingId)}/share-evidence"
        val body = JSONObject()
            .put("claimStatus", claimStatus)
            .apply {
                ownerUserId?.takeIf { it.isNotBlank() }?.let { put("ownerUserId", it) }
                evidenceId?.takeIf { it.isNotBlank() }?.let { put("evidenceId", it) }
                sourceRef?.takeIf { it.isNotBlank() }?.let { put("sourceRef", it) }
                title?.takeIf { it.isNotBlank() }?.let { put("title", it) }
                bodyMd?.let { put("bodyMd", it) }
                excerptQuote?.takeIf { it.isNotBlank() }?.let { put("excerptQuote", it) }
            }
        return execute(projectId) { request(path, "POST", body, null) }
    }

    fun pullOutbox(scopeId: String, sinceRevision: Int = 0, ownerUserId: String? = null): OutboxPullResult {
        val query = buildList {
            add("since=${sinceRevision.coerceAtLeast(0)}")
            ownerUserId?.takeIf { it.isNotBlank() }?.let { add("ownerUserId=${encodeQuery(it)}") }
        }.joinToString("&")
        val path = "/context/sync/${encodeSegment(scopeId)}/outbox?$query"
        val reply = execute(scopeId) { request(path, "GET", null, null) }
        val result = OutboxPullResult.fromJson(reply)
        SharedProjectCachePurger.purgeFromOutboxEvents(calendar, localStore, scopeId, result.events)
        return result
    }

    /** Reauthorize each account-scoped shared cache; transient failures leave it queued for retry. */
    fun reconcileCachedProjects(enabled: Boolean = true, onDeferred: (Exception) -> Unit = { throw it }) {
        if (!enabled) return
        val storage = calendar.calendarStorage
        val candidates = linkedMapOf<String, String>()
        // Old project snapshots can be adopted only when the embedded project and owner agree with the key.
        for (prefix in listOf("shared-reconcile-", "shared-memberships-", "shared-autoshare-", "shared-bundle-", "shared-context-")) {
            for (key in storage.keys(prefix)) {
                val value = storage.getString(key)?.let { runCatching { JSONObject(it) }.getOrNull() } ?: continue
                val project = value.optString("projectId").trim()
                val owner = value.optString("projectOwnerUserId").ifBlank { value.optString("ownerUserId") }.trim()
                if (project.isEmpty() || !key.removePrefix(prefix).equals(project, ignoreCase = true) || owner.isEmpty() || owner == calendar.session.userId) continue
                candidates.putIfAbsent(project.lowercase(Locale.ROOT), owner)
            }
        }
        for (key in storage.keys("shared-visibility-")) {
            val value = storage.getString(key)?.let { runCatching { JSONObject(it) }.getOrNull() } ?: continue
            val project = value.optString("projectId").trim()
            val owner = value.optString("projectOwnerUserId").trim()
            if (project.isNotEmpty() && key.removePrefix("shared-visibility-").startsWith("$project-", ignoreCase = true) &&
                owner.isNotEmpty() && owner != calendar.session.userId) candidates.putIfAbsent(project.lowercase(Locale.ROOT), owner)
        }
        for ((project, owner) in candidates) {
            try {
                refreshCacheGrant(project, owner)
            } catch (_: SharedProjectAccessChanged) {
                continue
            } catch (error: AccountHttpError) {
                if (error.status == 401) throw error
                val retired = error.status == 403 && (error.purgeCaches || error.reason == "membership_revoked") &&
                    (error.projectId.isNullOrBlank() || error.projectId.equals(project, ignoreCase = true))
                if (!retired) onDeferred(error)
            } catch (error: Exception) {
                onDeferred(error)
            }
        }
    }

    /** Before using a teammate's cached bundle, adopt the grant that currently protects it. */
    fun refreshCacheGrant(project: String, owner: String) {
        if (owner == calendar.session.userId) return
        val generation = SharedProjectCachePurger.generation(calendar.session.scope, project)
        val response = pullOutbox(project, ownerUserId = owner)
        check(response.scopeId.equals(project, ignoreCase = true) && response.ownerUserId == owner) {
            "No se pudo verificar el acceso al proyecto."
        }
        val version = response.cacheGrantVersion
        SharedProjectCachePurger.writeIfCurrent(calendar.session.scope, project, generation) {
            // Older Workers can authorize a read, but cannot attest that an older cached snapshot still fits.
            if (version == null || readCachedProjectJson("shared-reconcile-", project)?.optNullableString("cacheGrantVersion") != version) {
                SharedProjectCachePurger.purge(calendar, localStore, project)
                if (version != null) {
                    val marker = JSONObject().put("projectId", project).put("ownerUserId", owner).put("cacheGrantVersion", version)
                    check(calendar.calendarStorage.commit(mapOf(reconciliationKey(project) to marker.toString()))) { "Phone storage is unavailable." }
                }
            }
        }
    }

    private fun <T> execute(projectId: String?, block: () -> T): T {
        return try {
            block()
        } catch (error: AccountHttpError) {
            SharedProjectCachePurger.purgeOnRevocationError(calendar, localStore, error, projectId)
            throw error
        }
    }

    private fun cacheProjectJson(prefix: String, projectId: String, value: JSONObject, generation: Long) =
        SharedProjectCachePurger.writeIfCurrent(calendar.session.scope, projectId, generation) {
            val key = "$prefix${projectId.trim()}"
            val edits = mutableMapOf(key to value.toString())
            val namedProject = value.optString("projectId").trim()
            val owner = value.optString("projectOwnerUserId").ifBlank { value.optString("ownerUserId") }.trim()
            if (namedProject.equals(projectId.trim(), ignoreCase = true) && owner.isNotEmpty() && owner != calendar.session.userId) {
                val key = reconciliationKey(projectId)
                edits[key] = reconciliationMarker(projectId, owner)
            }
            check(calendar.calendarStorage.commit(edits)) { "Phone storage is unavailable." }
            if (prefix == "shared-bundle-") localStore?.cacheSharedProjectMeta(projectId, value.toString())
    }

    private fun readCachedProjectJson(prefix: String, projectId: String): JSONObject? {
        val raw = calendar.calendarStorage.getString("$prefix${projectId.trim()}") ?: return null
        return runCatching { JSONObject(raw) }.getOrNull()
    }

    private fun cacheMeetingVisibility(projectId: String, cleanMeetingId: String, state: MeetingVisibilityState, generation: Long) =
        SharedProjectCachePurger.writeIfCurrent(calendar.session.scope, projectId, generation) {
            val json = state.toJson().toString()
            val edits = mutableMapOf("shared-visibility-${projectId.trim()}-$cleanMeetingId" to json)
            val owner = state.projectOwnerUserId.trim()
            if (state.projectId.equals(projectId.trim(), ignoreCase = true) && owner.isNotEmpty() && owner != calendar.session.userId) {
                val key = reconciliationKey(projectId)
                edits[key] = reconciliationMarker(projectId, owner)
            }
            check(calendar.calendarStorage.commit(edits)) { "Phone storage is unavailable." }
            localStore?.cacheMeetingVisibility(projectId, cleanMeetingId, json)
    }

    private fun reconciliationKey(projectId: String): String =
        "shared-reconcile-${projectId.trim().lowercase(Locale.ROOT)}"

    private fun reconciliationMarker(projectId: String, owner: String): String {
        val normalized = projectId.trim().lowercase(Locale.ROOT)
        val marker = readCachedProjectJson("shared-reconcile-", normalized)
            ?.takeIf { it.optString("ownerUserId") == owner } ?: JSONObject()
        return marker.put("projectId", normalized).put("ownerUserId", owner).toString()
    }

    private fun ownerQuery(ownerUserId: String?): String =
        ownerUserId?.trim()?.takeIf { it.isNotEmpty() }?.let { "?ownerUserId=${encodeQuery(it)}" } ?: ""

    private fun encodeSegment(segment: String): String {
        val clean = segment.trim()
        require(clean.isNotEmpty() && !clean.contains('/') && !clean.contains("..")) { "Identificador inválido." }
        return URLEncoder.encode(clean, "UTF-8").replace("+", "%20")
    }

    private fun encodeQuery(value: String): String = URLEncoder.encode(value.trim(), "UTF-8")
}
