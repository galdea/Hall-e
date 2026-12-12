package app.halle.companion

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.Locale

internal data class AccountAppointment(val id: String, val row: JSONObject, val link: String?, val capture: Boolean,
    val googleKey: String? = null, val marker: String? = null)

internal fun accountAppointment(source: JSONObject, mutation: JSONObject?, zone: ZoneId): AccountAppointment? {
    if (source.optBoolean("deleted") || source.optJSONObject("googleBooking")?.optString("status") == "cancelled") return null
    val id = source.getString("id")
    val start = Instant.parse(source.getString("startAt"))
    val end = Instant.parse(source.getString("endAt"))
    val link = safeMeetingUrl(source.optString("meetingUrl"))
    val capture = source.optString("kind") == "capture"
    val sync = when {
        mutation?.has("problem") == true -> "conflict"
        mutation != null -> "pending"
        else -> "confirmed"
    }
    val recordings = source.optJSONArray("recordings")?.objects().orEmpty()
    val hasAccountTranscript = recordings.any { inlineTranscript(it) != null || hasRemoteTranscript(it) }
    val transcribingInCloud = !hasAccountTranscript && recordings.any {
        it.optString("status") in setOf("uploading", "queued", "submitting", "processing")
    }
    val accountAudioState = when {
        hasAccountTranscript && recordings.any { it.optNullableString("audioDeletedAt") != null } -> AUDIO_AUTO_DELETED_COPY_ES
        hasAccountTranscript -> "Transcripción lista · Imba-Context"
        transcribingInCloud -> "Transcribiendo en Imba-Context…"
        else -> null
    }
    val row = JSONObject().put("id", "account-meeting:$id").put("title", source.getString("title"))
        .put("calendar", true).put("accountMeeting", true).put("capture", capture).put("syncState", sync)
        .put("hasAccountTranscript", hasAccountTranscript).put("hasTranscript", hasAccountTranscript)
        .put("transcribingInCloud", transcribingInCloud)
        .apply { accountAudioState?.let { put("accountAudioState", it) } }
        .put("date", start.atZone(zone).toLocalDate().toString())
        .put("endDate", (if (end > start) end.minusNanos(1) else start).atZone(zone).toLocalDate().toString())
        .put("time", DateTimeFormatter.ofPattern("HH:mm").withZone(zone).format(start))
        .put("startAtMs", start.toEpochMilli()).put("project", AccountProject.read(source.optJSONObject("project"))?.name ?: "")
        .put("status", "DRAFT").put("hasMeetingUrl", link != null).put("actions", JSONArray())
    val ref = source.optJSONObject("googleBooking")
    val calendar = ref?.optNullableString("calendarId")
    val event = ref?.optNullableString("eventId")
    val key = if (calendar != null && event != null) linkedEventKey(calendar, event) else null
    return AccountAppointment(id, row, link, capture, key, ref?.optNullableString("marker"))
}

/** SharedPreferences listeners invalidate local rows after sync or an offline mutation, including while the agenda is open. */
internal class OrbitaAccountRows(
    context: Context, session: AccountSession, private val changed: () -> Unit,
) : SharedPreferences.OnSharedPreferenceChangeListener {
    val scope = session.scope
    private val calendar = AccountCalendar(context, session)
    private val prefs = context.getSharedPreferences("private-calendar-$scope", Context.MODE_PRIVATE)
    @Volatile private var revision = 0L
    private var loadedRevision = -1L
    private var zone: ZoneId? = null
    private var rows = emptyList<AccountAppointment>()

    init { prefs.registerOnSharedPreferenceChangeListener(this) }
    override fun onSharedPreferenceChanged(prefs: SharedPreferences?, key: String?) {
        if (key == null || key == "snapshot" || key.startsWith("edit-")) {
            revision++
            changed()
        }
    }
    fun read(): List<AccountAppointment> {
        val current = revision
        val localZone = ZoneId.systemDefault()
        if (loadedRevision == current && zone == localZone) return rows
        val source = calendar.visible().associateBy { it.getString("id") }.toMutableMap()
        // A rejected new appointment may have no server row yet.
        for (id in calendar.mutationIds()) if (id !in source) {
            calendar.pending(id)?.takeIf { it.has("problem") }?.let { source[id] = JSONObject(it.toString()).put("id", id) }
        }
        rows = source.mapNotNull { (id, value) -> accountAppointment(value, calendar.pending(id), localZone) }
        loadedRevision = current
        zone = localZone
        return rows
    }
    fun close() = prefs.unregisterOnSharedPreferenceChangeListener(this)
}

/** A recurring instance is matched only by the exact UID, organizer and instance start (or all-day calendar date). */
internal data class AgendaInstance(val uid: String, val organizer: String, val start: String)
internal fun agendaInstance(uid: String?, organizer: String?, start: Instant, allDay: String?): AgendaInstance? {
    if (uid.isNullOrBlank() || organizer.isNullOrBlank()) return null
    return AgendaInstance(uid, organizer.trim().lowercase(Locale.ROOT), allDay ?: start.toEpochMilli().toString())
}
internal fun MeetingOccurrence.agendaInstance(): AgendaInstance? {
    val start = Instant.ofEpochMilli(beginMillis)
    return agendaInstance(iCalUid, organizer, start, if (allDay) start.atZone(ZoneOffset.UTC).toLocalDate().toString() else null)
}
internal fun LinkedOccurrence.agendaInstance() = agendaInstance(iCalUid, organizer, start, allDayStart)

internal data class AgendaRange(val start: Instant, val end: Instant)
internal fun agendaRanges(day: LocalDate, today: LocalDate, zone: ZoneId): List<AgendaRange> {
    val month = day.withDayOfMonth(1)
    val start = month.minusDays(7).atStartOfDay(zone).toInstant()
    val end = month.plusMonths(1).plusDays(7).atStartOfDay(zone).toInstant()
    val current = today.atStartOfDay(zone).toInstant()
    return buildList {
        add(AgendaRange(start, end))
        if (current < start || current >= end) add(AgendaRange(current, today.plusDays(1).atStartOfDay(zone).toInstant()))
    }
}

/** Prefer Imba-Context's editable mirror, then the phone copy with its local actions, when identities prove equivalence. */
internal data class CombinedAgenda(val device: List<MeetingOccurrence>, val google: List<LinkedOccurrence>)
internal fun combineAgenda(
    account: List<AccountAppointment>, google: List<LinkedOccurrence>, device: List<MeetingOccurrence>,
): CombinedAgenda {
    val refs = account.filter { it.googleKey != null && it.marker != null }.associate { it.googleKey to it.marker }
    val mirrors = google.filter { it.booking != null && refs[it.key] == it.booking }
    val mirroredInstances = mirrors.mapNotNull { it.agendaInstance() }.toSet()
    val devices = device.filterNot { it.agendaInstance() in mirroredInstances }
    val seen = devices.mapNotNull { it.agendaInstance() }.toMutableSet()
    val mirroredKeys = mirrors.map { it.key }.toSet()
    val remaining = google.filter { it.key !in mirroredKeys && it.agendaInstance()?.let { instance -> instance !in mirroredInstances && seen.add(instance) } != false }
    return CombinedAgenda(devices, remaining)
}
