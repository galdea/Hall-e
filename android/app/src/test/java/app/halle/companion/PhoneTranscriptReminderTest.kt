package app.halle.companion

import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Robolectric
import org.robolectric.Shadows.shadowOf
import android.os.Looper
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger

internal class NotificationRetryActivity : MainActivity() {
    override fun accountSessions() = FixtureSignedInMainActivity.testSessions(this)
    override fun schedulePhoneTranscriptRetry() { kicks.incrementAndGet() }
    companion object { val kicks = AtomicInteger() }
}

/**
 * AICore will not run the recognizer from the background, so a capture stopped with the phone locked waits.
 * The reminder is the only thing that asks for anything after a recording: reopen Imba-Context, and it finishes.
 */
@RunWith(RobolectricTestRunner::class)
class PhoneTranscriptReminderTest {
    @Test fun missingSpeechPermissionKeepsTheExactFailureUntilGrantedAndRejectsStaleAccount() {
        val app = RuntimeEnvironment.getApplication()
        val sessions = AccountSessions(app, { it.toByteArray() }, { String(it) })
        val owner = AccountSession("https://example.test", UUID.randomUUID().toString(), "synthetic", System.currentTimeMillis() + 600_000)
        sessions.save(owner)
        val cal = AccountCalendar(app, owner)
        val id = UUID.randomUUID().toString()
        assertTrue(cal.phoneTranscripts.enqueue(id, UUID.randomUUID().toString(), personal = true, onDeviceOnly = true))
        cal.phoneTranscripts.markDirectFallback(id)
        cal.phoneTranscripts.fail(id, "speech_permission")
        val failure = requireNotNull(cal.phoneTranscripts.notificationFailure(id))
        val intent = PhoneTranscriptReminder.retryIntent(app, PhoneTranscriptReminder.Target(id, true, failure, true), requireNotNull(sessions.activeStamp()))
        assertEquals("speech_permission", PhoneTranscriptReminder.retryProblem(intent, sessions, cal))
        var kicked = 0
        assertFalse(PhoneTranscriptReminder.retryFromIntent(intent, sessions, cal, false) { kicked++ })
        assertEquals("failed", cal.phoneTranscripts.state(id)?.optString("phase"))
        assertTrue(PhoneTranscriptReminder.retryFromIntent(intent, sessions, cal, true) { kicked++ })
        assertEquals(1, kicked)
        assertTrue(cal.phoneTranscripts.state(id)?.optBoolean("onDeviceOnly") == true)
        assertTrue(cal.phoneTranscripts.state(id)?.optBoolean("directFallback") == true)
        cal.phoneTranscripts.fail(id, "speech_permission")
        assertFalse(PhoneTranscriptReminder.retryFromIntent(intent, sessions, cal, true) { kicked++ })
        val newer = requireNotNull(cal.phoneTranscripts.notificationFailure(id))
        val staleAccount = PhoneTranscriptReminder.retryIntent(app, PhoneTranscriptReminder.Target(id, true, newer, true), requireNotNull(sessions.activeStamp()))
        sessions.save(owner.copy(userId = UUID.randomUUID().toString(), token = "different"))
        assertNull(PhoneTranscriptReminder.retryProblem(staleAccount, sessions, cal))
        assertFalse(PhoneTranscriptReminder.retryFromIntent(staleAccount, sessions, cal, true) { kicked++ })
        assertEquals(1, kicked)
    }
    @Test fun onlyAWaitingJobWithNoHallEScreenOnTopIsWorthANotification() {
        assertTrue(PhoneTranscriptReminder.needed(listOf("waiting"), visible = false))
        assertTrue(PhoneTranscriptReminder.needed(listOf("synced", "waiting"), visible = false))
        // Imba-Context is on screen: recognition is running, so there is nothing to ask for.
        assertFalse(PhoneTranscriptReminder.needed(listOf("waiting"), visible = true))
        // Nothing is waiting on the owner: ready text is the sync job's to send, and failures have their own copy.
        assertFalse(PhoneTranscriptReminder.needed(listOf("ready", "synced", "failed"), visible = false))
        assertFalse(PhoneTranscriptReminder.needed(emptyList(), visible = false))
    }

    @Test fun failureTakesPriorityAndTapRetriesOnlyTheOriginalActiveAccount() {
        val app = RuntimeEnvironment.getApplication()
        val sessions = AccountSessions(app, { it.toByteArray() }, { String(it) })
        val owner = AccountSession("https://example.test", UUID.randomUUID().toString(), "owner-token", System.currentTimeMillis() + 600_000)
        sessions.save(owner)
        val cal = AccountCalendar(app, owner)
        val id = UUID.randomUUID().toString()
        val meeting = UUID.randomUUID().toString()
        assertTrue(cal.phoneTranscripts.enqueue(id, meeting, personal = true, onDeviceOnly = true))
        cal.phoneTranscripts.recordDirectAttempt(id)
        cal.phoneTranscripts.markDirectFallback(id)
        cal.phoneTranscripts.fail(id, "model")
        val firstFailure = requireNotNull(cal.phoneTranscripts.state(id)?.optString("failureId"))
        cal.phoneTranscripts.fail(id, "model")
        assertEquals(firstFailure, cal.phoneTranscripts.state(id)?.optString("failureId"))
        val target = requireNotNull(PhoneTranscriptReminder.target(listOf(
            PhoneTranscriptReminder.Target("waiting", false), PhoneTranscriptReminder.Target(id, true, firstFailure)), false))
        assertTrue(target.retry)
        assertEquals(id, target.id)
        assertNull(PhoneTranscriptReminder.target(listOf(target), true))
        val intent = PhoneTranscriptReminder.retryIntent(app, target, requireNotNull(sessions.activeStamp()))
        var kicks = 0
        assertTrue(PhoneTranscriptReminder.retryFromIntent(intent, sessions, cal) { kicks++ })
        assertEquals(1, kicks)
        assertEquals("waiting", cal.phoneTranscripts.state(id)?.optString("phase"))
        assertTrue(cal.phoneTranscripts.state(id)?.optBoolean("onDeviceOnly") == true)
        assertTrue(cal.phoneTranscripts.state(id)?.optBoolean("directFallback") == true)
        assertEquals(1, cal.phoneTranscripts.state(id)?.optInt("directAttempts"))
        assertFalse(PhoneTranscriptReminder.retryFromIntent(intent, sessions, cal) { kicks++ })
        cal.phoneTranscripts.fail(id, "model")
        assertNotEquals(firstFailure, cal.phoneTranscripts.state(id)?.optString("failureId"))
        assertFalse(PhoneTranscriptReminder.retryFromIntent(intent, sessions, cal) { kicks++ })
        assertEquals("failed", cal.phoneTranscripts.state(id)?.optString("phase"))
        sessions.save(owner.copy(userId = UUID.randomUUID().toString(), token = "other-token"))
        assertFalse(PhoneTranscriptReminder.retryFromIntent(intent, sessions, cal) { kicks++ })
        assertEquals("failed", cal.phoneTranscripts.state(id)?.optString("phase"))
        assertEquals(1, kicks)
    }

    @Test fun notificationLaunchRetriesThroughTheNormalActivityEntry() {
        val app = RuntimeEnvironment.getApplication()
        val owner = FixtureSignedInMainActivity.seed(app)
        val sessions = FixtureSignedInMainActivity.testSessions(app)
        val cal = AccountCalendar(app, owner)
        val id = UUID.randomUUID().toString()
        assertTrue(cal.phoneTranscripts.enqueue(id, UUID.randomUUID().toString(), personal = true, onDeviceOnly = true))
        cal.phoneTranscripts.fail(id, "model")
        NotificationRetryActivity.kicks.set(0)
        val intent = PhoneTranscriptReminder.retryIntent(app, PhoneTranscriptReminder.Target(id, true, requireNotNull(cal.phoneTranscripts.notificationFailure(id))),
            requireNotNull(sessions.activeStamp())).setClass(app, NotificationRetryActivity::class.java)
        val controller = Robolectric.buildActivity(NotificationRetryActivity::class.java, intent).create()
        val deadline = System.nanoTime() + 15_000_000_000L
        while (NotificationRetryActivity.kicks.get() == 0 && System.nanoTime() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(10)
        }
        assertEquals(1, NotificationRetryActivity.kicks.get())
        assertEquals("waiting", cal.phoneTranscripts.state(id)?.optString("phase"))
        assertTrue(cal.phoneTranscripts.state(id)?.optBoolean("onDeviceOnly") == true)
        controller.destroy()
    }
}
