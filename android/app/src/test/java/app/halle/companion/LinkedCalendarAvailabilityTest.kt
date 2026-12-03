package app.halle.companion

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.time.Instant

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class LinkedCalendarAvailabilityTest {
    @Test fun secondVerifiedIdentityBlocksTheFirstAndUnknownGrantsAreNeverTreatedAsAvailable() {
        val app = RuntimeEnvironment.getApplication()
        val owner = AccountSession("https://fixture.test","owner","local-token",Long.MAX_VALUE)
        val accounts = listOf("first@example.test","second@example.test")
        val links = LinkedGoogleCalendars(app, owner.scope)
        for (email in accounts) links.link(email,listOf(LinkedCalendar(email,"Primary")),accounts)
        val start = Instant.parse("2027-04-06T09:00:00Z")
        val end = start.plusSeconds(3600)
        var busy = true
        var refused = false
        var remote = accounts
        var active = owner
        val checked = mutableListOf<String>()
        val http = CalendarHttp { path, token, body ->
            assertNull(body)
            val email = token.removePrefix("token-")
            when {
                path.startsWith("users/me/calendarList?") -> GoogleReply(200, JSONObject().put("items", JSONArray().put(
                    JSONObject().put("primary",true).put("id",email).put("accessRole","owner"))))
                path.startsWith("calendars/") -> {
                    assertTrue(path.startsWith("calendars/" + email.replace("@","%40") + "/events?"))
                    checked += email
                    val rows = JSONArray()
                    if (email == accounts.last()) rows.put(JSONObject().put("id","recurring-instance").put("summary","Work")
                        .put("start",JSONObject().put("dateTime",start.toString())).put("end", JSONObject().put("dateTime",end.toString()))
                        .put("transparency",if (busy) "opaque" else "transparent"))
                    if (email == accounts.last() && refused) GoogleReply(403, JSONObject())
                    else GoogleReply(200, JSONObject().put("timeZone","UTC").put("items",rows))
                }
                else -> error("Unexpected provider request")
            }
        }
        val schedule = LinkedSchedule(app,owner,http,current = { active }, getRoster = { remote },
            getToken = { email -> "token-" + email }, deviceBusy = { _, _ -> false })
        fun submit() = schedule.requireAvailable(start,end,accounts.first(),accounts.first())
        assertEquals(R.string.schedule_overlap,assertThrows(GoogleRejected::class.java) { submit() }.textRes)
        assertEquals(accounts, checked)
        busy = false; submit()
        schedule.requireAvailable(end, end.plusSeconds(60))
        refused = true
        assertEquals(R.string.schedule_check_unavailable,assertThrows(GoogleRejected::class.java) { submit() }.textRes)
        refused = false; remote = accounts + "new-on-mac@example.test"
        checked.clear()
        assertEquals(R.string.schedule_check_unavailable,assertThrows(GoogleRejected::class.java) { submit() }.textRes)
        assertTrue(checked.isEmpty())
        assertTrue(schedule.readForDisplay(start,end).unavailable)
        active = owner.copy(userId = "different")
        assertEquals(R.string.schedule_check_unavailable,assertThrows(GoogleRejected::class.java) { submit() }.textRes)
    }
}
