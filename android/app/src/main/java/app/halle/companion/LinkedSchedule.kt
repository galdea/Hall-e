package app.halle.companion

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.security.MessageDigest
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

internal fun linkedEventKey(calendar: String, id: String): String = "linked-google:" +
    MessageDigest.getInstance("SHA-256").digest((calendar + "\n" + id).toByteArray()).hex()

internal data class LinkedOccurrence(
    val key: String, val title: String, val start: Instant, val end: Instant,
    val allDayStart: String?, val allDayEnd: String?, val url: String?, val busy: Boolean,
    val booking: String?, val iCalUid: String? = null, val organizer: String? = null,
) {
    fun row(): JSONObject {
        val zone = ZoneId.systemDefault()
        return JSONObject().put("id", key).put("title", title).put("linkedGoogle", true).put("calendar", true)
            .put("date", allDayStart ?: start.atZone(zone).toLocalDate().toString())
            .put("endDate", allDayEnd ?: end.minusNanos(1).atZone(zone).toLocalDate().toString())
            .put("time", if (allDayStart != null) "Todo el día" else DateTimeFormatter.ofPattern("HH:mm").withZone(zone).format(start))
            .put("allDay", allDayStart != null).put("startAtMs", start.toEpochMilli()).put("status", "DRAFT")
            .put("hasMeetingUrl", url != null).put("actions", JSONArray())
    }
}

internal data class LinkedAgenda(val rows: List<LinkedOccurrence>, val unavailable: Boolean)

/** Only fresh authenticated responses can approve a write. Empty, verified rosters allow Hall-e-only schedules. */
internal class LinkedSchedule(
    private val context: Context, private val session: AccountSession,
    private val http: CalendarHttp = GoogleEventApi().http,
    private val current: () -> AccountSession? = { AccountSessions(context).current() },
    private val getRoster: () -> List<String> = {
        accountCalendarRoster(AccountTransport.request(session.origin, "/calendar-accounts", token = session.token))
    },
    private val getToken: (String) -> String = { email -> LinkedGoogleCalendars.readToken(context, email) },
    private val deviceBusy: (Instant, Instant) -> Boolean = { from, until -> CalendarRepository(context, LocalStore(context)).deviceBusy(from, until) },
) {
    private val links = LinkedGoogleCalendars(context, session.scope)
    private fun assertOwner() = check(current() == session)

    fun requireAvailable(start: Instant, end: Instant, selectedOrganizer: String? = null, selectedCalendar: String? = null) {
        try {
            val events = load(start, end, selectedOrganizer, selectedCalendar, strict = true).rows
            if (events.any { it.busy && it.start < end && it.end > start }) throw GoogleRejected(R.string.schedule_overlap)
            if (deviceBusy(start, end)) throw GoogleRejected(R.string.schedule_overlap)
            assertOwner()
        } catch (e: Exception) {
            if (e is GoogleRejected && e.textRes == R.string.schedule_overlap) throw e
            throw GoogleRejected(R.string.schedule_check_unavailable)
        }
    }

    fun readForDisplay(start: Instant, end: Instant) = load(start, end, null, null, strict = false)
    private fun load(start: Instant, end: Instant, organizer: String?, target: String?, strict: Boolean): LinkedAgenda {
        assertOwner()
        val beforeRoster = links.generation()
        val emails = getRoster()
        assertOwner()
        check(beforeRoster == links.generation())
        links.recordRoster(emails)
        val generation = links.generation()
        val local = links.emails().map { it.lowercase(Locale.ROOT) }.toSet()
        var unavailable = !local.containsAll(emails)
        if (strict) check(!unavailable && (organizer == null || organizer.lowercase(Locale.ROOT) in emails))
        val result = mutableListOf<LinkedOccurrence>()
        for (email in emails.filter(local::contains)) {
            assertOwner()
            try {
                val token = getToken(email)
                // Re-enumerate to include calendars connected since the previous agenda refresh.
                val calendars = GoogleEventApi(http).intervalsCalendars(email, token).toMutableSet()
                calendars += links.calendars(email).map { it.id }
                if (email.equals(organizer, true) && target != null) calendars.add(target)
                check(calendars.isNotEmpty())
                for (calendar in calendars) {
                    try { result += events(http, calendar, token, start, end) }
                    catch (e: Exception) { if (strict) throw e; unavailable = true }
                }
                if (!strict) observeKnown(email, token, calendars, start, end)
            } catch (e: Exception) {
                if (strict) throw e
                unavailable = true
            }
        }
        assertOwner()
        check(generation == links.generation())
        if (strict) {
            check(getRoster() == emails)
            assertOwner()
        }
        return LinkedAgenda(result.distinctBy { it.key }, unavailable)
    }

    private fun observeKnown(email: String, token: String, calendars: Set<String>, start: Instant, end: Instant) {
        val calendarStore = AccountCalendar(context, session)
        for (row in calendarStore.cached() + calendarStore.pendingGoogleBookings()) {
            val ref = row.optJSONObject("googleBooking") ?: continue
            if (row.optBoolean("deleted") || !ref.optString("account").equals(email, true) ||
                ref.optString("calendarId") !in calendars || Instant.parse(row.getString("startAt")) >= end ||
                Instant.parse(row.getString("endAt")) <= start) continue
            val id = ref.getString("eventId")
            val calendar = ref.getString("calendarId")
            assertOwner()
            val response = http.call("calendars/" + escape(calendar) + "/events/" + escape(id), token, null)
            // Revocation, missing events and transport errors never mean cancellation.
            if (response.status != 200) continue
            val calendarZone = if (response.json.optJSONObject("start")?.has("date") == true) {
                val details = http.call("users/me/calendarList/" + escape(calendar), token, null)
                if (details.status != 200 || details.json.optString("id") != calendar) continue
                details.json.optString("timeZone").takeIf(String::isNotBlank)
            } else null
            val body = googleObservation(ref, response.json, row, calendarZone) ?: continue
            assertOwner()
            AccountTransport.request(session.origin, meetingPath(row.getString("id")) + "/google-booking", "PUT", session.token, body)
        }
    }

    companion object {
        private fun escape(value: String) = URLEncoder.encode(value, "UTF-8").replace("+", "%20")

        internal fun events(http: CalendarHttp, calendar: String, token: String, start: Instant, end: Instant): List<LinkedOccurrence> {
            val rows = mutableListOf<LinkedOccurrence>()
            val pages = mutableSetOf<String>()
            var page = ""
            do {
                check(pages.add(page))
                val path = "calendars/" + escape(calendar) + "/events?singleEvents=true&showDeleted=false&maxResults=2500" +
                    "&timeMin=" + escape(start.toString()) + "&timeMax=" + escape(end.toString()) +
                    (if (page.isEmpty()) "" else "&pageToken=" + escape(page))
                val reply = http.call(path, token, null)
                check(reply.status == 200)
                val zone = reply.json.optString("timeZone").takeIf(String::isNotEmpty)?.let(ZoneId::of)
                for (item in reply.json.getJSONArray("items").objects()) {
                    if (item.optString("status") == "cancelled" || item.optJSONArray("attendees")?.objects()?.any {
                            it.optBoolean("self") && it.optString("responseStatus") == "declined"
                        } == true) continue
                    val from = item.getJSONObject("start")
                    val until = item.getJSONObject("end")
                    fun instant(value: JSONObject): Instant = if (value.has("dateTime")) Instant.parse(value.getString("dateTime"))
                        else LocalDate.parse(value.getString("date")).atStartOfDay(requireNotNull(zone)).toInstant()
                    val id = item.getString("id")
                    rows += LinkedOccurrence(linkedEventKey(calendar, id), item.optString("summary").ifBlank { "Ocupado" },
                        instant(from), instant(until), from.optString("date").takeIf { it.isNotBlank() },
                        until.optString("date").takeIf { it.isNotBlank() }?.let { LocalDate.parse(it).minusDays(1).toString() },
                        googleMeetingUrl(item), item.optString("transparency") != "transparent",
                        item.optJSONObject("extendedProperties")?.optJSONObject("private")?.optString("halleRequest"),
                        item.optString("iCalUID").takeIf(String::isNotBlank), item.optJSONObject("organizer")?.optString("email")?.takeIf(String::isNotBlank))
                }
                page = reply.json.optString("nextPageToken")
            } while (page.isNotEmpty())
            return rows
        }
    }
}
