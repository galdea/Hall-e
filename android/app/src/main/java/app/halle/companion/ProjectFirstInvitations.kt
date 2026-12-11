package app.halle.companion

import org.json.JSONObject
import java.util.Locale
import java.util.UUID

/** Explicit first-save action. Never flushes other pending projects or retries in the background. */
internal class ProjectFirstInvitations(
    private val registry: AccountProjectRegistry,
    private val ownerId: String,
    private val request: (String, String, JSONObject?, ByteArray?) -> JSONObject,
    private val pending: () -> Set<String>,
    private val complete: (String) -> Unit,
    private val revision: () -> Int,
    private val acknowledgeRevision: (Int) -> Unit,
    private val uncertain: () -> Set<String>,
    private val markUncertain: (String) -> Unit,
) {
    companion object { private val lock = Any() }
    fun run(id: UUID, name: String) = synchronized(lock) {
        val key = id.toString()
        val capabilities = request("/auth/session", "GET", null, null).optJSONObject("features")
        check(capabilities?.optBoolean("sharedProjects") == true &&
            capabilities.optBoolean("projectSync") && capabilities.optBoolean("idempotentInvitations")) {
            "El servicio aún no permite reintentar estas invitaciones de forma segura."
        }
        registry.confirmDistinctCreate(id, name, request)
        var expectedRevision = revision()
        fun verifyProject() {
            val rows = request("/projects", "GET", null, null).getJSONArray("projects").objects()
            val row = rows.singleOrNull { it.optString("id") == key }
            check(row != null && !row.optBoolean("deleted") && !row.optBoolean("archived") &&
                row.optInt("revision") > 0 && AccountProjectRegistry.nameKey(row.optString("name")) == AccountProjectRegistry.nameKey(name)) {
                "El proyecto cambió o ya no está disponible. Revisa las invitaciones pendientes."
            }
            val currentRevision = row.getInt("revision")
            if (expectedRevision == 0) {
                acknowledgeRevision(currentRevision)
                expectedRevision = currentRevision
            } else check(currentRevision == expectedRevision) {
                "El proyecto cambió. Revisa las invitaciones pendientes."
            }
        }
        for (email in pending().map { it.trim().lowercase(Locale.ROOT) }.sorted()) {
            // Membership responses do not expose the immutable grant identity, so even a
            // matching role and scope cannot prove an earlier uncertain POST is this grant.
            if (email in uncertain()) continue
            verifyProject()
            val memberships = request("/context/projects/$key/memberships", "GET", null, null)
            check(memberships.optString("ownerUserId") == ownerId && memberships.optString("role") == "owner") {
                "Ya no puedes invitar a este proyecto."
            }
            val existing = memberships.getJSONArray("memberships").objects().firstOrNull {
                it.optString("memberEmail").equals(email, true) && it.optString("status") in setOf("active", "pending_approval")
            }
            if (existing != null) {
                // The returned membership has no immutable grant identity. Let the owner review it.
                markUncertain(email)
                continue
            } else {
                val body = SharedProjectInvitationRequest(key, email, SharedProjectRole.MEMBER, HistoricalScope.FROM_JOIN).toJson()
                markUncertain(email) // durable before any network write
                val confirmed = try {
                    val reply = request("/context/projects/$key/invitations", "POST", body, null)
                    reply.optBoolean("ok") && reply.optString("projectId") == key &&
                        reply.optString("ownerUserId") == ownerId && reply.optString("targetEmail").equals(email, true) &&
                        reply.optString("role") == "member" && reply.optString("historicalScope") == "from_join" &&
                        reply.optString("invitationId").isNotBlank() && reply.optString("token").isNotBlank() &&
                        reply.optLong("expiresAt") > System.currentTimeMillis() && !reply.optBoolean("requiresApproval")
                } catch (_: Exception) { false }
                if (!confirmed) continue
            }
            complete(email)
        }
    }
}
