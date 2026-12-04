package app.halle.companion

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AccountSessionRenewalTest {
    private val app = RuntimeEnvironment.getApplication()
    private fun sessions() = AccountSessions(app, { it.toByteArray() }, { String(it) })
    private val day = 24L * 60 * 60 * 1000

    @Test fun renewalExtendsTheSameLoginAndKeepsItsStamp() {
        val sessions = sessions()
        val now = System.currentTimeMillis()
        val login = AccountSession("https://one.example.test", "user-a", "synthetic-token", now + 3 * day)
        sessions.save(login)
        val stamp = sessions.activeStamp()!!

        assertTrue(sessions.adoptExpiry(login, now + 30 * day))
        assertEquals(now + 30 * day, sessions.current()!!.expiresAt)
        assertEquals(login.token, sessions.current()!!.token)
        assertEquals("Renewal is the same login", stamp, sessions.activeStamp())

        // Never shortened; a later sign-in gets a fresh stamp; signing out leaves none.
        assertFalse(sessions.adoptExpiry(login, now + 10 * day))
        assertEquals(now + 30 * day, sessions.current()!!.expiresAt)
        val other = login.copy(token = "synthetic-token-2", expiresAt = now + 30 * day)
        sessions.save(other)
        assertTrue(stamp != sessions.activeStamp())
        assertTrue(sessions.logout(other, false))
        assertNull(sessions.activeStamp())
    }

    @Test fun aSessionCapturedBeforeRenewalStillPassesSameLoginGuardsAndSignsOut() {
        val sessions = sessions()
        val now = System.currentTimeMillis()
        val held = AccountSession("https://one.example.test", "user-a", "synthetic-token", now + 3 * day)
        sessions.save(held)
        assertTrue(sessions.adoptExpiry(held, now + 30 * day))
        // A screen or sync that captured the session before renewal is still the same login…
        assertEquals(held, sessions.current())
        assertFalse(sessions.current() != held)
        // …and signing out with that older value works.
        assertTrue(sessions.logout(held, false))
        assertNull(sessions.stored())
    }

    @Test fun signingOutWithAValueThatExpiredBeforeRenewalStillQueuesRevocation() {
        val sessions = sessions()
        val now = System.currentTimeMillis()
        val renewed = AccountSession("https://one.example.test", "user-a", "synthetic-token", now + 30 * day)
        sessions.save(renewed)
        val held = renewed.copy(expiresAt = now - 1)  // captured before renewal, past its old expiry
        assertTrue(sessions.logout(held, true))
        val prefs = app.getSharedPreferences("account-sessions-v1", android.content.Context.MODE_PRIVATE)
        val queued = prefs.all.keys.filter { it.startsWith("revoke-") }
        assertEquals(1, queued.size)
        assertTrue(prefs.getString(queued.single(), "")!!.contains("\"expiresAt\":" + (now + 30 * day)))
    }

    @Test fun renewalNeverTouchesAnotherLoginOrAnExpiredOne() {
        val sessions = sessions()
        val now = System.currentTimeMillis()
        val login = AccountSession("https://one.example.test", "user-a", "synthetic-token", now + day)
        sessions.save(login)
        assertFalse(sessions.adoptExpiry(login.copy(token = "stale-token"), now + 30 * day))
        assertFalse(sessions.adoptExpiry(login.copy(userId = "user-b"), now + 30 * day))
        assertEquals(login, sessions.stored())

        val expired = login.copy(token = "expired-token", expiresAt = now - 1)
        sessions.save(expired)
        assertFalse(sessions.adoptExpiry(expired, now + 30 * day))
        assertNull(sessions.current())
    }

    @Test fun refreshFeaturesReportsOnlyALaterExpiry() {
        val now = System.currentTimeMillis()
        val session = AccountSession("https://one.example.test", "user-a", "synthetic-token", now + day)
        fun reply(expiresAt: Long) = { _: String, _: String, _: org.json.JSONObject?, _: ByteArray? ->
            org.json.JSONObject().put("userId", "user-a").put("expiresAt", expiresAt).put("features", org.json.JSONObject()) }
        val same = AccountCalendar(app, session.copy(token = "t-same"))
        same.refreshFeatures(reply(now + day))
        assertEquals(0L, same.renewedUntil)
        val later = AccountCalendar(app, session.copy(token = "t-later"))
        later.refreshFeatures(reply(now + 30 * day))
        assertEquals(now + 30 * day, later.renewedUntil)
    }
}
