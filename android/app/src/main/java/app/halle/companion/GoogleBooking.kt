package app.halle.companion

import org.json.JSONObject
import java.io.IOException
import java.net.URI

internal fun safeMeetingUrl(raw: String?): String? = runCatching {
    if (raw == null || raw.length > 2048) return null
    val uri = URI(raw)
    uri.takeIf { it.scheme.equals("https", true) && !it.host.isNullOrBlank() && it.rawUserInfo == null }?.toASCIIString()
}.getOrNull()

internal fun googleMeetingUrl(event: JSONObject): String? =
    safeMeetingUrl(event.optString("hangoutLink"))
        ?: event.optJSONObject("conferenceData")?.optJSONArray("entryPoints")?.objects()
            ?.firstOrNull { it.optString("entryPointType") == "video" }?.let { safeMeetingUrl(it.optString("uri")) }
        ?: safeMeetingUrl(event.optString("htmlLink"))

/** Failure after Google accepted a create. The journal must survive even an explicit coordinator rejection. */
internal class BookingConfirmationPending(cause: Exception) : IOException(cause)

internal class GoogleBooking(
    private val availability: (EventSubmission) -> Unit,
    private val account: (String, JSONObject) -> JSONObject,
    private val ensureOwner: () -> Unit,
    private val supportsOverride: () -> Boolean = { false },
) {
    fun send(api: GoogleEventApi, request: EventSubmission, token: String, retry: Boolean) {
        val path = meetingPath(request.bookingId) + "/google-booking"
        fun update(body: JSONObject, expected: String): JSONObject {
            ensureOwner()
            return account(path, body).also { check(it.getString("state") == expected) }
        }
        var reserved = false
        val event = try {
            ensureOwner()
            api.submit(request, token, retry) {
                ensureOwner()
                try { availability(request) } catch (e: GoogleRejected) {
                    if (e.textRes != R.string.schedule_overlap || !request.acceptScheduleConflict) throw e
                }
                if (request.acceptScheduleConflict && !supportsOverride()) throw GoogleRejected(R.string.schedule_check_unavailable)
                val body = JSONObject().put("action", "reserve").put("title", JSONObject(request.body).getString("summary"))
                    .put("startAt", request.bound("start").toString()).put("endAt", request.bound("end").toString())
                    .put("googleAccount", request.email).put("googleCalendarId", request.calendar)
                    .put("googleEventId", request.id).put("googleMarker", request.bookingId)
                if (request.acceptScheduleConflict) body.put("acceptScheduleConflict", true)
                try { update(body, "reserved") } catch (e: AccountHttpError) {
                    if (e.status == 409 && e.reason == "schedule_conflict") throw GoogleRejected(R.string.schedule_overlap)
                    throw e
                }
                reserved = true
                ensureOwner()
            }
        } catch (rejected: GoogleRejected) {
            // Only explicit provider rejection after we owned the slot proves this attempt did not create an event.
            if (reserved && !retry) update(JSONObject().put("action", "cancel"), "cancelled")
            throw rejected
        }
        try {
            val body = JSONObject().put("action", "commit")
            googleMeetingUrl(event)?.let { body.put("meetingUrl", it) }
            update(body, "committed")
        } catch (e: Exception) {
            throw BookingConfirmationPending(e)
        }
    }
}

/** Only call with a positive authenticated events.get for this owner's exact stored calendar/event pair. */
internal fun googleObservation(ref: JSONObject, event: JSONObject, previous: JSONObject, calendarZone: String? = null): JSONObject? {
    if (event.optString("id") != ref.optString("eventId")) return null
    val status = event.optString("status")
    if (status !in setOf("confirmed", "tentative", "cancelled")) return null
    val marker = event.optJSONObject("extendedProperties")?.optJSONObject("private")?.optString("halleRequest")
    if (!ref.getString("marker").equals(marker, true) && !(status == "cancelled" && marker.isNullOrBlank())) return null
    val updated = runCatching { java.time.Instant.parse(event.getString("updated")) }.getOrNull() ?: return null
    val known = runCatching { java.time.Instant.parse(ref.getString("updatedAt")) }.getOrNull()
    if (known != null && (updated < known || (updated == known && (status != "cancelled" || ref.optString("status") == "cancelled")))) return null
    val body = JSONObject().put("action", "observe").put("status", status).put("updatedAt", updated.toString())
        .put("googleAccount", ref.getString("account")).put("googleCalendarId", ref.getString("calendarId"))
        .put("googleEventId", ref.getString("eventId")).put("googleMarker", ref.getString("marker"))
    if (status != "cancelled") {
        fun stamp(name: String): String? {
            val bound = event.optJSONObject(name) ?: return null
            return if (bound.has("dateTime")) java.time.Instant.parse(bound.getString("dateTime")).toString() else {
                // Use the organizer calendar's time zone for date-only changes; never the viewing phone's zone.
                val zone = bound.optString("timeZone").takeIf(String::isNotBlank) ?: calendarZone ?: return null
                java.time.LocalDate.parse(bound.getString("date")).atStartOfDay(java.time.ZoneId.of(zone)).toInstant().toString()
            }
        }
        body.put("startAt", stamp("start") ?: return null).put("endAt", stamp("end") ?: return null)
        body.put("title", event.optString("summary").ifBlank { previous.getString("title") })
        body.put("busy", event.optString("transparency") != "transparent" && event.optJSONArray("attendees")?.objects()?.none {
            it.optBoolean("self") && it.optString("responseStatus") == "declined"
        } != false)
        body.put("meetingUrl", googleMeetingUrl(event) ?: JSONObject.NULL)
    }
    return body
}
