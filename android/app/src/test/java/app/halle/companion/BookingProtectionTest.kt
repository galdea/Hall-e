package app.halle.companion

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.IOException
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime

class BookingProtectionTest {
    private val start = Instant.parse("2027-04-06T09:00:00Z")
    private val end = Instant.parse("2027-04-06T10:00:00Z")
    private val day = LocalDate.parse("2027-04-06")

    @Test fun explicitOverlapRequiresCapabilityAndDoesNotSuppressUnavailableCalendars() {
        val initial = EventSubmission.new("owner@example.test", "shared/team", EventFields("Test", day, day,
            LocalTime.of(9,0), LocalTime.of(10,0), "UTC", false, "", "guest@example.test"))
        val accepted = initial.confirmingConflict()
        assertNotEquals(initial.id, accepted.id)
        assertNotEquals(initial.bookingId, accepted.bookingId)
        assertEquals(accepted, EventSubmission.decode(accepted.encode()))
        val provider = CaptureGoogle().apply { drop = false }
        val calls = mutableListOf<String>()
        val account = { _: String, body: JSONObject ->
            calls += body.getString("action")
            if (body.getString("action") == "reserve") {
                assertTrue(body.getBoolean("acceptScheduleConflict"))
                JSONObject().put("state", "reserved")
            } else JSONObject().put("state", "committed")
        }
        val unavailable = GoogleBooking({ throw GoogleRejected(R.string.schedule_check_unavailable) }, account, {}, { true })
        assertThrows(GoogleRejected::class.java) { unavailable.send(GoogleEventApi(provider), accepted, accepted.email, false) }
        assertTrue(calls.isEmpty())
        val oldService = GoogleBooking({ throw GoogleRejected(R.string.schedule_overlap) }, account, {}, { false })
        assertThrows(GoogleRejected::class.java) { oldService.send(GoogleEventApi(provider), accepted, accepted.email, false) }
        assertTrue(calls.isEmpty())
        val supported = GoogleBooking({ throw GoogleRejected(R.string.schedule_overlap) }, account, {}, { true })
        supported.send(GoogleEventApi(provider), accepted, accepted.email, false)
        assertEquals(listOf("reserve", "commit"), calls)
        assertEquals(1, provider.posts.size)
    }

    @Test fun expandedProviderAgendaIncludesRecurringBusyAndHidesFreeCancelledAndDeclinedFromAvailability() {
        val pages = mutableListOf<String>()
        fun row(id: String) = JSONObject().put("id", id).put("summary", id)
            .put("start", JSONObject().put("dateTime", start.toString())).put("end", JSONObject().put("dateTime", end.toString()))
        val http = CalendarHttp { path, token, body ->
            assertEquals("opaque-reader", token); assertNull(body)
            assertTrue(path.contains("singleEvents=true")); assertTrue(path.contains("timeMin=")); assertTrue(path.contains("timeMax="))
            pages += path
            val events = JSONArray()
            val result = JSONObject().put("timeZone", "America/Santiago").put("items", events)
            if (path.contains("pageToken=")) {
                events.put(row("all-day").put("start", JSONObject().put("date", "2027-04-06")).put("end", JSONObject().put("date","2027-04-07")))
            } else {
                result.put("nextPageToken", "next-1")
                events.put(row("recurring-instance").put("recurringEventId", "series"))
                events.put(row("out-of-office").put("transparency","transparent"))
                events.put(row("cancelled").put("status", "cancelled"))
                events.put(row("declined").put("attendees", JSONArray().put(JSONObject().put("self", true).put("responseStatus","declined"))))
            }
            GoogleReply(200, result)
        }
        val result = LinkedSchedule.events(http, "one/private", "opaque-reader", start, end)
        assertEquals(2, pages.size)
        assertEquals(setOf("recurring-instance", "all-day"), result.filter { it.busy }.map { it.title }.toSet())
        assertEquals(listOf("out-of-office"), result.filterNot { it.busy }.map { it.title })
        assertEquals("2027-04-06",result.last().allDayEnd)
        assertThrows(IllegalStateException::class.java) {
            LinkedSchedule.events(CalendarHttp { _, _, _ -> GoogleReply(403,JSONObject()) }, "private", "reader", start, end)
        }
    }

    @Test fun serverCollisionSendsNoInvitationAndRecoveryNeverReleasesAnEarlierAmbiguousReservation() {
        val request = EventSubmission.new("owner@example.test", "shared/team", EventFields("Test", day, day, LocalTime.of(9,0),
            LocalTime.of(10,0), "UTC", false, "", "guest@example.test"))
        val provider = CaptureGoogle()
        val calls = mutableListOf<String>()
        val booking = GoogleBooking({}, { _, body ->
            calls += body.getString("action")
            throw AccountHttpError(409, "schedule_conflict")
        }, {})
        assertEquals(R.string.schedule_overlap, assertThrows(GoogleRejected::class.java) {
            booking.send(GoogleEventApi(provider), request, request.email, false)
        }.textRes)
        assertEquals(listOf("reserve"), calls)
        assertTrue(provider.posts.isEmpty())
        assertTrue(provider.invitations.isEmpty())

        calls.clear()
        val recovery = GoogleBooking({}, { _, body ->
            calls += body.getString("action")
            assertEquals(request.id, body.getString("googleEventId"))
            JSONObject().put("state", "reserved")
        }, {})
        val deniedOnRetry = CalendarHttp { path, token, bytes -> if (bytes != null)
            GoogleReply(403, JSONObject()) else provider.call(path, token, null) }
        assertThrows(GoogleRejected::class.java) { recovery.send(GoogleEventApi(deniedOnRetry), request, request.email, true) }
        assertEquals(listOf("reserve"), calls)
    }

    @Test fun queuedPrivateCreateStaysPendingOnAnOlderServiceAndRechecksProvidersBeforeItCanBeSent() {
        val id = java.util.UUID.randomUUID().toString()
        val other = java.util.UUID.randomUUID().toString()
        val store = MemoryCalendarStorage()
        val session = AccountSession("https://fixture.test", "user-a", "tok", Long.MAX_VALUE)
        var checks = 0
        val agenda = AccountCalendar(session, store, null, recoverAudio = {}, checkAvailability = { from, until ->
            checks++
            assertEquals(start, from); assertEquals(end, until)
            throw GoogleRejected(R.string.schedule_overlap)
        })
        agenda.stage(id, "Phone booking", start, end, 0, false, meetingUrl = "https://meet.example.test/room")
        assertThrows(IllegalStateException::class.java) { agenda.stage(other, "Same time", start, end, 0, false) }
        agenda.stage(other, "Adjacent", end, end.plusSeconds(60), 0, false)
        agenda.discard(other)
        val sent = mutableListOf<String>()
        var hasGate = false
        val remote = { path: String, method: String, _: JSONObject?, _: ByteArray? ->
            if (method == "PUT") sent += path
            if (path == "/auth/session") JSONObject().put("features",JSONObject().put("scheduleProtection",hasGate))
            else JSONObject().put("meetings",JSONArray())
        }
        assertThrows(IOException::class.java) { agenda.sync(remote) }
        assertTrue(agenda.pending(id)!!.getBoolean("scheduleBlocked")); assertEquals(0, checks); assertTrue(sent.isEmpty())
        hasGate = true
        agenda.sync(remote)
        assertEquals("schedule_conflict", agenda.pending(id)!!.getString("problem"))
        assertEquals(1, checks); assertTrue(sent.isEmpty())
        assertEquals("https://meet.example.test/room", meetingRequest(agenda.pending(id)!!).getString("meetingUrl"))
    }

    @Test fun observedUpdatesRequireTheExpectedProviderIdentityMarkerAndNewerVersion() {
        val ref = JSONObject().put("eventId", "event").put("marker", "private-marker").put("account","me@example.test")
            .put("calendarId", "calendar").put("updatedAt", "2027-04-01T00:00:00Z")
        val previous = JSONObject().put("title","old")
        val event = JSONObject().put("id","event").put("summary","Updated").put("status","confirmed")
            .put("updated","2027-04-02T00:00:00Z").put("transparency","transparent").put("hangoutLink","https://meet.google.com/test")
            .put("extendedProperties", JSONObject().put("private", JSONObject().put("halleRequest", "private-marker")))
            .put("start", JSONObject().put("dateTime",start.toString())).put("end", JSONObject().put("dateTime",end.toString()))
        val update = requireNotNull(googleObservation(ref, event, previous))
        assertFalse(update.getBoolean("busy")); assertEquals("https://meet.google.com/test", update.getString("meetingUrl"))
        assertEquals("observe", update.getString("action"))
        event.put("extendedProperties",JSONObject()); assertNull(googleObservation(ref,event,previous))
        event.put("status","cancelled"); assertEquals("cancelled", googleObservation(ref,event,previous)?.getString("status"))
        event.put("updated","2027-03-01T00:00:00Z"); assertNull(googleObservation(ref,event,previous))
        event.put("id","someone-elses"); assertNull(googleObservation(ref,event,previous))
    }
}
