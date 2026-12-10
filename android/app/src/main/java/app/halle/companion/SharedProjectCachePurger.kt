package app.halle.companion

import android.content.Context
import java.util.concurrent.CopyOnWriteArraySet

internal data class SharedProjectCalendarPurge(
    val purgedMeetingIds: Set<String>,
    val purgedTranscriptIds: Set<String>,
    val purgedCalendarCacheKeys: Int,
    val removedRegistryProject: Boolean,
)

internal data class SharedProjectPurgeReport(
    val projectId: String,
    val purgedMeetingIds: Set<String>,
    val purgedTranscriptIds: Set<String>,
    val purgedShareLinks: Int,
    val purgedCalendarCacheKeys: Int,
    val purgedLocalStoreKeys: Int,
    val removedRegistryProject: Boolean,
)

/**
 * Phase 3 cache purger invoked whenever `membership_revoked` or `purgeCaches: true` is received
 * (via HTTP 403 responses or outbox sync events).
 *
 * Purges third-party cached meetings/transcripts, shared project metadata, and revoked `/s/<token>`
 * share links across [AccountCalendar], [AccountShareLinks], [LocalStore], and notifies
 * [OrbitaAccountProjects] listeners — while preserving own local recordings in [MobileMeetingStore]
 * completely intact.
 */
internal class SharedProjectAccessChanged : java.io.IOException("Shared project access changed")

internal object SharedProjectCachePurger {
    fun interface Listener {
        fun onSharedProjectPurged(scope: String, report: SharedProjectPurgeReport)
    }

    private val listeners = CopyOnWriteArraySet<Listener>()
    private val generationLock = Any()
    private val generations = mutableMapOf<Pair<String, String>, Long>()
    private fun key(scope: String, projectId: String) = scope to projectId.trim().lowercase(java.util.Locale.ROOT)
    fun generation(scope: String, projectId: String): Long = synchronized(generationLock) {
        generations[key(scope, projectId)] ?: 0L
    }
    fun writeIfCurrent(scope: String, projectId: String, generation: Long, write: () -> Unit) = synchronized(generationLock) {
        if ((generations[key(scope, projectId)] ?: 0L) != generation) throw SharedProjectAccessChanged()
        write()
    }

    fun addListener(listener: Listener) {
        listeners += listener
    }

    fun removeListener(listener: Listener) {
        listeners -= listener
    }

    fun purge(
        context: Context,
        session: AccountSession,
        projectId: String,
        revokedShareTokens: Collection<String> = emptyList(),
        revokedMeetingIds: Collection<String> = emptyList(),
    ): SharedProjectPurgeReport = purge(
        calendar = AccountCalendar(context, session),
        localStore = LocalStore(context, session.scope),
        projectId = projectId,
        revokedShareTokens = revokedShareTokens,
        revokedMeetingIds = revokedMeetingIds,
    )

    fun purge(
        calendar: AccountCalendar,
        localStore: LocalStore?,
        projectId: String,
        revokedShareTokens: Collection<String> = emptyList(),
        revokedMeetingIds: Collection<String> = emptyList(),
    ): SharedProjectPurgeReport {
        val cleanProjectId = projectId.trim()
        if (cleanProjectId.isEmpty()) {
            return SharedProjectPurgeReport(
                projectId = "",
                purgedMeetingIds = emptySet(),
                purgedTranscriptIds = emptySet(),
                purgedShareLinks = 0,
                purgedCalendarCacheKeys = 0,
                purgedLocalStoreKeys = 0,
                removedRegistryProject = false,
            )
        }

        val report = synchronized(generationLock) {
            val generationKey = key(calendar.session.scope, cleanProjectId)
            generations[generationKey] = (generations[generationKey] ?: 0L) + 1
            // 1. Purge third-party meeting snapshots, cached transcripts, shared project metadata, and registry row.
            //    MobileMeetingStore (personal and account-scoped local recordings) is never modified or deleted.
            val calendarPurge = calendar.purgeSharedProjectCaches(cleanProjectId, revokedMeetingIds)

            // 2. Purge revoked `/s/*` share tokens and any share links bound to purged third-party meetings.
            val purgedLinks = calendar.shareLinks.purgeRevoked(
                revokedShareTokens = revokedShareTokens,
                meetingIds = calendarPurge.purgedMeetingIds + revokedMeetingIds,
            )

            // 3. Purge shared project metadata and visibility caches in LocalStore.
            val purgedLocal = localStore?.purgeSharedProject(cleanProjectId) ?: 0

            SharedProjectPurgeReport(
                projectId = cleanProjectId,
                purgedMeetingIds = calendarPurge.purgedMeetingIds,
                purgedTranscriptIds = calendarPurge.purgedTranscriptIds,
                purgedShareLinks = purgedLinks,
                purgedCalendarCacheKeys = calendarPurge.purgedCalendarCacheKeys,
                purgedLocalStoreKeys = purgedLocal,
                removedRegistryProject = calendarPurge.removedRegistryProject,
            )
        }
        listeners.forEach { listener ->
            runCatching { listener.onSharedProjectPurged(calendar.session.scope, report) }
        }
        return report
    }

    fun purgeOnRevocationError(
        calendar: AccountCalendar,
        localStore: LocalStore?,
        error: AccountHttpError,
        fallbackProjectId: String? = null,
    ): SharedProjectPurgeReport? {
        if (error.status != 403) return null
        if (!error.purgeCaches && error.reason != "membership_revoked") return null
        val targetProjectId = fallbackProjectId?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val namedProjectId = error.projectId?.trim()?.takeIf { it.isNotEmpty() }
        if (namedProjectId != null && !namedProjectId.equals(targetProjectId, ignoreCase = true)) return null
        return purge(
            calendar = calendar,
            localStore = localStore,
            projectId = targetProjectId,
            revokedShareTokens = error.revokedShareTokens,
        )
    }

    fun purgeFromOutboxEvents(
        calendar: AccountCalendar,
        localStore: LocalStore?,
        scopeId: String,
        events: List<OutboxEvent>,
    ): List<SharedProjectPurgeReport> {
        val reports = mutableListOf<SharedProjectPurgeReport>()
        for (event in events) {
            if (event.eventType != "membership_revoked" || !event.payload.optBoolean("purgeCaches", false)) continue
            val targetMemberId = event.payload.optString("memberUserId").trim()
            if (targetMemberId.isEmpty() || targetMemberId != calendar.session.userId) continue
            val targetProjectId = event.projectId?.trim()?.takeIf { it.isNotEmpty() } ?: continue
            if (!targetProjectId.equals(scopeId.trim(), ignoreCase = true)) continue
            reports += purge(
                calendar = calendar,
                localStore = localStore,
                projectId = targetProjectId,
                revokedShareTokens = event.revokedShareTokens,
            )
        }
        return reports
    }
}
