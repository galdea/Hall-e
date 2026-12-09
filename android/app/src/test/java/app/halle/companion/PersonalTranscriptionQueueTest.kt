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
        // Nothing stored for the other owner: the two packs Hall-e ships with, never the raw phone locale.
        assertTrue(other.recognitionLocale().language in SPEECH_LANGUAGES)
        assertEquals(defaultSpeechLocale(deviceLocale), other.recognitionLocale())
        reopened.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.US)
        assertEquals(consent, reopened.consent())
        assertEquals(java.util.Locale.US, reopened.recognitionLocale())
        assertThrows(IllegalArgumentException::class.java) { reopened.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.FRENCH) }
        assertEquals(consent, reopened.consent())
    }

    @Test fun theRecordScreenToggleChangesOnlyTheLanguageAndSurvivesReopening() {
        val storage = MemoryCalendarStorage()
        val queue = PersonalTranscriptionQueue("alice", storage)
        queue.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.forLanguageTag("es-ES"))
        val consent = requireNotNull(queue.consent())
        queue.setRecognitionLocale(java.util.Locale.US)
        val reopened = PersonalTranscriptionQueue("alice", storage)
        assertEquals(java.util.Locale.US, reopened.recognitionLocale())
        assertEquals(consent, reopened.consent())
        reopened.setRecognitionLocale(java.util.Locale.forLanguageTag("es-ES"))
        assertEquals("es-ES", PersonalTranscriptionQueue("alice", storage).recognitionLocale().toLanguageTag())
        assertThrows(IllegalArgumentException::class.java) { reopened.setRecognitionLocale(java.util.Locale.FRENCH) }
        // A language stored by an older build for a pack this phone has no model for falls back, never fails.
        storage.commit(mapOf("personal-speech-locale" to "fr-FR"))
        assertEquals(defaultSpeechLocale(java.util.Locale.forLanguageTag("es-CL")), java.util.Locale.forLanguageTag("es-ES"))
        assertEquals(defaultSpeechLocale(java.util.Locale.UK), java.util.Locale.forLanguageTag("es-ES"))
        assertEquals(defaultSpeechLocale(java.util.Locale.UK, appLanguage = "en"), java.util.Locale.US)
        assertEquals(defaultSpeechLocale(java.util.Locale.JAPANESE), java.util.Locale.forLanguageTag("es-ES"))
        assertTrue(PersonalTranscriptionQueue("alice", storage).recognitionLocale().language in SPEECH_LANGUAGES)
    }

    @Test fun onlyAFreshInstallAdoptsTheOnDeviceDefault() {
        val never = PersonalTranscriptionQueue("alice", MemoryCalendarStorage())
        assertFalse(never.defaultChosen())
        assertFalse(never.defaultUnknown(usedPhone = false))
        val adopted = requireNotNull(never.adoptOnDeviceDefault(usedPhone = false))
        assertEquals(ON_DEVICE_TRANSCRIPTION, adopted.provider)
        assertEquals(adopted, never.consent())
        // Adopting is not the owner answering, so a later Ajustes choice is still a first choice.
        assertFalse(never.defaultChosen())
        assertEquals(adopted, never.adoptOnDeviceDefault(usedPhone = true))

        // "Desactivada" in Ajustes is remembered as an answer; a stored null alone would read as never asked.
        val off = PersonalTranscriptionQueue("bob", MemoryCalendarStorage())
        off.setDefault(null)
        assertTrue(off.defaultChosen())
        assertFalse(off.defaultUnknown(usedPhone = true))
        assertNull(off.adoptOnDeviceDefault(usedPhone = false))
        assertNull(off.consent())

        // A cloud provider the owner picked is never replaced by the phone default either.
        val cloud = PersonalTranscriptionQueue("carol", MemoryCalendarStorage())
        cloud.setDefault("deepgram")
        val chosen = requireNotNull(cloud.consent())
        assertFalse(cloud.defaultUnknown(usedPhone = true))
        assertEquals(chosen, cloud.adoptOnDeviceDefault(usedPhone = false))
        assertEquals("deepgram", requireNotNull(cloud.consent()).provider)
    }

    @Test fun aPhoneThatMayHaveBeenToldNoIsAskedInsteadOfBeingTurnedOn() {
        // Builds before this one stored the result of "Desactivar transcripción automática" and nothing
        // else. Anything they left behind says the phone was used, never which answer was given, so the
        // record screen offers the choice and nothing is adopted in the meantime.
        val usedPhone = PersonalTranscriptionQueue("alice", MemoryCalendarStorage())
        assertTrue(usedPhone.defaultUnknown(usedPhone = true))
        assertNull(usedPhone.adoptOnDeviceDefault(usedPhone = true))
        assertNull(usedPhone.consent())
        assertFalse(usedPhone.defaultChosen())

        val hadLanguage = MemoryCalendarStorage()
        hadLanguage.commit(mapOf("personal-speech-locale" to "en-US"))
        val language = PersonalTranscriptionQueue("bob", hadLanguage)
        assertTrue(language.defaultUnknown(usedPhone = false))
        assertNull(language.adoptOnDeviceDefault(usedPhone = false))

        val hadCloud = MemoryCalendarStorage()
        hadCloud.commit(mapOf("personal-transcription-$id" to "deepgram"))
        val cloud = PersonalTranscriptionQueue("carol", hadCloud)
        assertTrue(cloud.defaultUnknown(usedPhone = false))
        assertNull(cloud.adoptOnDeviceDefault(usedPhone = false))

        // One tap on "Activar" is the owner answering: it is written down, and the line never returns.
        language.setDefault(ON_DEVICE_TRANSCRIPTION)
        assertEquals(ON_DEVICE_TRANSCRIPTION, requireNotNull(language.consent()).provider)
        assertTrue(language.defaultChosen())
        assertFalse(language.defaultUnknown(usedPhone = true))
        assertFalse(PersonalTranscriptionQueue("bob", hadLanguage).defaultUnknown(usedPhone = true))
    }

    @Test fun theProjectUsedLastLeadsTheRecordScreenAndNeverRepeats() {
        val storage = MemoryCalendarStorage()
        val queue = PersonalTranscriptionQueue("alice", storage)
        assertEquals(emptyList<String>(), queue.recentProjects())
        val first = AccountProject(UUID.randomUUID(), "Hall-e")
        val second = AccountProject(UUID.randomUUID(), "Lanzamiento")
        queue.noteRecentProject(first)
        queue.noteRecentProject(second)
        queue.noteRecentProject(first)
        assertEquals(listOf(first.id.toString(), second.id.toString()),
            PersonalTranscriptionQueue("alice", storage).recentProjects())
        // "Sin proyecto" is a choice, not a project: it leaves the list of recent ones alone.
        queue.noteRecentProject(null)
        assertEquals(listOf(first.id.toString(), second.id.toString()), queue.recentProjects())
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
