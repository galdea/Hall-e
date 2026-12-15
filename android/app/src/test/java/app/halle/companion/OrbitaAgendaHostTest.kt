package app.halle.companion

import android.content.Context
import android.content.Intent
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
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
import java.time.Instant
import java.util.UUID
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OrbitaAgendaHostTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private val id = "a307252d-f086-40dd-9a29-7112c81f6481"
    private val date = "2027-03-05"
    private fun views(v: View): List<View> = listOf(v) + if (v is ViewGroup)
        (0 until v.childCount).flatMap { views(v.getChildAt(it)) } else emptyList()
    private fun waitFor(check: () -> Boolean) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(6)
        while (!check() && System.nanoTime() < deadline) { shadowOf(Looper.getMainLooper()).idle(); Thread.sleep(10) }
        assertTrue(check())
    }

    @Test fun privateMeetingIsVisibleWithoutDevicePermissionAndOpensScopedNativeDetails() {
        val session = FixtureSignedInMainActivity.seed(app)
        val row = JSONObject().put("id",id).put("title","Synthetic appointment")
            .put("startAt",date+"T12:00:00Z").put("endAt",date+"T13:00:00Z")
        app.getSharedPreferences("private-calendar-${session.scope}",Context.MODE_PRIVATE).edit()
            .putString("snapshot", JSONArray().put(row).toString()).commit()
        val ctrl = Robolectric.buildActivity(FixtureSignedInMainActivity::class.java).setup()
        try {
            val host = ctrl.get()
            val web = views(host.window.decorView).filterIsInstance<WebView>().single()
            val page = shadowOf(web)
            page.webViewClient.onPageFinished(web, web.url)
            val bridge = page.getJavascriptInterface("HallENative") as MainActivity.Bridge
            waitFor { page.lastEvaluatedJavascript?.contains("account-meeting:$id") == true }
            val output = requireNotNull(page.lastEvaluatedJavascript)
            assertTrue(output.contains("Synthetic appointment"))
            assertTrue(output.contains("\"calendarPermission\":false"))
            assertTrue(output.contains("\"localDiscovery\":"))
            assertTrue(output.contains("\"state\":\"requires_permission\""))
            assertTrue(output.contains("\"canStillRecordLocally\":true"))
            assertTrue(output.contains("\"importsMacTokens\":false"))
            assertNull(shadowOf(host).lastRequestedPermission)
            bridge.dispatch("openAccountMeeting", JSONObject().put("id","account-meeting:$id").toString())
            waitFor { shadowOf(host).peekNextStartedActivity() != null }
            val intent = shadowOf(host).nextStartedActivity
            assertEquals(AccountCalendarActivity::class.java.name, intent.component?.className)
            assertEquals(id, intent.getStringExtra(AccountCalendarActivity.EXTRA_ACCOUNT_MEETING_ID))
            assertEquals(session.scope,intent.getStringExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE))
            assertEquals(host.accountSessions().activeStamp(),intent.getStringExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP))
        } finally { ctrl.pause().stop().destroy() }
    }

    @Test fun offlineCacheRequiresExactOwnerStampRangeGenerationAndExpiryAndNeverEmitsALink() {
        val ranges = listOf(AgendaRange(Instant.parse(date+"T00:00:00Z"),Instant.parse(date+"T23:59:59Z")))
        val range = ranges.single()
        val window = AgendaWindow("login-a","owner-a",2,ranges)
        val entry = JSONObject().put("id","linked-google:mock").put("title","Only for A")
            .put("start",range.start.toString()).put("end",range.end.toString()).put("url","https://example.test/never-from-cache")
        val json = JSONObject().put("events",JSONArray().put(entry)).put("range","${range.start}:${range.end}")
            .put("generation",window.generation).put("stamp",window.stamp).put("readAt",1000L)
        app.getSharedPreferences("orbita-agenda-${window.scope}",Context.MODE_PRIVATE).edit().putString("last",json.toString()).commit()
        val cached = OrbitaGoogleAgenda(app,window).cached(1001L)!!
        assertEquals("stale",cached.state)
        assertFalse(cached.events.single().row().getBoolean("hasMeetingUrl"))
        assertNull(OrbitaGoogleAgenda(app,window).cached(1001L+OrbitaGoogleAgenda.MAX_AGE_MS))
        for (other in listOf(window.copy(stamp="replacement"),window.copy(scope="owner-b"),window.copy(generation=3),
            window.copy(ranges=listOf(range.copy(end=range.end.plusSeconds(1)))))) {
            assertNull(OrbitaGoogleAgenda(app,other).cached(1001L))
        }
    }

    @Test fun orbitaShareBridgeExposesShareLinksSavesMdAndSharesCachedLinkWithoutPublishingLocal() {
        val session = FixtureSignedInMainActivity.seed(app)
        val cal = AccountCalendar(app, session)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", session.userId).put("features", JSONObject()
                .put("transcriptArchive", true)
                .put("shareLinks", true))
        }
        val recId = UUID.randomUUID().toString()
        val shareUrl = "https://notas.example/s/0123456789abcdefghijklmnopqrstuvwxyzABCDEFG"
        cal.shareLinks.create(id, recId, "UTC") { _, _, _, _ ->
            JSONObject().put("shareId", "sh_cached").put("url", shareUrl).put("expiresAt", System.currentTimeMillis() + 86_400_000L)
        }
        val row = JSONObject().put("id", id).put("title", "Reunión de equipo")
            .put("startAt", date + "T12:00:00Z").put("endAt", date + "T13:00:00Z")
            .put("recordings", JSONArray().put(JSONObject()
                .put("id", recId)
                .put("status", "completed")
                .put("transcriptAvailable", true)
                .put("transcript", "Transcripción lista.")))
        app.getSharedPreferences("private-calendar-${session.scope}", Context.MODE_PRIVATE).edit()
            .putString("snapshot", JSONArray().put(row).toString()).commit()
        val localMeeting = MobileMeetingStore(app, personalOwnerScope = session.scope)
            .createDraft("Local solamente", adHoc = true)
        val ctrl = Robolectric.buildActivity(FixtureSignedInMainActivity::class.java).setup()
        try {
            val host = ctrl.get()
            val web = views(host.window.decorView).filterIsInstance<WebView>().single()
            val page = shadowOf(web)
            page.webViewClient.onPageFinished(web, web.url)
            val bridge = page.getJavascriptInterface("HallENative") as MainActivity.Bridge
            waitFor { page.lastEvaluatedJavascript?.contains("\"shareLinks\":true") == true }

            // Local-only meeting must never silently publish or open a share chooser on shareLink.
            bridge.dispatch("shareLink", JSONObject().put("id", localMeeting.id).toString())
            waitFor { page.lastEvaluatedJavascript?.contains("todavía no está en tu cuenta") == true }
            assertNull(shadowOf(host).peekNextStartedActivity())

            // Synced meeting with cached local share link opens ACTION_CHOOSER directly with the URL.
            bridge.dispatch("shareLink", JSONObject().put("id", "account-meeting:$id").toString())
            waitFor { shadowOf(host).peekNextStartedActivity() != null }
            val linkChooser = shadowOf(host).nextStartedActivity
            assertEquals(Intent.ACTION_CHOOSER, linkChooser.action)
            @Suppress("DEPRECATION")
            val linkSend = linkChooser.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
            assertEquals(shareUrl, linkSend?.getStringExtra(Intent.EXTRA_TEXT))

            // saveMarkdown opens ACTION_CREATE_DOCUMENT for the meeting transcript.
            bridge.dispatch("saveMarkdown", JSONObject().put("id", "account-meeting:$id").toString())
            waitFor { shadowOf(host).peekNextStartedActivity() != null }
            val saveIntent = shadowOf(host).nextStartedActivity
            assertEquals(Intent.ACTION_CREATE_DOCUMENT, saveIntent.action)
            assertEquals("text/markdown", saveIntent.type)
        } finally { ctrl.pause().stop().destroy() }
    }
}
