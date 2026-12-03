package app.halle.companion

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import java.io.File
import java.time.LocalDate
import java.time.LocalTime

/** Google is captured locally; reservation, publication and conflicts use the real local Worker. */
internal fun exercisePhoneBooking(fixtureFile: File, fixture: JSONObject, origin: String) {
    val owner = AccountSession.from(origin, fixture.getJSONObject("mobile"))
    val organizer = "second@example.test"
    val link = "https://meet.example.test/native-account-interoperability"
    val capture = CaptureGoogle().apply { drop = false }
    val provider = GoogleEventApi(CalendarHttp { path, token, body ->
        capture.call(path, token, body).also { if (body != null) it.json.put("hangoutLink", link) }
    })
    val day = LocalDate.of(2033, 5, 2)
    val fields = EventFields("Phone-created meeting", day, day, LocalTime.of(9, 0),
        LocalTime.of(10, 0), "America/Santiago", false, "", "invitee@example.test")
    val booking = GoogleBooking(availability = {}, account = { path, body ->
        AccountTransport.request(origin, path, "PUT", owner.token, body)
    }, ensureOwner = {})
    val request = EventSubmission.new(organizer, "shared/team", fields)
    booking.send(provider, request, organizer, false)
    booking.send(provider, request, organizer, true)
    val duplicate = EventSubmission.new(organizer, "shared/team", fields.copy(title = "Overlapping meeting"))
    val conflict = assertThrows(GoogleRejected::class.java) { booking.send(provider, duplicate, organizer, false) }
    assertEquals(R.string.schedule_overlap, conflict.textRes)
    assertEquals(listOf("invitee@example.test"), capture.invitations)
    assertEquals(1, capture.posts.size)
    File(fixtureFile.parentFile, "android-booking.json").writeText(
        JSONObject().put("meetingId", request.bookingId).put("link", link).toString())
}
