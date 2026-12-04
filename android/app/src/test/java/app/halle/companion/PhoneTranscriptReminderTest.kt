package app.halle.companion

import org.junit.Assert.*
import org.junit.Test

/**
 * AICore will not run the recognizer from the background, so a capture stopped with the phone locked waits.
 * The reminder is the only thing that asks for anything after a recording: reopen Hall-e, and it finishes.
 */
class PhoneTranscriptReminderTest {
    @Test fun onlyAWaitingJobWithNoHallEScreenOnTopIsWorthANotification() {
        assertTrue(PhoneTranscriptReminder.needed(listOf("waiting"), visible = false))
        assertTrue(PhoneTranscriptReminder.needed(listOf("synced", "waiting"), visible = false))
        // Hall-e is on screen: recognition is running, so there is nothing to ask for.
        assertFalse(PhoneTranscriptReminder.needed(listOf("waiting"), visible = true))
        // Nothing is waiting on the owner: ready text is the sync job's to send, and failures have their own copy.
        assertFalse(PhoneTranscriptReminder.needed(listOf("ready", "synced", "failed"), visible = false))
        assertFalse(PhoneTranscriptReminder.needed(emptyList(), visible = false))
    }
}
