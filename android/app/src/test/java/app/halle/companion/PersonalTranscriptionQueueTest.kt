package app.halle.companion

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.util.UUID

class PersonalTranscriptionQueueTest {
    private val id = UUID.randomUUID().toString()
    private val recording = MobileMeeting(id, "Review", null, 10_000, null, null, null, null,
        MobileMeetingStatus.RECORDED, "$id.m4a", 10_000, null, 3000, null, adHoc = true)

    @Test fun autoUploadNeedsTheSameCaptureTimeOptInAndKeepsTheOriginalDestinationOnRetry() {
        val storage = MemoryCalendarStorage()
        val queue = PersonalTranscriptionQueue("alice", storage)
        val other = PersonalTranscriptionQueue("bob", MemoryCalendarStorage())
        assertNull(queue.consent())
        queue.setDefault("deepgram")
        val consent = requireNotNull(queue.consent())
        other.setDefault("speechmatics")
        val own = recording.copy(transcriptionConsent = consent.id)
        assertFalse(other.enqueue(own, "deepgram", consent.id))
        assertFalse(queue.enqueue(recording, "deepgram", consent.id))
        assertThrows(IllegalArgumentException::class.java) {
            queue.enqueue(own.copy(shortDecisionPending = true), "deepgram", consent.id)
        }
        assertTrue(queue.enqueue(own, "deepgram", consent.id))
        val first = JSONObject(storage.getString("audio-$id")!!)
        assertTrue(first.getBoolean("personal"))
        assertEquals("deepgram", first.getString("provider"))
        val edit = JSONObject(storage.getString("edit-" + first.getString("meeting"))!!)
        assertEquals(recording.title, edit.getString("title"))
        assertEquals("1970-01-01T00:00:13Z", edit.getString("endAt"))
        first.put("nextPart", 4)
        storage.commit(mapOf("audio-$id" to first.toString()))
        assertFalse(PersonalTranscriptionQueue("alice", storage).enqueue(own, "deepgram", consent.id))
        assertEquals(4, JSONObject(storage.getString("audio-$id")!!).getInt("nextPart"))
        assertEquals(1, storage.keys("edit-").size)
        queue.setDefault(null)
        assertFalse(queue.enqueue(own, "deepgram", consent.id))
        queue.setDefault("deepgram")
        assertNotEquals(consent.id, queue.consent()?.id)
        assertFalse(queue.enqueue(own, "deepgram", consent.id))
    }

    @Test fun singleRecordingConsentSendsOnlyTheChosenRecordingAndDoesNotEnableTheDefault() {
        val storage = MemoryCalendarStorage()
        val queue = PersonalTranscriptionQueue("owner", storage)
        assertThrows(IllegalArgumentException::class.java) { queue.enqueue(recording, "unknown") }
        assertTrue(queue.enqueue(recording, "speechmatics"))
        assertNull(queue.consent())
        assertTrue(queue.previouslyAuthorized(id))
        storage.commit(mapOf("audio-$id" to null))
        assertFalse(queue.enqueue(recording, "speechmatics"))
        assertNull(storage.getString("audio-$id"))
    }
}
