package app.halle.companion

import android.content.Context
import java.time.LocalDate

class LocalStore(context: Context, private val ownerScope: String? = AccountSessions(context).stored()?.scope) {
    private val prefs = context.getSharedPreferences("halle-local", Context.MODE_PRIVATE)
    private val personal = ownerScope?.let { context.getSharedPreferences("halle-local-personal-$it", Context.MODE_PRIVATE) }

    var alertMinutes: Int
        get() = prefs.getInt("alertMinutes", ReminderPlanner.DEFAULT_ALERT_MINUTES)
        set(value) { prefs.edit().putInt("alertMinutes", value.coerceIn(0, 1440)).apply() }
    var morningSummaryEnabled: Boolean
        get() = prefs.getBoolean("morningSummaryEnabled", true)
        set(value) { prefs.edit().putBoolean("morningSummaryEnabled", value).apply() }
    var selectedCalendarIds: Set<Long>
        get() = prefs.getStringSet("calendarIds", emptySet())?.mapNotNull(String::toLongOrNull)?.toSet().orEmpty()
        set(value) { prefs.edit().putStringSet("calendarIds", value.map(Long::toString).toSet()).apply() }
    /** Every calendar id Imba-Context has already offered, so one that syncs later can be selected and the rest left alone. */
    var seenCalendarIds: Set<Long>
        get() = prefs.getStringSet("seenCalendarIds", emptySet())?.mapNotNull(String::toLongOrNull)?.toSet().orEmpty()
        set(value) { prefs.edit().putStringSet("seenCalendarIds", value.map(Long::toString).toSet()).apply() }
    var calendarsInitialized: Boolean
        get() = prefs.getBoolean("calendarsInitialized", false)
        set(value) { prefs.edit().putBoolean("calendarsInitialized", value).apply() }
    /** True only when the user explicitly unchecked every calendar in the chooser; distinguishes that from stale IDs disappearing after an account reset (M20). */
    var calendarsExplicitlyNone: Boolean
        get() = prefs.getBoolean("calendarsExplicitlyNone", false)
        set(value) { prefs.edit().putBoolean("calendarsExplicitlyNone", value).apply() }
    /** Remembered outcome of a denied calendar request: Android will no longer show its dialog, so only Settings can grant it. */
    var calendarPermissionBlocked: Boolean
        get() = prefs.getBoolean("calendarPermissionBlocked", false)
        set(value) { prefs.edit().putBoolean("calendarPermissionBlocked", value).apply() }
    var previewActive: Boolean
        get() = BuildConfig.DEBUG && prefs.getBoolean("previewActive", false)
        set(value) {
            if (BuildConfig.DEBUG) prefs.edit().putBoolean("previewActive", value).apply()
        }
    /** A preview of one account's shared projects. Logged out there is no account to preview, so it stays off. */
    var localSharedProjectsPreview: Boolean
        get() = personal?.getBoolean("localSharedProjectsPreview", false) == true
        set(value) {
            val store = personal ?: error("Inicia sesión en tu cuenta de Imba-Context.")
            store.edit().putBoolean("localSharedProjectsPreview", value).commit()
        }
    var scheduledOccurrenceIds: Set<String>
        get() = prefs.getStringSet("scheduledOccurrenceIds", emptySet()).orEmpty()
        set(value) { prefs.edit().putStringSet("scheduledOccurrenceIds", value).apply() }

    var deliveredOccurrenceIds: Set<String>
        get() = prefs.getStringSet("deliveredOccurrenceIds", emptySet()).orEmpty()
        set(value) { prefs.edit().putStringSet("deliveredOccurrenceIds", value).commit() }

    fun claimDelivery(deliveryKey: String): Boolean = synchronized(deliveryLock) {
        val delivered = deliveredDeliveryKeys
        if (deliveryKey in delivered) false
        else {
            prefs.edit().putStringSet("deliveredDeliveryKeys", delivered + deliveryKey).commit()
        }
    }

    fun releaseDelivery(deliveryKey: String): Boolean = synchronized(deliveryLock) {
        prefs.edit().putStringSet("deliveredDeliveryKeys", deliveredDeliveryKeys - deliveryKey).commit()
    }

    private var deliveredDeliveryKeys: Set<String>
        get() = prefs.getStringSet("deliveredDeliveryKeys", emptySet()).orEmpty()
        set(value) { prefs.edit().putStringSet("deliveredDeliveryKeys", value).commit() }

    companion object {
        private val deliveryLock = Any()
    }

    /** Read-only: whether [date]'s morning overview has not been shown yet. Marks nothing. */
    fun morningSummaryPending(date: LocalDate): Boolean =
        app.halle.companion.morningSummaryPending(prefs.getString("morningSummaryShown", null), date)

    /** True once per [date]: the first call claims the day's morning overview. */
    fun morningSummaryFor(date: LocalDate): Boolean {
        if (!morningSummaryPending(date)) return false
        prefs.edit().putString("morningSummaryShown", date.toString()).apply()
        return true
    }

    fun projectFor(eventKey: String): String? = personal?.getString("project:$eventKey", null)
    fun assignProject(eventKey: String, name: String?) {
        personal?.edit()?.apply { if (name == null) remove("project:$eventKey") else putString("project:$eventKey", name) }?.apply()
    }
    fun projects(): List<String> = personal?.getStringSet("projects", emptySet()).orEmpty().sortedBy(String::lowercase)
    fun addProject(name: String): String {
        val clean = name.trim().take(80)
        if (clean.isNotEmpty()) personal?.edit()?.putStringSet("projects", projects().toSet() + clean)?.apply()
        return clean
    }
    fun noteFor(eventKey: String): String = personal?.getString("note:$eventKey", "").orEmpty()
    fun hiddenOccurrences(): Set<String> = prefs.getStringSet("hiddenOccurrences", emptySet()).orEmpty()
    fun occurrenceHidden(occurrenceId: String): Boolean = occurrenceId in hiddenOccurrences()
    fun hideOccurrence(occurrenceId: String, hidden: Boolean): Boolean = synchronized(deliveryLock) {
        val next = if (hidden) hiddenOccurrences() + occurrenceId else hiddenOccurrences() - occurrenceId
        prefs.edit().putStringSet("hiddenOccurrences", next).commit()
    }
    fun saveNote(eventKey: String, markdown: String) {
        personal?.edit()?.putString("note:$eventKey", markdown.take(20_000))?.apply()
    }

    fun canImportLegacyMetadata(): Boolean = personal != null && !personal.getBoolean("imported", false) &&
        (prefs.getString("legacyNotesOwner", null)?.let { it == ownerScope } != false) &&
        prefs.all.keys.any { it == "projects" || it.startsWith("note:") || it.startsWith("project:") }

    /** Called after the phone's device-credential challenge and an explicit choice of the current Imba-Context owner. */
    fun importLegacyMetadata() = synchronized(deliveryLock) {
        val target = requireNotNull(personal)
        check(canImportLegacyMetadata())
        // Reserve before copying. If the write fails, only this same owner can retry, and originals stay intact.
        check(prefs.edit().putString("legacyNotesOwner", ownerScope).commit())
        val edit = target.edit()
        edit.putStringSet("projects", projects().toSet() + prefs.getStringSet("projects", emptySet()).orEmpty())
        prefs.all.forEach { (key, value) ->
            if ((key.startsWith("note:") || key.startsWith("project:")) && value is String && !target.contains(key))
                edit.putString(key, value)
        }
        check(edit.putBoolean("imported", true).commit())
    }

    fun clearPersonalMetadata() { personal?.let { check(it.edit().clear().commit()) } }

    /** Explicit, local setup choices; selecting someone does not send an invitation. */
    fun saveProjectSetupPeople(projectId: String, people: Set<String>) {
        val store = personal ?: error("Inicia sesión en tu cuenta de Imba-Context.")
        val clean = projectId.trim().lowercase(java.util.Locale.ROOT)
        require(clean.isNotEmpty())
        check(store.edit().putStringSet("project-setup-people:$clean", people.map { it.lowercase(java.util.Locale.ROOT) }.toSet()).commit())
    }

    fun projectSetupPeople(projectId: String): Set<String> {
        val clean = projectId.trim().lowercase(java.util.Locale.ROOT)
        return personal?.getStringSet("project-setup-people:$clean", emptySet())?.toSet().orEmpty()
    }

    fun projectSetupInvited(projectId: String): Set<String> {
        val clean = projectId.trim().lowercase(java.util.Locale.ROOT)
        return personal?.getStringSet("project-setup-invited:$clean", emptySet())?.toSet().orEmpty()
    }

    fun projectSetupPendingInvites(projectId: String): Set<String> =
        personal?.getStringSet("project-setup-pending-invites:" + projectId.lowercase(java.util.Locale.ROOT), emptySet())?.toSet().orEmpty()

    fun projectSetupUncertainInvites(projectId: String): Set<String> =
        personal?.getStringSet("project-setup-uncertain-invites:" + projectId.lowercase(java.util.Locale.ROOT), emptySet())?.toSet().orEmpty()

    fun markProjectSetupInviteUncertain(projectId: String, email: String) {
        val store = personal ?: error("Inicia sesión en tu cuenta de Imba-Context.")
        val clean = projectId.trim().lowercase(java.util.Locale.ROOT)
        val address = email.trim().lowercase(java.util.Locale.ROOT)
        require(clean.isNotEmpty() && address in projectSetupPendingInvites(clean))
        check(store.edit().putStringSet("project-setup-uncertain-invites:$clean",
            projectSetupUncertainInvites(clean) + address).commit())
    }
    fun projectSetupInviteName(projectId: String): String? =
        personal?.getString("project-setup-invite-name:" + projectId.lowercase(java.util.Locale.ROOT), null)

    fun projectSetupInviteRevision(projectId: String): Int =
        personal?.getInt("project-setup-invite-revision:" + projectId.lowercase(java.util.Locale.ROOT), 0) ?: 0

    fun saveProjectSetupInviteRevision(projectId: String, revision: Int) {
        val store = personal ?: error("Inicia sesión en tu cuenta de Imba-Context.")
        require(revision > 0)
        check(store.edit().putInt("project-setup-invite-revision:" + projectId.lowercase(java.util.Locale.ROOT), revision).commit())
    }

    fun saveProjectSetupPendingInvites(projectId: String, name: String, emails: Set<String>) {
        val store = personal ?: error("Inicia sesión en tu cuenta de Imba-Context.")
        val clean = projectId.trim().lowercase(java.util.Locale.ROOT)
        require(clean.isNotEmpty())
        check(store.edit().putString("project-setup-invite-name:$clean", name).remove("project-setup-invite-revision:$clean")
            .remove("project-setup-uncertain-invites:$clean").putStringSet("project-setup-pending-invites:$clean",
            emails.map { it.trim().lowercase(java.util.Locale.ROOT) }.filter { it.isNotEmpty() }.toSet()).commit())
    }

    fun completeProjectSetupInvite(projectId: String, email: String) {
        val store = personal ?: error("Inicia sesión en tu cuenta de Imba-Context.")
        val clean = projectId.trim().lowercase(java.util.Locale.ROOT)
        val address = email.trim().lowercase(java.util.Locale.ROOT)
        require(clean.isNotEmpty() && address.isNotEmpty())
        val pending = projectSetupPendingInvites(clean) - address
        val invited = projectSetupInvited(clean) + address
        check(store.edit().putStringSet("project-setup-pending-invites:$clean", pending)
            .putStringSet("project-setup-invited:$clean", invited)
            .putStringSet("project-setup-uncertain-invites:$clean", projectSetupUncertainInvites(clean) - address).commit())
    }

    fun markProjectSetupInvited(projectId: String, email: String) {
        val store = personal ?: error("Inicia sesión en tu cuenta de Imba-Context.")
        val clean = projectId.trim().lowercase(java.util.Locale.ROOT)
        require(clean.isNotEmpty())
        val sent = projectSetupInvited(clean) + email.trim().lowercase(java.util.Locale.ROOT)
        check(store.edit().putStringSet("project-setup-invited:$clean", sent).commit())
    }

    fun cacheSharedProjectMeta(projectId: String, json: String) {
        val clean = projectId.trim().lowercase(java.util.Locale.ROOT)
        if (clean.isEmpty()) return
        (personal ?: prefs).edit().putString("shared-project-meta:$clean", json).commit()
    }

    fun cachedSharedProjectMeta(projectId: String): String? {
        val clean = projectId.trim().lowercase(java.util.Locale.ROOT)
        if (clean.isEmpty()) return null
        return (personal ?: prefs).getString("shared-project-meta:$clean", null)
    }

    fun cacheMeetingVisibility(projectId: String, meetingId: String, json: String) {
        val cleanProject = projectId.trim().lowercase(java.util.Locale.ROOT)
        val cleanMeeting = meetingId.trim().lowercase(java.util.Locale.ROOT)
        if (cleanProject.isEmpty() || cleanMeeting.isEmpty()) return
        (personal ?: prefs).edit().putString("shared-visibility:$cleanProject:$cleanMeeting", json).commit()
    }

    fun cachedMeetingVisibility(projectId: String, meetingId: String): String? {
        val cleanProject = projectId.trim().lowercase(java.util.Locale.ROOT)
        val cleanMeeting = meetingId.trim().lowercase(java.util.Locale.ROOT)
        if (cleanProject.isEmpty() || cleanMeeting.isEmpty()) return null
        return (personal ?: prefs).getString("shared-visibility:$cleanProject:$cleanMeeting", null)
    }

    /**
     * Purges locally cached shared-project metadata and visibility state for [projectId]
     * while preserving personal notes (`note:*`), local projects, and local preview toggles.
     */
    fun purgeSharedProject(projectId: String): Int {
        val clean = projectId.trim().lowercase(java.util.Locale.ROOT)
        if (clean.isEmpty()) return 0
        val exactKeys = setOf(
            "shared-project-meta:$clean",
            "shared-context:$clean",
            "shared-bundle:$clean",
            "shared-autoshare:$clean",
            "shared-memberships:$clean",
        )
        val prefixes = listOf(
            "shared-visibility:$clean:",
            "shared-context:$clean:",
            "shared-meta:$clean:",
        )
        var removed = 0
        for (store in listOfNotNull(personal, prefs)) {
            val matching = store.all.keys.filter { key ->
                val lower = key.lowercase(java.util.Locale.ROOT)
                lower in exactKeys || prefixes.any { lower.startsWith(it) }
            }
            if (matching.isNotEmpty()) {
                val edit = store.edit()
                matching.forEach { edit.remove(it) }
                check(edit.commit()) { "Phone storage is unavailable." }
                removed += matching.size
            }
        }
        return removed
    }
}
