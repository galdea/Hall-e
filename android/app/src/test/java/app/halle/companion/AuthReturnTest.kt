package app.halle.companion

import android.content.Intent
import android.net.Uri
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * The return link that finishes a browser sign-in without a typed code. Everything here is the
 * validation a phone applies to a URL another app on the device could have sent it.
 */
class AuthReturnTest {
    private val origin = "https://accounts.example.test"
    private val pollToken = "test-poll-token"
    private val ref = browserReturnRef(pollToken)
    private fun pending(token: String = pollToken, service: String = origin) =
        JSONObject().put("origin", service).put("pollToken", token).put("provider", "google")
    private fun link(query: String, host: String = "accounts.example.test",
                     path: String = BROWSER_RETURN_PATH, scheme: String = "https") =
        "$scheme://$host$path?$query"

    @Test fun theRefNamesTheAttemptWithoutCarryingIt() {
        assertEquals(16, ref.length)
        assertTrue(ref, ref.matches(Regex("[A-Za-z0-9_-]{16}")))
        assertFalse(ref in pollToken)
        assertNotEquals(ref, browserReturnRef(pollToken + "x"))
        // Base64url, never the standard alphabet: a '+' or '/' would be re-encoded in a URL.
        assertEquals("47DEQpj8HBSa", browserReturnRef("").take(12))
    }

    @Test fun aVerifiedReturnFromTheAccountServiceCarriesItsCode() {
        assertEquals("12345678", browserReturnCode(link("code=12345678&ref=$ref"), pending()))
        // Parameter order and extra parameters are the service's business, not the phone's.
        assertEquals("12345678", browserReturnCode(link("ref=$ref&code=12345678&state=x"), pending()))
    }

    @Test fun aLinkIsIgnoredWhenThisPhoneStartedNoAttempt() {
        assertNull(browserReturnCode(link("code=12345678&ref=$ref"), null))
        assertNull(browserReturnCode(null, pending()))
        assertNull(browserReturnCode(link("code=12345678&ref=$ref"), JSONObject().put("origin", origin)))
        assertNull(browserReturnCode(link("code=12345678&ref=$ref"), pending(token = "")))
    }

    @Test fun aRefFromAnotherAttemptIsNotThisPhonesCode() {
        assertNull(browserReturnCode(link("code=12345678&ref=$ref"), pending(token = "another-attempt")))
        assertNull(browserReturnCode(link("code=12345678&ref=" + browserReturnRef("another-attempt")), pending()))
        assertNull(browserReturnCode(link("code=12345678"), pending()))
        assertNull(browserReturnCode(link("code=12345678&ref=" + ref.take(15)), pending()))
        assertNull(browserReturnCode(link("code=12345678&ref=$ref&ref=$ref"), pending()))
    }

    @Test fun onlyEightDigitsAreAConfirmationCode() {
        for (code in listOf("1234567", "123456789", "1234567a", "", " 12345678", "12 345678", "१२३४५६७८")) {
            assertNull(code, browserReturnCode(link("code=$code&ref=$ref"), pending()))
        }
        assertNull(browserReturnCode(link("ref=$ref"), pending()))
        assertNull(browserReturnCode(link("code=12345678&code=87654321&ref=$ref"), pending()))
        // Percent-encoding is decoded before the digits are checked.
        assertEquals("12345678", browserReturnCode(link("code=1234567%38&ref=$ref"), pending()))
    }

    @Test fun onlyTheAccountServicesOwnReturnUrlIsAccepted() {
        assertNull(browserReturnCode(link("code=12345678&ref=$ref", host = "evil.example"), pending()))
        assertNull(browserReturnCode(link("code=12345678&ref=$ref", host = "accounts.example.test.evil.example"), pending()))
        assertNull(browserReturnCode(link("code=12345678&ref=$ref", scheme = "http"), pending()))
        assertNull(browserReturnCode(link("code=12345678&ref=$ref", host = "user@accounts.example.test"), pending()))
        assertNull(browserReturnCode("https://accounts.example.test$BROWSER_RETURN_PATH?code=12345678&ref=$ref#x", pending()))
        // The manifest matches by path prefix; the phone matches the path exactly.
        assertNull(browserReturnCode(link("code=12345678&ref=$ref", path = BROWSER_RETURN_PATH + "-evil"), pending()))
        assertNull(browserReturnCode(link("code=12345678&ref=$ref", path = BROWSER_RETURN_PATH + "/x"), pending()))
        assertNull(browserReturnCode(link("code=12345678&ref=$ref", path = "/account/v1/auth/browser/callback"), pending()))
        assertNull(browserReturnCode("not a url", pending()))
    }

    @Test fun theHostIsTheOneThisAttemptWasStartedAgainst() {
        val other = pending(service = "https://other.example.test")
        assertNull(browserReturnCode(link("code=12345678&ref=$ref"), other))
        assertEquals("12345678", browserReturnCode(
            link("code=12345678&ref=$ref", host = "other.example.test"), other))
        // The default port is written either way; a different port is a different service.
        assertEquals("12345678", browserReturnCode(
            link("code=12345678&ref=$ref", host = "accounts.example.test:443"), pending()))
        assertNull(browserReturnCode(link("code=12345678&ref=$ref", host = "accounts.example.test:8443"), pending()))
        assertEquals("12345678", browserReturnCode(
            link("code=12345678&ref=$ref", host = "ACCOUNTS.example.test"), pending()))
    }

    @Test fun onlyTheTwoProvidersOwnSignInPagesMayBeOpened() {
        assertTrue(isApprovedAuthUrl("https://accounts.google.com/o/oauth2/v2/auth?client_id=abc", "google"))
        assertTrue(isApprovedAuthUrl("https://login.microsoftonline.com/common/oauth2/v2.0/authorize?x=1", "microsoft"))
        assertFalse(isApprovedAuthUrl("https://login.microsoftonline.com/common/oauth2/v2.0/authorize", "google"))
        assertFalse(isApprovedAuthUrl("https://accounts.google.com/o/oauth2/v2/auth", "microsoft"))
        assertFalse(isApprovedAuthUrl("https://login.microsoftonline.com/tenant/oauth2/v2.0/authorize", "microsoft"))
        assertFalse(isApprovedAuthUrl("http://login.microsoftonline.com/common/oauth2/v2.0/authorize", "microsoft"))
        assertFalse(isApprovedAuthUrl("https://login.microsoftonline.com:443/common/oauth2/v2.0/authorize", "microsoft"))
        assertFalse(isApprovedAuthUrl("https://user@login.microsoftonline.com/common/oauth2/v2.0/authorize", "microsoft"))
        assertFalse(isApprovedAuthUrl("https://evil.example/common/oauth2/v2.0/authorize", "microsoft"))
        assertFalse(isApprovedAuthUrl("https://accounts.google.com/o/oauth2/v2/auth", "apple"))
    }
}

internal class FixtureAuthReturnActivity : AuthReturnActivity() {
    override fun accountSessions() = FixtureSignedInMainActivity.testSessions(this)
}

/** What the exported return activity does with a link, and what it refuses to do without an attempt. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AuthReturnActivityTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private val pollToken = "test-poll-token"
    private fun link(query: String) =
        Intent(Intent.ACTION_VIEW, Uri.parse("https://accounts.example.test$BROWSER_RETURN_PATH?$query"))
            .setClass(app, FixtureAuthReturnActivity::class.java)

    private fun start(intent: Intent): Pair<AccountSessions, android.content.Intent?> {
        val ctrl = Robolectric.buildActivity(FixtureAuthReturnActivity::class.java, intent).setup()
        val screen = ctrl.get()
        val next = shadowOf(screen).nextStartedActivity
        assertTrue(screen.isFinishing)
        ctrl.destroy()
        return FixtureSignedInMainActivity.testSessions(app) to next
    }

    @Test fun aVerifiedReturnLeavesTheCodeOnTheAttemptAndOpensTheSignInScreen() {
        val sessions = FixtureSignedInMainActivity.testSessions(app)
        sessions.browserPending(JSONObject().put("origin", "https://accounts.example.test")
            .put("pollToken", pollToken).put("provider", "microsoft"))
        val (after, next) = start(link("code=12345678&ref=" + browserReturnRef(pollToken)))
        assertEquals("12345678", after.browserPending()?.optString("returnedCode"))
        assertEquals("microsoft", after.browserPending()?.optString("provider"))
        assertEquals(AccountCalendarActivity::class.java.name, next?.component?.className)
        // Nothing from the link is handed on: the forwarded intent carries no data and no query.
        assertNull(next?.data)
        assertTrue(next?.getBooleanExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, false) == true)
        sessions.browserPending(null)
    }

    @Test fun aLinkForAnotherAttemptOpensNothingBeyondTheAttemptAlreadyRunning() {
        val sessions = FixtureSignedInMainActivity.testSessions(app)
        sessions.browserPending(JSONObject().put("origin", "https://accounts.example.test").put("pollToken", pollToken))
        val (after, next) = start(link("code=12345678&ref=" + browserReturnRef("someone-elses-attempt")))
        assertFalse(after.browserPending()!!.has("returnedCode"))
        assertEquals(AccountCalendarActivity::class.java.name, next?.component?.className)
        sessions.browserPending(null)
    }

    @Test fun withNoAttemptPendingTheLinkDoesNothingAtAll() {
        FixtureSignedInMainActivity.testSessions(app).browserPending(null)
        val (after, next) = start(link("code=12345678&ref=" + browserReturnRef(pollToken)))
        assertNull(after.browserPending())
        assertNull(next)
    }
}
