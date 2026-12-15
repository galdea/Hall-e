package app.halle.companion

import org.junit.Assert.*
import org.junit.Test

class QuietRecordingReminderTest {
    @Test fun remindsOnlyAfterContinuousQuietAndCanRearm() {
        val reminder = QuietRecordingReminder()
        assertFalse(reminder.sample(0, 0))
        assertFalse(reminder.sample(19_999, 0))
        assertTrue(reminder.sample(20_000, 0))
        assertFalse(reminder.sample(25_000, 0))
        assertFalse(reminder.sample(26_000, 500))
        assertFalse(reminder.sample(27_000, 0))
        assertTrue(reminder.sample(47_000, 0))
    }

    @Test fun unavailableAudioCannotBeMistakenForSilence() {
        val reminder = QuietRecordingReminder()
        assertFalse(reminder.sample(0, 0))
        assertFalse(reminder.sample(19_000, null))
        assertFalse(reminder.sample(22_000, 0))
        assertFalse(reminder.sample(41_999, 0))
        assertTrue(reminder.sample(42_000, 0))
    }
}
