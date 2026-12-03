package app.halle.companion

import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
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
import java.util.concurrent.TimeUnit

internal class FixtureSignedInMainActivity : MainActivity() {
    override fun accountSessions() = testSessions(this)
    companion object {
        fun testSessions(context: Context) = AccountSessions(context, { it.toByteArray() }, { String(it) })
        fun seed(context: Context): AccountSession {
            val session = AccountSession("https://accounts.example.test", "fixture-owner", "test-only", Long.MAX_VALUE)
            testSessions(context).save(session)
            return session
        }
    }
}

internal class FixtureHallELoginActivity : AccountCalendarActivity() {
    val calls = mutableListOf<String>()
    override fun accountSessions() = FixtureSignedInMainActivity.testSessions(this)
    override fun regularLoginOrigin(): String = "https://accounts.example.test"
    override fun authenticate(origin: String, path: String, body: JSONObject, linked: AccountSession?): JSONObject {
        require(origin == regularLoginOrigin() && linked == null)
        calls += path
        return when (path) {
            "/auth/email/start" -> { require(body.getString("email") == "owner@example.test"); JSONObject().put("challengeId", "test") }
            "/auth/email/verify" -> {
                require(body.getString("code") == "12345678")
                JSONObject().put("userId", "fixture-owner").put("token", "test-only").put("expiresAt", Long.MAX_VALUE).put("email", "owner@example.test")
            }
            "/auth/browser/start" -> JSONObject().put("url", "https://accounts.google.com/o/oauth2/v2/auth?state=fixture").put("pollToken", "test-poll")
            "/auth/browser/finish" -> {
                require(body.getString("pollToken") == "test-poll" && body.getString("confirmationCode") == "12345678")
                JSONObject().put("userId", "fixture-owner").put("token", "test-only").put("expiresAt", Long.MAX_VALUE)
                    .put("email", "fixture@gmail.test")
            }
            else -> error("Unexpected request")
        }
    }
}

internal class FixtureLinkedAccessActivity : GoogleEventAccessActivity() {
    val writes = mutableListOf<String>()
    override fun accountSessions() = FixtureSignedInMainActivity.testSessions(this)
    override fun authorizeLink(email: String) {
        finishLink(email, "test-only", GoogleEventGrants(this).version(email))
    }
    override fun readable(email: String, token: String): List<LinkedCalendar> {
        check(token == "test-only" && email == "team@example.test")
        return listOf(LinkedCalendar(email, "Team"))
    }
    override fun requestRoster(session: AccountSession, method: String, email: String?): JSONObject {
        require(session.userId == "fixture-owner")
        if (method == "PUT") writes += requireNotNull(email)
        return JSONObject().put("emails", JSONArray(writes))
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AccountOnboardingTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private fun views(v: View): List<View> = listOf(v) + if (v is ViewGroup) (0 until v.childCount).flatMap { views(v.getChildAt(it)) } else emptyList()
    private fun drainUntil(check: () -> Boolean) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (!check() && System.nanoTime() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(10)
        }
        assertTrue(check())
    }

    @Test fun firstLaunchRequiresLoginAndEmailCodeLeadsBackToOrbita() {
        val main = Robolectric.buildActivity(FixtureSignedInMainActivity::class.java).create().get()
        val web = views(main.window.decorView).filterIsInstance<WebView>().single()
        val host = shadowOf(web)
        host.webViewClient.onPageFinished(web, web.url)
        val bridge = host.getJavascriptInterface("HallENative") as MainActivity.Bridge
        bridge.dispatch("createGoogleEvent", """{"date":"2027-02-03"}""")
        assertNull(shadowOf(main).nextStartedActivity)
        bridge.dispatch("manageHallEAccount", "{}")
        val signIn = shadowOf(main).nextStartedActivity
        assertTrue(signIn.getBooleanExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, false))
        val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, signIn).setup()
        val login = ctrl.get()
        views(login.window.decorView).filterIsInstance<Button>().single { it.text == "Entrar con correo" }.performClick()
        val start = ShadowAlertDialog.getLatestAlertDialog()
        val inputs = views(start.window!!.decorView).filterIsInstance<EditText>()
        assertEquals(1, inputs.size)
        inputs.single().setText("owner@example.test")
        start.getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        drainUntil { start !== ShadowAlertDialog.getLatestAlertDialog() }
        val verify = ShadowAlertDialog.getLatestAlertDialog()
        views(verify.window!!.decorView).filterIsInstance<EditText>().single().setText("12345678")
        verify.getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        val matching = "Conectar el calendario de owner@example.test"
        drainUntil { views(login.window.decorView).filterIsInstance<Button>().any { it.text == matching } }
        assertNull(shadowOf(login).nextStartedActivity)
        views(login.window.decorView).filterIsInstance<Button>().single { it.text == matching }.performClick()
        val optionalLink = shadowOf(login).nextStartedActivity
        assertEquals(GoogleEventAccessActivity::class.java.name, optionalLink.component?.className)
        assertEquals(login.accountSessions().activeStamp(), optionalLink.getStringExtra(GoogleEventAccessActivity.EXTRA_MATCHING_OWNER))
        assertTrue(login.isFinishing)
        assertEquals(listOf("/auth/email/start", "/auth/email/verify"), login.calls)
        assertEquals("fixture-owner", login.accountSessions().current()?.userId)
        ctrl.pause().stop().destroy()
    }

    @Test fun googleLoginUsesTheConfiguredServiceThenOffersSeparateCalendarConsent() {
        val intent = Intent(app, AccountCalendarActivity::class.java).putExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, true)
        val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
        val login = ctrl.get()
        fun button(label: String) = views(login.window.decorView).filterIsInstance<Button>().single { it.text == label }
        button("Entrar con Google").performClick()
        drainUntil { shadowOf(login).peekNextStartedActivity() != null }
        val browser = shadowOf(login).nextStartedActivity
        assertEquals(Intent.ACTION_VIEW, browser.action)
        assertEquals("accounts.google.com", browser.data?.host)
        ctrl.pause().resume()
        button("Ingresar código de Google").performClick()
        val verify = ShadowAlertDialog.getLatestAlertDialog()
        views(verify.window!!.decorView).filterIsInstance<EditText>().single().setText("12345678")
        verify.getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        drainUntil { views(login.window.decorView).filterIsInstance<Button>().any { it.text == "Ahora no" } }
        assertEquals(listOf("/auth/browser/start", "/auth/browser/finish"), login.calls)
        assertEquals("fixture@gmail.test", login.accountSessions().current()?.email)
        assertNull(shadowOf(login).nextStartedActivity)
        button("Ahora no").performClick()
        assertTrue(login.isFinishing)
        ctrl.pause().stop().destroy()
    }

    @Test fun linkingVerifiesGoogleThenWritesTheHallERosterForOnlyThisOwner() {
        val signed = FixtureSignedInMainActivity.seed(app)
        val ctrl = Robolectric.buildActivity(FixtureLinkedAccessActivity::class.java).setup()
        val links = LinkedGoogleCalendars(app, signed.scope)
        val access = ctrl.get()
        views(access.window.decorView).filterIsInstance<Button>().single { it.text == access.getString(R.string.cal_link_add) }.performClick()
        assertTrue(access.writes.isEmpty())
        val picker = shadowOf(access).nextStartedActivityForResult
        shadowOf(access).receiveResult(picker.intent, android.app.Activity.RESULT_OK,
            Intent().putExtra(android.accounts.AccountManager.KEY_ACCOUNT_TYPE, "com.google")
                .putExtra(android.accounts.AccountManager.KEY_ACCOUNT_NAME, "team@example.test"))
        drainUntil { links.emails().size == 1 }
        assertEquals(listOf("team@example.test"), access.writes)
        assertEquals(listOf("team@example.test"), links.roster())
        assertEquals(listOf("Team"), links.calendars("TEAM@example.test").map { it.name })
        assertTrue(LinkedGoogleCalendars(app, signed.copy(userId="someone-else").scope).emails().isEmpty())
        ctrl.pause().stop().destroy()
    }

    @Test fun readOnlyCalendarCanLinkOnlyAfterTheGooglePrimaryMatches() {
        val data = JSONArray()
            .put(JSONObject().put("id", "owner@example.test").put("primary", true).put("accessRole", "owner"))
            .put(JSONObject().put("id", "shared").put("summary", "Equipo").put("accessRole", "reader"))
        val calendar = GoogleEventApi(CalendarHttp { _, _, body ->
            assertNull(body)
            GoogleReply(200, JSONObject().put("items", data))
        })
        assertThrows(GoogleRejected::class.java) { calendar.readableCalendars("other@example.test", "fixture") }
        assertEquals(listOf("owner@example.test", "shared"),
            calendar.readableCalendars("owner@example.test", "fixture").map { it.id })
        assertEquals(listOf("owner@example.test"), calendar.targets("owner@example.test", "fixture").map { it.id })
    }

    @Test fun anUnverifiedSavedServerCannotConfigureRegularSignIn() {
        val sessions = FixtureSignedInMainActivity.testSessions(app)
        sessions.lastOrigin = "https://unverified.example.test"
        assertNull(sessions.loginOrigin(""))
        assertEquals("https://packaged.example.test", sessions.loginOrigin("https://packaged.example.test"))
        val signed = FixtureSignedInMainActivity.seed(app)
        assertEquals(signed.origin, sessions.loginOrigin(""))
        assertTrue(sessions.logout(signed, false))
        assertEquals(signed.origin, sessions.loginOrigin(""))
    }

    @Test fun remoteRosterChangesClearOnlyTheRetiredOwnersLocalCalendarCache() {
        val owner = FixtureSignedInMainActivity.seed(app)
        val links = LinkedGoogleCalendars(app, owner.scope)
        val first = "one@example.test"
        val added = "two@example.test"
        val remote = "remote@example.test"
        links.link(first, listOf(LinkedCalendar(first, "One")), listOf(first, remote))
        assertEquals(listOf(first), links.emails())
        assertTrue(remote in links.roster().orEmpty())
        val cache = app.getSharedPreferences("orbita-agenda-" + owner.scope, Context.MODE_PRIVATE)
        val other = app.getSharedPreferences("orbita-agenda-" + owner.copy(userId = "other").scope, Context.MODE_PRIVATE)
        assertTrue(cache.edit().putString("events", "first account").commit())
        assertTrue(other.edit().putString("events", "other account").commit())
        links.link(added, listOf(LinkedCalendar(added, "Two")), listOf(added, remote))
        assertEquals(listOf(added), links.emails())
        assertTrue(links.calendars(first).isEmpty())
        assertTrue(cache.all.isEmpty())
        assertEquals("other account", other.getString("events", null))
    }

    @Test fun offlineOrExpiredAccessUsesOnlyThePreviouslyAuthenticatedIdentity() {
        val signed = AccountSession("https://fixture.test", "user", "token", 20)
        assertFalse(loginState(null, 10, false).signedIn)
        assertTrue(loginState(null, 10, false).json().getBoolean("needsSignIn"))
        assertEquals(signed.scope, loginState(signed, 10, false).identity?.scope)
        assertFalse(loginState(signed, 21, false).signedIn)
        assertEquals(signed.scope, loginState(signed, 21, false).identity?.scope)
        assertNull(loginState(signed, 21, true).identity)
    }

    @Test fun notesAndProjectLabelsFollowOnlyTheOwnerWhoConfirmedRecovery() {
        val original = app.getSharedPreferences("halle-local", Context.MODE_PRIVATE)
        original.edit().putString("note:meeting", "previous note").putString("project:meeting", "previous project")
            .putStringSet("projects", setOf("previous project")).commit()
        val first = LocalStore(app, "first-owner")
        val second = LocalStore(app, "other-owner")
        assertEquals("", first.noteFor("meeting"))
        assertTrue(second.projects().isEmpty())
        first.addProject("new label")
        first.saveNote("meeting", "newer note")
        first.importLegacyMetadata()
        assertEquals("newer note", first.noteFor("meeting"))
        assertEquals("previous project", first.projectFor("meeting"))
        assertEquals(listOf("new label", "previous project"), first.projects())
        assertFalse(second.canImportLegacyMetadata())
        assertThrows(IllegalStateException::class.java) { second.importLegacyMetadata() }
        assertEquals("", second.noteFor("meeting"))
        assertNull(second.projectFor("meeting"))
        assertEquals("previous note", original.getString("note:meeting", null))
    }
}
