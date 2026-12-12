package app.halle.companion

import android.app.Activity
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.ArrayDeque

/**
 * Moving between Imba-Context's own screens pauses one Activity before resuming the next. Recognition of a long
 * meeting must survive that gap; only really leaving the app stops it.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PhoneRecognitionGraceTest {
    private val pending = ArrayDeque<Pair<Long, () -> Boolean>>()
    private val original = PhoneRecognition.schedule

    private fun activity(): Activity = Robolectric.buildActivity(Activity::class.java).setup().get()

    @After fun restore() {
        PhoneRecognition.schedule = original
        pending.clear()
    }

    private fun captureGracePeriods() {
        PhoneRecognition.schedule = { delay, action -> pending.add(delay to action) }
    }

    @Test fun navigatingBetweenHallEScreensKeepsRecognitionAlive() {
        captureGracePeriods()
        val main = activity()
        PhoneRecognition.enter(main)
        assertTrue(PhoneRecognition.onScreen())

        PhoneRecognition.leave(main)
        // Nothing is cancelled on the spot: a grace period is scheduled instead.
        assertFalse(PhoneRecognition.onScreen())
        val (delay, expire) = pending.removeFirst()
        assertEquals(PhoneRecognition.graceMillis, delay)

        // The calendar screen resumes inside the grace period, so the queued cancellation must do nothing.
        val calendar = activity()
        PhoneRecognition.enter(calendar)
        assertFalse("Recognition survives in-app navigation", expire())
        assertTrue(PhoneRecognition.onScreen())

        // Leaving Imba-Context for good still stops it, once its own grace period runs out.
        PhoneRecognition.leave(calendar)
        assertTrue(pending.removeFirst().second())
    }

    @Test fun aSupersededDepartureCancelsNothing() {
        captureGracePeriods()
        val first = activity()
        PhoneRecognition.enter(first)
        PhoneRecognition.leave(first)
        val stale = pending.removeFirst().second

        val second = activity()
        PhoneRecognition.enter(second)
        PhoneRecognition.leave(second)
        val current = pending.removeFirst().second

        assertFalse("An expired departure the app has moved past cancels nothing", stale())
        assertTrue("The latest departure is the one that counts", current())
    }
}
