package app.halle.companion

import android.Manifest
import android.accounts.AccountManager
import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import com.google.android.gms.auth.api.identity.RevokeAccessRequest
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

internal class FakeAccountSettingsActivity : AccountCalendarActivity() {
    override fun accountSessions() = AccountSessions(this, { it.toByteArray() }, { String(it) })
}

internal class FakeGoogleAccessActivity : GoogleEventAccessActivity() {
    override fun accountSessions() = FixtureSignedInMainActivity.testSessions(this)
    override fun requestRoster(session: AccountSession, method: String, email: String?) = JSONObject().put("emails", org.json.JSONArray())
    val requests = mutableListOf<RevokeAccessRequest>()
    var success = false
    override fun revoke(request: RevokeAccessRequest, done: (Boolean) -> Unit) {
        requests += request
        done(success)
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AccountDisconnectTest {
    private fun descendants(v: View): List<View> = listOf(v) + if (v is ViewGroup)
        (0 until v.childCount).flatMap { descendants(v.getChildAt(it)) } else emptyList()

    @Test fun expiredSessionCanSignOutLocallyWithoutAffectingDataOrAnotherIdentity() {
        val app = RuntimeEnvironment.getApplication()
        val sessions = AccountSessions(app, { it.toByteArray() }, { String(it) })
        val first = AccountSession("https://one.example.test", "user-a", "synthetic", 1)
        val fresh = AccountSession("https://two.example.test", "user-b", "synthetic", System.currentTimeMillis() + 60_000)
        val queue = app.getSharedPreferences("private-calendar-" + first.scope, Context.MODE_PRIVATE)
        queue.edit().putString("mutation-one", "save for the same account").commit()
        val calendar = app.getSharedPreferences("google-event-submissions", Context.MODE_PRIVATE)
        calendar.edit().putString("first@example.test", "pending Google event").commit()

        sessions.save(first)
        sessions.browserPending(JSONObject().put("linkedUser", first.userId))
        assertNull(sessions.current())
        assertEquals(first, sessions.stored())
        val screen = Robolectric.buildActivity(FakeAccountSettingsActivity::class.java,
            Intent(app, AccountCalendarActivity::class.java).putExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, true)).setup().get()
        val signOut = descendants(screen.window.decorView).filterIsInstance<Button>().single { it.text == "Cerrar sesión de Hall-e" }
        signOut.performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        shadowOf(android.os.Looper.getMainLooper()).idle()
        assertNull(sessions.stored())
        assertNull(sessions.browserPending())
        val credentials = app.getSharedPreferences("account-sessions-v1", Context.MODE_PRIVATE)
        assertFalse(credentials.all.keys.any { it.startsWith("revoke-") })
        assertEquals("save for the same account", queue.getString("mutation-one", null))
        assertEquals("pending Google event", calendar.getString("first@example.test", null))

        sessions.save(fresh)
        assertFalse(sessions.logout(first, true))
        assertEquals(fresh, sessions.current())
        assertTrue(sessions.logout(fresh, true))
        assertNull(sessions.current())
        assertEquals(1, credentials.all.keys.count { it.startsWith("revoke-") })
    }

    @Test fun aDisconnectedOrganizerCannotSubmitFromAnAlreadyOpenEditor() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(Manifest.permission.READ_CALENDAR)
        FakeGoogleEventActivity.capture = CaptureGoogle()
        val activity = Robolectric.buildActivity(FakeGoogleEventActivity::class.java).setup().get()
        fun button(label: String) = descendants(activity.window.decorView).filterIsInstance<Button>().single { it.text == label }
        fun select(index: Int) {
            ShadowAlertDialog.getLatestAlertDialog().listView.performItemClick(null, index, index.toLong())
            shadowOf(android.os.Looper.getMainLooper()).idle()
        }
        button("Choose Google organizer").performClick(); select(1)
        button("Authorize second@example.test").performClick()
        button("Choose writable calendar").performClick(); select(1)
        val grants = GoogleEventGrants(app)
        grants.beginDisconnect("first@example.test")
        assertTrue(button("Create event and invite guests").isEnabled)
        val attempt = grants.beginDisconnect("SECOND@example.test")
        grants.confirmDisconnect("second@example.test", attempt)
        descendants(activity.window.decorView).filterIsInstance<android.widget.EditText>().first().setText("Stale editor")
        button("Create event and invite guests").performClick()
        assertTrue(FakeGoogleEventActivity.capture.posts.isEmpty())
        assertTrue(button("Authorize second@example.test").isEnabled)
    }

    @Test fun settingsDisconnectsOnlySelectedGoogleScopesAndCanRetryOffline() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).denyPermissions(Manifest.permission.READ_CALENDAR)
        FixtureSignedInMainActivity.seed(app)
        val main = Robolectric.buildActivity(FixtureSignedInMainActivity::class.java).create().get()
        val web = descendants(main.window.decorView).filterIsInstance<android.webkit.WebView>().single()
        val host = shadowOf(web)
        host.webViewClient.onPageFinished(web, web.url)
        val native = host.getJavascriptInterface("HallENative") as MainActivity.Bridge
        native.dispatch("manageHallEAccount", "{}")
        val halle = shadowOf(main).nextStartedActivity
        assertEquals(AccountCalendarActivity::class.java.name, halle.component?.className)
        assertTrue(halle.getBooleanExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, false))
        native.dispatch("manageGoogleEventAccess", "{}")
        val intent = shadowOf(main).nextStartedActivity
        assertEquals(GoogleEventAccessActivity::class.java.name, intent.component?.className)
        val ctrl = Robolectric.buildActivity(FakeGoogleAccessActivity::class.java, intent).setup()
        val activity = ctrl.get()
        fun button(id: Int) = descendants(activity.window.decorView).filterIsInstance<Button>()
            .single { it.text == activity.getString(id) }
        val selected = "second@example.test"
        val grants = GoogleEventGrants(app)
        val journal = app.getSharedPreferences("google-event-submissions", Context.MODE_PRIVATE)
        journal.edit().putString(selected, "unconfirmed event").commit()
        button(R.string.google_event_choose_account).performClick()
        val picker = shadowOf(activity).nextStartedActivityForResult
        shadowOf(activity).receiveResult(picker.intent, Activity.RESULT_OK,
            Intent().putExtra(AccountManager.KEY_ACCOUNT_TYPE, "com.google").putExtra(AccountManager.KEY_ACCOUNT_NAME, selected))
        button(R.string.google_access_disconnect).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(AlertDialog.BUTTON_NEGATIVE).performClick()
        assertTrue(activity.requests.isEmpty())
        fun confirm() {
            button(R.string.google_access_disconnect).performClick()
            ShadowAlertDialog.getLatestAlertDialog().getButton(AlertDialog.BUTTON_POSITIVE).performClick()
            shadowOf(android.os.Looper.getMainLooper()).idle()
        }
        confirm()
        val sent = activity.requests.single()
        assertEquals(selected, sent.account.name)
        assertEquals("com.google", sent.account.type)
        assertEquals(GoogleEventGrants.scopes.toSet(), sent.scopes.map { it.scopeUri }.toSet())
        assertTrue(grants.disconnectPending(selected))
        assertFalse(grants.disconnectPending("first@example.test"))
        assertEquals(0L, grants.version("first@example.test"))
        activity.success = true
        confirm()
        assertFalse(grants.disconnectPending(selected))
        assertTrue(descendants(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text == activity.getString(R.string.google_access_success, selected)
        })
        assertEquals("unconfirmed event", journal.getString(selected, null))
    }
}
