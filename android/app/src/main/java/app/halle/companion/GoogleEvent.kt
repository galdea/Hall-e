package app.halle.companion

import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URLEncoder
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.LocalTime
import java.time.ZoneId
import java.util.UUID

internal data class GoogleTarget(val id: String, val name: String, val supportsMeet: Boolean = false)
internal class EventFieldError(@androidx.annotation.StringRes val textRes: Int) : IllegalArgumentException()
internal data class EventFields(
    val title: String, val date: LocalDate, val lastDay: LocalDate, val start: LocalTime,
    val end: LocalTime, val zone: String, val allDay: Boolean, val description: String, val guests: String, val addMeet: Boolean = false,
) {
    fun payload(): JSONObject {
        if (title.isBlank() || title.trim().length > 512) throw EventFieldError(R.string.google_event_missing_title)
        val tz = runCatching { ZoneId.of(zone) }.getOrNull()
        if (tz == null || zone !in ZoneId.getAvailableZoneIds()) throw EventFieldError(R.string.google_event_invalid_zone)
        val addresses = if (guests.isBlank()) emptyList() else guests.trim().split(Regex("[,;\\n]")).map(String::trim)
        val distinct = addresses.distinctBy { it.lowercase() }
        if (distinct.any { !validGuest(it) }) throw EventFieldError(R.string.google_event_invalid_email)
        val (from, until) = if (allDay) {
            if (lastDay < date) throw EventFieldError(R.string.google_event_invalid_end_day)
            JSONObject().put("date", date.toString()) to JSONObject().put("date", lastDay.plusDays(1).toString())
        } else {
            fun stamp(day: LocalDate, time: LocalTime): java.time.OffsetDateTime {
                val local = LocalDateTime.of(day, time)
                val offsets = tz.rules.getValidOffsets(local)
                if (offsets.size != 1) throw EventFieldError(R.string.google_event_clock_change)
                return local.atOffset(offsets.single())
            }
            val first = stamp(date, start)
            val last = stamp(lastDay, end)
            if (!last.isAfter(first)) throw EventFieldError(R.string.google_event_invalid_end_time)
            fun bound(value: java.time.OffsetDateTime) = JSONObject().put("dateTime",
                value.format(java.time.format.DateTimeFormatter.ISO_OFFSET_DATE_TIME)).put("timeZone", zone)
            bound(first) to bound(last)
        }
        return JSONObject().put("summary", title.trim()).put("start", from).put("end", until).apply {
            if (addMeet) put("conferenceData", JSONObject().put("createRequest", JSONObject()
                .put("requestId", UUID.randomUUID().toString())
                .put("conferenceSolutionKey", JSONObject().put("type", "hangoutsMeet"))))
            if (description.isNotBlank()) put("description", description)
            if (distinct.isNotEmpty()) put("attendees", JSONArray(distinct.map { JSONObject().put("email", it) }))
        }
    }

    private fun validGuest(email: String): Boolean {
        val parts = email.split('@')
        if (email.length > 254 || parts.size != 2) return false
        val atom = Regex("[a-zA-Z0-9!#\$%&'*+/=?^_\u0060{|}~-]+")
        val labels = parts[1].split('.')
        return parts[0].length in 1..64 && parts[0].split('.').all(atom::matches) && labels.size >= 2 &&
            labels.all { it.length in 1..63 && it.matches(Regex("[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?")) }
    }
}

internal data class EventSubmission(val email: String, val calendar: String, val body: String, val timeZone: String = "UTC", val acceptScheduleConflict: Boolean = false) {
    val id: String get() = JSONObject(body).getString("id")
    val bookingId: String get() = JSONObject(body).getJSONObject("extendedProperties").getJSONObject("private").getString("halleRequest")
    fun bound(name: String): java.time.Instant {
        val bound = JSONObject(body).getJSONObject(name)
        return if (bound.has("dateTime")) java.time.OffsetDateTime.parse(bound.getString("dateTime")).toInstant()
            else LocalDate.parse(bound.getString("date")).atStartOfDay(ZoneId.of(timeZone)).toInstant()
    }
    fun encode() = JSONObject().put("zone", timeZone).put("email", email).put("calendar", calendar).put("body", body).put("acceptScheduleConflict", acceptScheduleConflict).toString()
    fun confirmingConflict(): EventSubmission {
        val next = JSONObject(body).put("id", UUID.randomUUID().toString().replace("-", ""))
        next.getJSONObject("extendedProperties").getJSONObject("private").put("halleRequest", UUID.randomUUID().toString())
        return copy(body = next.toString(), acceptScheduleConflict = true)
    }
    companion object {
        fun new(email: String, calendar: String, fields: EventFields): EventSubmission {
            val marker = JSONObject().put("halleRequest", UUID.randomUUID().toString())
            val body = fields.payload().put("id", UUID.randomUUID().toString().replace("-", ""))
                .put("extendedProperties", JSONObject().put("private", marker))
            return EventSubmission(email, calendar, body.toString(), fields.zone)
        }
        fun decode(raw: String) = JSONObject(raw).let { EventSubmission(it.getString("email"), it.getString("calendar"), it.getString("body"), it.optString("zone", "UTC"), it.optBoolean("acceptScheduleConflict")) }
    }
}

internal data class GoogleReply(val status: Int, val json: JSONObject)
internal class GoogleRejected(@androidx.annotation.StringRes val textRes: Int, val reconnect: Boolean = false) : Exception()
internal fun interface CalendarHttp {
    fun call(path: String, token: String, body: String?): GoogleReply
}

internal class GoogleEventApi(internal val http: CalendarHttp = CalendarHttp { path, token, body ->
    val conn = URI("https://www.googleapis.com/calendar/v3/" + path).toURL().openConnection() as HttpURLConnection
    try {
        conn.instanceFollowRedirects = false
        conn.connectTimeout = 15_000
        conn.readTimeout = 20_000
        conn.setRequestProperty("Authorization", "Bearer " + token)
        if (body != null) {
            conn.requestMethod = "POST"
            conn.doOutput = true
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            val bytes = body.toByteArray(Charsets.UTF_8)
            conn.setFixedLengthStreamingMode(bytes.size)
            conn.outputStream.use { it.write(bytes) }
        }
        val code = conn.responseCode
        val stream = if (code in 200..299) conn.inputStream else conn.errorStream
        val raw = stream?.bufferedReader()?.use { it.readText() }.orEmpty()
        GoogleReply(code, runCatching { JSONObject(raw) }.getOrElse { JSONObject() })
    } finally { conn.disconnect() }
}) {
    private fun part(value: String) = URLEncoder.encode(value, "UTF-8").replace("+", "%20")
    private fun canWrite(entry: JSONObject) = entry.optString("accessRole") in
        setOf("owner", "writer", "writerWithoutPrivateAccess") && !entry.optBoolean("deleted")
    private fun verifiedEntries(email: String, token: String): List<JSONObject> {
        val entries = mutableListOf<JSONObject>()
        var page = ""
        val seen = mutableSetOf<String>()
        do {
            check(seen.add(page))
            val reply = http.call("users/me/calendarList?maxResults=250&showHidden=true" +
                (if (page.isEmpty()) "" else "&pageToken=" + part(page)), token, null)
            requireSuccess(reply)
            entries += reply.json.getJSONArray("items").objects()
            page = reply.json.optString("nextPageToken")
        } while (page.isNotEmpty())
        if (!entries.any { it.optBoolean("primary") && it.optString("id").equals(email, true) })
            throw GoogleRejected(R.string.google_event_wrong_identity, true)
        return entries.filterNot { it.optBoolean("deleted") }
    }
    fun readableCalendars(email: String, token: String): List<LinkedCalendar> = verifiedEntries(email, token)
        .filter { it.optString("accessRole") in setOf("owner", "writer", "reader", "writerWithoutPrivateAccess") }
        .map { LinkedCalendar(it.getString("id"), it.optString("summaryOverride").ifBlank { it.optString("summary").ifBlank { it.getString("id") } }) }

    fun intervalsCalendars(email: String, token: String) = verifiedEntries(email, token)
        .filterNot { it.optBoolean("deleted") }.map { it.getString("id") }

    fun targets(email: String, token: String): List<GoogleTarget> {
        return verifiedEntries(email, token).filter(::canWrite).map { GoogleTarget(it.getString("id"),
            it.optString("summaryOverride").ifBlank { it.optString("summary").ifBlank { it.getString("id") } },
            it.optJSONObject("conferenceProperties")?.optJSONArray("allowedConferenceSolutionTypes")?.let { types ->
                (0 until types.length()).any { i -> types.optString(i) == "hangoutsMeet" }
            } == true) }
    }

    /** Only the editor's explicit submit calls this method. The persisted body is identical on recovery. */
    fun submit(request: EventSubmission, token: String, recovering: Boolean, beforeInsert: () -> Unit = {}): JSONObject {
        val primary = http.call("users/me/calendarList/primary", token, null)
        requireSuccess(primary)
        if (!primary.json.optBoolean("primary") || !primary.json.optString("id").equals(request.email, true))
            throw GoogleRejected(R.string.google_event_wrong_identity, true)

        val events = "calendars/" + part(request.calendar) + "/events"
        fun verify(reply: GoogleReply) {
            val expected = JSONObject(request.body).getJSONObject("extendedProperties").getJSONObject("private").getString("halleRequest")
            if (reply.json.optString("id") != request.id || reply.json.optString("status") == "cancelled" ||
                reply.json.optJSONObject("extendedProperties")?.optJSONObject("private")?.optString("halleRequest") != expected)
                throw IOException("Google returned a different event. Check the selected calendar before continuing.")
        }
        if (recovering) {
            val found = http.call(events + "/" + request.id, token, null)
            if (found.status == 200) { verify(found); return found.json }
            if (found.status != 404) requireSuccess(found)
        }
        val acl = if (primary.json.optString("id") == request.calendar) primary
            else http.call("users/me/calendarList/" + part(request.calendar), token, null)
        requireSuccess(acl)
        if (acl.json.optString("id") != request.calendar || !canWrite(acl.json))
            throw GoogleRejected(R.string.google_event_lost_write)
        beforeInsert()
        val conference = if (JSONObject(request.body).has("conferenceData")) "&conferenceDataVersion=1" else ""
        val reply = http.call(events + "?sendUpdates=all" + conference, token, request.body)
        if (reply.status == 409) {
            val found = http.call(events + "/" + request.id, token, null)
            if (found.status != 200) throw IOException("Google could not confirm the existing event.")
            verify(found)
            return found.json
        } else {
            requireSuccess(reply)
            verify(reply)
            return reply.json
        }
    }
    private fun requireSuccess(reply: GoogleReply) {
        if (reply.status in 200..299) return
        val reason = reply.json.optJSONObject("error")?.optJSONArray("errors")?.optJSONObject(0)?.optString("reason")
        when {
            reply.status == 429 || reason in setOf("rateLimitExceeded", "userRateLimitExceeded", "dailyLimitExceeded") ->
                throw GoogleRejected(R.string.google_event_quota)
            reply.status == 401 || reason == "insufficientPermissions" ->
                throw GoogleRejected(R.string.google_event_expired, true)
            reply.status == 403 -> throw GoogleRejected(R.string.google_event_denied)
            reply.status == 404 -> throw GoogleRejected(R.string.google_event_unavailable)
            reply.status == 400 -> throw GoogleRejected(R.string.google_event_rejected)
            else -> throw IOException("Google could not confirm the request.")
        }
    }
}
