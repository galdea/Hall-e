package app.halle.companion

import android.accounts.Account
import android.content.Context
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.Scope
import com.google.android.gms.tasks.Tasks
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.util.Locale
import java.util.concurrent.TimeUnit

internal data class LinkedCalendar(val id: String, val name: String)

/** Verified on this installation for exactly one Imba-Context owner. The server roster carries emails, never grants or tokens. */
internal class LinkedGoogleCalendars(private val context: Context, private val owner: String) {
    init { require(owner.isNotBlank()) }
    private val agenda = context.getSharedPreferences("orbita-agenda-$owner", Context.MODE_PRIVATE)
    private val prefs = context.getSharedPreferences("linked-google-calendars-$owner", Context.MODE_PRIVATE)
    private fun normalized(email: String) = email.trim().lowercase(Locale.ROOT)
    fun emails(): List<String> = prefs.all.keys.filter { it.startsWith("calendar:") }.map { it.removePrefix("calendar:") }.sorted()
    fun generation(): Long = prefs.getLong("generation", 0L)
    fun calendars(email: String): List<LinkedCalendar> {
        val stored = prefs.getString("calendar:" + normalized(email), null) ?: return emptyList()
        return JSONArray(stored).objects().map { LinkedCalendar(it.getString("id"), it.getString("name")) }
    }
    fun roster(): List<String>? = prefs.getStringSet("roster", null)?.sorted()
    fun recordRoster(addresses: Collection<String>) = synchronized(lock) {
        val confirmed = addresses.map(::normalized).toSet()
        val retired = emails().filterNot(confirmed::contains)
        if (confirmed == roster()?.toSet() && retired.isEmpty()) return@synchronized
        val edit = prefs.edit().putStringSet("roster", confirmed)
        retired.forEach { edit.remove("calendar:$it").remove("suggestions:$it") }
        check(edit.putLong("generation", generation() + 1).commit())
        if (retired.isNotEmpty()) clearRetiredCalendars()
    }
    fun link(email: String, calendars: List<LinkedCalendar>, confirmed: Collection<String>) = synchronized(lock) {
        val key = normalized(email)
        val rows = JSONArray(calendars.distinctBy { it.id }.map { JSONObject().put("id", it.id).put("name", it.name) })
        val roster = confirmed.map(::normalized).toSet()
        require(key in roster)
        val edit = prefs.edit().putString("calendar:$key", rows.toString()).putStringSet("roster", roster)
        val retired = emails().filterNot(roster::contains)
        retired.forEach { edit.remove("calendar:$it").remove("suggestions:$it") }
        check(edit.putLong("generation", generation() + 1).commit())
        if (retired.isNotEmpty()) clearRetiredCalendars()
    }

    fun clearAgenda() = synchronized(agenda) { check(agenda.edit().clear().commit()) }
    private fun clearRetiredCalendars() {
        clearAgenda()
        ReminderScheduler.clearLinkedOwner(context, owner)
    }
    fun clearOnDeletion() = synchronized(lock) {
        try { clearAgenda() } finally { check(prefs.edit().clear().commit()) }
    }

    companion object {
        private val lock = Any()
        val readScopes = listOf("https://www.googleapis.com/auth/calendar.calendarlist.readonly",
            "https://www.googleapis.com/auth/calendar.events.readonly")
        fun readRequest(email: String): AuthorizationRequest = AuthorizationRequest.builder()
            .setAccount(Account(email, "com.google")).setRequestedScopes(readScopes.map(::Scope)).build()

        /** Worker-thread silent token lookup. Consent UI only opens on the separate, deliberate Connect action. */
        fun readToken(context: Context, email: String): String {
            val grant = Tasks.await(Identity.getAuthorizationClient(context).authorize(readRequest(email)), 25, TimeUnit.SECONDS)
            return grant.accessToken?.takeIf { !grant.hasResolution() && grant.grantedScopes.containsAll(readScopes) }
                ?: throw IOException("Vuelve a conectar $email en los ajustes de calendarios.")
        }
    }
}

internal fun accountCalendarRoster(reply: JSONObject): List<String> {
    val entries = reply.getJSONArray("emails")
    return (0 until entries.length()).map { entries.getString(it).lowercase(Locale.ROOT) }.distinct().sorted()
}
