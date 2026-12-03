package app.halle.companion

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset

class OrbitaAgendaRowsTest {
    private val start = Instant.parse("2027-03-04T23:30:00Z")
    private val end = Instant.parse("2027-03-05T00:00:00Z")
    private val owner = "organizer@example.test"
    private fun appointment() = JSONObject().put("id", "mock-id").put("title", "Revisión")
        .put("startAt", start.toString()).put("endAt", end.toString()).put("meetingUrl", "https://meet.example.test/room")
    private fun direct(id: String, uid: String?, account: String? = owner) =
        LinkedOccurrence(linkedEventKey("cal", id), "Revisión", start, end, null, null, null, true, null, uid, account)
    private fun phone(uid: String?, account: String? = owner) =
        MeetingOccurrence(5, 9, start.toEpochMilli(), end.toEpochMilli(), "Revisión", null, false, false,
            false, null, "Agenda", iCalUid = uid, organizer = account)

    @Test fun midnightEndsOnPreviousDayAndSourceStatusAndPendingAreExplicit() {
        val source = appointment()
        val row = accountAppointment(source, null, ZoneOffset.UTC)!!
        assertEquals("confirmed", row.row.getString("syncState"))
        assertEquals("2027-03-04", row.row.getString("endDate"))
        assertEquals("23:30", row.row.getString("time"))
        assertEquals("https://meet.example.test/room", row.link)
        assertFalse(row.row.toString().contains("meet.example"))
        assertEquals("pending", accountAppointment(source, JSONObject(), ZoneOffset.UTC)!!.row.getString("syncState"))
        assertEquals("conflict", accountAppointment(source, JSONObject().put("problem","overlap"), ZoneOffset.UTC)!!.row.getString("syncState"))
        source.put("meetingUrl", "javascript:alert(1)")
        assertFalse(accountAppointment(source, null, ZoneOffset.UTC)!!.row.getBoolean("hasMeetingUrl"))
        source.put("googleBooking", JSONObject().put("busy", false))
        assertNotNull(accountAppointment(source, null, ZoneOffset.UTC))
        source.getJSONObject("googleBooking").put("status","cancelled")
        assertNull(accountAppointment(source, null, ZoneOffset.UTC))
    }

    @Test fun matchesOnlyVerifiedMirrorOrExactUidOrganizerAndOccurrence() {
        val source = appointment().put("googleBooking", JSONObject().put("calendarId","cal").put("eventId","a").put("marker","saved"))
        val appointment = accountAppointment(source, null, ZoneOffset.UTC)!!
        val verified = direct("a", "uid").copy(booking = "saved")
        val other = direct("b", "different-uid").copy(booking = "saved")
        val attendeeCopy = direct("attendee", "uid", owner.uppercase())
        val otherOwner = direct("other-owner", "uid", "different@example.test")
        val otherTime = direct("later", "uid").copy(start = start.plusSeconds(50))
        val unknown = direct("unknown", null)
        val provider = combineAgenda(listOf(appointment), listOf(verified, other, attendeeCopy, otherOwner, otherTime, unknown), listOf(phone("uid")))
        assertTrue(provider.device.isEmpty())
        assertEquals(listOf(other, otherOwner, otherTime, unknown), provider.google)
        val phoneWins = combineAgenda(emptyList(), listOf(verified, unknown), listOf(phone("uid")))
        assertEquals(listOf(phone("uid")), phoneWins.device)
        assertEquals(listOf(unknown), phoneWins.google)
    }

    @Test fun deviceGoogleCalendarsBelongToTheLinkedPrincipalEvenWhenCalendarOwnerIsDifferent() {
        val first = DeviceCalendarOwner("hall-e-a", setOf("first@workspace.test"))
        val second = DeviceCalendarOwner("hall-e-b", setOf("second@example.test"))
        val google = CalendarChoice(12, "Shared calendar", "FIRST@workspace.test", "second@example.test", 0, "com.google")
        assertTrue(first.includes(google))
        assertFalse(second.includes(google))
        val cached = phone("uid").copy(deviceGoogleAccount = google.account)
        assertTrue(first.includes(cached))
        assertFalse(second.includes(cached))
        assertFalse(first.copy(google = emptySet()).includes(cached))
        assertTrue(second.includes(google.copy(accountType = "LOCAL")))
    }

    @Test fun allDayMatchesByCalendarDateAndDistantMonthDoesNotRequestAllIntermediateEvents() {
        val zone = ZoneId.of("America/Santiago")
        val date = LocalDate.parse("2027-04-12")
        val localStart = date.atStartOfDay(zone).toInstant()
        val deviceStart = date.atStartOfDay(ZoneOffset.UTC).toInstant()
        val phone = phone("all-day").copy(allDay = true, beginMillis = deviceStart.toEpochMilli())
        val google = direct("day","all-day").copy(start = localStart, allDayStart = date.toString())
        assertEquals(phone.agendaInstance(), google.agendaInstance())
        val ranges = agendaRanges(date, date.minusYears(2), zone)
        assertEquals(2, ranges.size)
        assertTrue(ranges[1].end < ranges[0].start)
        assertEquals(1, agendaRanges(date, date, zone).size)
    }
}
