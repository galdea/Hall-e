package app.halle.companion

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.time.Instant

internal data class AgendaWindow(val stamp: String, val scope: String, val generation: Long, val ranges: List<AgendaRange>)
internal data class GoogleAgendaView(
    val window: AgendaWindow, val events: List<LinkedOccurrence>, val state: String, val readAt: Long,
)

/** A single previously displayed range per login. Offline rows expire and never provide actionable join links. */
internal class OrbitaGoogleAgenda(private val context: Context, val window: AgendaWindow) {
    private val prefs = context.getSharedPreferences("orbita-agenda-${window.scope}", Context.MODE_PRIVATE)
    private fun rangeKey() = window.ranges.joinToString("/") { "${it.start}:${it.end}" }

    fun cached(now: Long): GoogleAgendaView? = runCatching {
        val cache = JSONObject(prefs.getString("last", null) ?: return null)
        val readAt = cache.getLong("readAt")
        if (cache.optString("stamp") != window.stamp || cache.optLong("generation") != window.generation ||
            cache.optString("range") != rangeKey() || now - readAt !in 0..MAX_AGE_MS) return null
        val events = cache.getJSONArray("events").objects().map { item ->
            LinkedOccurrence(item.getString("id"), item.getString("title"), Instant.parse(item.getString("start")),
                Instant.parse(item.getString("end")), item.optNullableString("firstDay"), item.optNullableString("lastDay"),
                null, item.optBoolean("busy"), item.optNullableString("booking"), item.optNullableString("uid"), item.optNullableString("organizer"))
        }
        GoogleAgendaView(window, events, "stale", readAt)
    }.getOrNull()

    private fun current() = AccountSessions(context).activeStamp() == window.stamp &&
        LinkedGoogleCalendars(context, window.scope).generation() == window.generation

    private fun save(encoded: String?) = synchronized(prefs) {
        if (current()) prefs.edit().putString("last", encoded).apply()
    }

    fun read(session: AccountSession, cache: GoogleAgendaView?): GoogleAgendaView {
        val linked = LinkedSchedule(context, session)
        val view = try {
            val results = window.ranges.map { linked.readForDisplay(it.start, it.end) }
            GoogleAgendaView(window, results.flatMap { it.rows }.distinctBy { it.key },
                if (results.any { it.unavailable }) "partial" else "ready", System.currentTimeMillis())
        } catch (error: Exception) {
            // An explicit denial or changed roster must never revive a previously accessible calendar.
            if (current() && cache != null && error is IOException && error !is AccountHttpError) return cache
            if (error !is IOException || error is AccountHttpError) save(null)
            return GoogleAgendaView(window, emptyList(), "unavailable", 0L)
        }
        if (!current()) {
            return GoogleAgendaView(window, emptyList(), "unavailable", 0L)
        }
        val entries = JSONArray()
        view.events.forEach { e ->
            entries.put(JSONObject().put("id", e.key).put("title", e.title).put("start", e.start.toString()).put("end", e.end.toString())
                .put("firstDay", e.allDayStart).put("lastDay", e.allDayEnd).put("busy", e.busy).put("booking", e.booking)
                .put("uid", e.iCalUid).put("organizer", e.organizer))
        }
        val encoded = JSONObject().put("events", entries).put("range", rangeKey()).put("stamp", window.stamp)
            .put("generation", window.generation).put("readAt", view.readAt).toString()
        // Bound storage independently of the size of a live enterprise calendar.
        save(encoded.takeIf { it.length <= 1_000_000 })
        return view
    }

    companion object { const val MAX_AGE_MS = 24L * 60 * 60 * 1000 }
}
