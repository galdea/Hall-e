package app.halle.companion

import android.Manifest
import android.app.AlertDialog
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowAlertDialog
import java.io.IOException
import java.time.*

internal class CaptureGoogle : CalendarHttp {
    val readEvents = mutableListOf<String>()
    val saved = mutableMapOf<String, JSONObject>()
    val invitations = mutableListOf<String>()
    val posts = mutableListOf<Pair<String,String>>()
    var drop = true
    var role = "writer"
    var overlaps = false
    val bookingActions = mutableListOf<Pair<String, JSONObject>>()
    override fun call(path: String, token: String, body: String?): GoogleReply {
        val calendar = JSONObject().put("id","shared/team").put("summary","Team").put("accessRole",role)
        val primary = JSONObject().put("id",token).put("primary",true).put("accessRole","owner")
        return when {
            path.startsWith("users/me/calendarList?") -> GoogleReply(200, JSONObject().put("items",
                JSONArray().put(primary).put(calendar).put(JSONObject().put("id","readonly").put("accessRole","reader"))))
            path == "users/me/calendarList/primary" -> GoogleReply(200,primary)
            path.startsWith("users/me/calendarList/") -> { assertTrue(path.endsWith("shared%2Fteam")); GoogleReply(200,calendar) }
            body != null -> {
                assertEquals("calendars/shared%2Fteam/events?sendUpdates=all",path)
                posts += token to body
                val json = JSONObject(body)
                if (saved.putIfAbsent(json.getString("id"), json) != null) return GoogleReply(409,JSONObject())
                invitations += json.getJSONArray("attendees").objects().map { it.getString("email") }
                if (drop) throw IOException("dropped after acceptance")
                GoogleReply(200,json)
            }
            else -> {
                readEvents += path
                saved[path.substringAfterLast('/')]?.let { GoogleReply(200,it) } ?: GoogleReply(404,JSONObject())
            }
        }
    }
}

internal class FakeGoogleEventActivity : GoogleEventActivity() {
    override fun signedIn() = AccountSession("https://fixture.example.test", "synthetic", "token", Long.MAX_VALUE)
    override fun booking(session: AccountSession) = GoogleBooking(
        availability = { if (capture.overlaps) throw GoogleRejected(R.string.schedule_overlap) },
        account = { path, body ->
            capture.bookingActions += path to JSONObject(body.toString())
            JSONObject().put("state", when (body.getString("action")) {
                "reserve" -> "reserved"
                "commit" -> "committed"
                else -> "cancelled"
            })
        }, ensureOwner = {},
    )
    override fun deviceAccounts() = listOf("first@example.test","second@example.test")
    override fun authorizeOrganizer() { loadTargets("second@example.test") }
    override val api get() = GoogleEventApi(capture)
    override fun refreshAccount(organizer: String) { refreshes += organizer }
    var holdNext = false
    var held: (() -> Unit)? = null
    override fun background(work: () -> Unit) {
        if (holdNext) { held = work; holdNext = false } else work()
    }
    companion object {
        var capture = CaptureGoogle()
        val refreshes = mutableListOf<String>()
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class GoogleEventJourneyTest {
    private fun descendants(v: View): List<View> = listOf(v) + if (v is ViewGroup)
        (0 until v.childCount).flatMap { descendants(v.getChildAt(it)) } else emptyList()

    @Test fun selectedDayToCalendarToCapturedGuestsAndRecovery() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(Manifest.permission.READ_CALENDAR)
        val requested = LocalDate.of(2027, 2, 5)
        FixtureSignedInMainActivity.seed(app)
        val main = Robolectric.buildActivity(FixtureSignedInMainActivity::class.java).create().get()
        val web = descendants(main.window.decorView).filterIsInstance<android.webkit.WebView>().single()
        val webShadow = shadowOf(web)
        webShadow.webViewClient.onPageFinished(web, web.url)
        val native = webShadow.getJavascriptInterface("HallENative") as MainActivity.Bridge
        native.dispatch("createGoogleEvent", """{"date":"2027-02-31"}""")
        assertNull(shadowOf(main).peekNextStartedActivity())
        native.dispatch("createGoogleEvent", JSONObject().put("date", requested.toString()).toString())
        fun click(v: View, name: String) = descendants(v).filterIsInstance<Button>().single { it.text == name }
            .let { assertTrue(it.isEnabled); it.performClick() }
        val intent = shadowOf(main).nextStartedActivity
        assertEquals(GoogleEventActivity::class.java.name,intent.component?.className)
        assertEquals("2027-02-05",intent.getStringExtra("day"))

        FakeGoogleEventActivity.capture = CaptureGoogle()
        FakeGoogleEventActivity.refreshes.clear()
        fun open() = Robolectric.buildActivity(FakeGoogleEventActivity::class.java,intent).setup().get()
        fun select(index: Int) {
            val list = ShadowAlertDialog.getLatestAlertDialog().listView
            list.performItemClick(null,index,index.toLong())
            shadowOf(android.os.Looper.getMainLooper()).idle()
        }
        fun connect(a: FakeGoogleEventActivity) {
            click(a.window.decorView,a.getString(R.string.google_event_choose_account)); select(1)
            click(a.window.decorView,a.getString(R.string.google_event_authorize,"second@example.test"))
        }
        val activity = open()
        connect(activity)
        click(activity.window.decorView,activity.getString(R.string.google_event_choose_calendar)); select(1)
        val fields = descendants(activity.window.decorView).filterIsInstance<EditText>()
        fields[0].setText("Design review")
        fields.last().setText("bad address")
        click(activity.window.decorView,activity.getString(R.string.google_event_submit))
        assertTrue(FakeGoogleEventActivity.capture.posts.isEmpty())
        descendants(activity.window.decorView).filterIsInstance<EditText>().last()
            .setText("guest@example.test, GUEST@example.test, other@example.test")
        FakeGoogleEventActivity.capture.overlaps = true
        click(activity.window.decorView,activity.getString(R.string.google_event_submit))
        assertTrue(FakeGoogleEventActivity.capture.posts.isEmpty())
        assertTrue(FakeGoogleEventActivity.capture.bookingActions.isEmpty())
        assertTrue(descendants(activity.window.decorView).filterIsInstance<TextView>().any { it.text == activity.getString(R.string.schedule_overlap) })
        FakeGoogleEventActivity.capture.overlaps = false
        click(activity.window.decorView,activity.getString(R.string.google_event_submit))
        val capture = FakeGoogleEventActivity.capture
        assertEquals(1,capture.posts.size)
        assertEquals("second@example.test",capture.posts.single().first)
        assertTrue(JSONObject(capture.posts.single().second).getJSONObject("start").getString("dateTime").startsWith("2027-02-05T09:00"))
        assertTrue(descendants(activity.window.decorView).filterIsInstance<TextView>().any { it.text == activity.getString(R.string.google_event_retry) })
        activity.finish()
        val controller = Robolectric.buildActivity(FakeGoogleEventActivity::class.java,intent).setup()
        val restored = controller.get()
        connect(restored)
        restored.holdNext = true
        click(restored.window.decorView,restored.getString(R.string.google_event_retry))
        val state = android.os.Bundle()
        controller.saveInstanceState(state).pause().stop().destroy()
        requireNotNull(restored.held).invoke()
        val rotated = Robolectric.buildActivity(FakeGoogleEventActivity::class.java,intent).create(state).start().resume().get()
        assertTrue(descendants(rotated.window.decorView).filterIsInstance<TextView>().any {
            it.text == rotated.getString(R.string.google_event_confirmed)
        })
        assertFalse(descendants(rotated.window.decorView).filterIsInstance<Button>().any { it.text == rotated.getString(R.string.google_event_submit) })
        assertEquals(1,capture.posts.size)
        assertEquals(listOf("guest@example.test","other@example.test"),capture.invitations)
        assertEquals(listOf("second@example.test"),FakeGoogleEventActivity.refreshes)
        assertEquals(listOf("reserve", "commit"), capture.bookingActions.map { it.second.getString("action") })
        assertEquals(1, capture.bookingActions.map { it.first }.distinct().size)
    }
    @Test fun validatesRolesIdentityDstAndAllDayEnd() {
        val day = LocalDate.parse("2027-03-14")
        val fields = EventFields("Spring",day,day,LocalTime.of(2,30),LocalTime.of(4,0),
            "America/New_York", false, "notes", "ok@example.test")
        assertThrows(IllegalArgumentException::class.java) { fields.payload() }
        val body = fields.copy(allDay=true).payload()
        assertEquals("2027-03-15",body.getJSONObject("end").getString("date"))
        assertFalse(body.getJSONObject("start").has("dateTime"))
        val google = CaptureGoogle()
        val api = GoogleEventApi(google)
        assertThrows(GoogleRejected::class.java) { api.targets("other@example.test","first@example.test") }
        google.role = "reader"
        val request = EventSubmission.new("first@example.test","shared/team",fields.copy(allDay=true))
        for (recovering in listOf(false, true)) {
            val wrongAccount = assertThrows(GoogleRejected::class.java) { api.submit(request, "second@example.test", recovering) }
            assertEquals(R.string.google_event_wrong_identity, wrongAccount.textRes)
        }
        assertTrue(google.readEvents.isEmpty())
        assertThrows(GoogleRejected::class.java) { api.submit(request,request.email,false) }
        assertTrue(google.posts.isEmpty())
    }
}
