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

    @Test fun newOwnerBoundCaptureGetsOnePrivateBackupAndAnOptionalSeparateTranscription() {
        val storage = MemoryCalendarStorage()
        val queue = PersonalTranscriptionQueue("alice", storage)
        val signed = recording.copy(hallEAccountScope = "alice")
        assertFalse(queue.enqueue(recording, PRIVATE_AUDIO))
        assertFalse(queue.enqueue(signed.copy(hallEAccountScope = "bob"), PRIVATE_AUDIO))
        assertTrue(queue.enqueue(signed, PRIVATE_AUDIO))
        val key = personalMeetingID(signed.id)
        val mutation = JSONObject(storage.getString("edit-$key")!!)
        assertEquals("capture", meetingRequest(mutation).getString("kind"))
        assertEquals(PRIVATE_AUDIO, JSONObject(storage.getString("audio-$id")!!).getString("provider"))
        assertFalse(queue.previouslyAuthorized(id))
        assertFalse(queue.enqueue(signed, PRIVATE_AUDIO))
        assertTrue(queue.enqueue(signed, "deepgram"))
        assertEquals(PRIVATE_AUDIO, JSONObject(storage.getString("audio-$id")!!).getString("provider"))
        storage.commit(mapOf("audio-$id" to null)) // Original sync finishes after the user asks to transcribe.
        assertTrue(PersonalTranscriptionQueue("alice", storage).prepareUpgrade(id))
        val upgraded = JSONObject(storage.getString("audio-$id")!!)
        assertEquals("deepgram", upgraded.getString("provider"))
        assertTrue(upgraded.getBoolean("transcribeStored"))
        assertEquals(mutation.toString(), storage.getString("edit-$key"))
        assertFalse(queue.enqueue(signed, "speechmatics"))
        assertNull(queue.consent())
    }

    @Test fun languageBelongsToTheOwnerAndUpdatingItPreservesAnActiveConsent() {
        val storage = MemoryCalendarStorage()
        val first = PersonalTranscriptionQueue("alice", storage)
        val other = PersonalTranscriptionQueue("bob", MemoryCalendarStorage())
        first.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.forLanguageTag("es-ES"))
        val consent = first.consent()
        val reopened = PersonalTranscriptionQueue("alice", storage)
        assertEquals("es-ES", reopened.recognitionLocale().toLanguageTag())
        assertEquals(java.util.Locale.getDefault(), other.recognitionLocale())
        reopened.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.US)
        assertEquals(consent, reopened.consent())
        assertEquals(java.util.Locale.US, reopened.recognitionLocale())
        assertThrows(IllegalArgumentException::class.java) { reopened.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.FRENCH) }
        assertEquals(consent, reopened.consent())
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

    @Test fun consentedTranscriptionWaitsUntilThePrivateAudioHasReachedTheAccount() {
        val storage = MemoryCalendarStorage()
        val queue = PersonalTranscriptionQueue("alice", storage)
        val own = recording.copy(hallEAccountScope = "alice")
        assertTrue(queue.enqueue(own, "speechmatics", privateBackupFirst = true))
        assertEquals(PRIVATE_AUDIO, JSONObject(storage.getString("audio-$id")!!).getString("provider"))
        assertFalse(queue.prepareUpgrade(id))
        assertTrue(queue.previouslyAuthorized(id))
        assertTrue(queue.previouslyArchived(id))
        storage.commit(mapOf("audio-$id" to null))
        assertTrue(queue.prepareUpgrade(id))
        assertEquals("speechmatics", JSONObject(storage.getString("audio-$id")!!).getString("provider"))
        assertFalse(queue.prepareUpgrade(id))
    }
}
