package app.halle.companion

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.IOException
import java.util.UUID

class PersonalTranscriptionQueueTest {
    @get:Rule val tmp = TemporaryFolder()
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
        // Nothing stored for the other owner: the two packs Imba-Context ships with, never the raw phone locale.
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
        val first = AccountProject(UUID.randomUUID(), "Imba-Context")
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

    @Test fun enqueueSetsDeterministicMutationIdAndLocalIdAndIsIdempotentOnRetry() {
        val storage = MemoryCalendarStorage()
        val queue = PersonalTranscriptionQueue("alice", storage)
        val own = recording.copy(hallEAccountScope = "alice")
        assertTrue(queue.enqueue(own, "elevenlabs"))
        val meeting = personalMeetingID(id)
        val firstEdit = JSONObject(storage.getString("edit-$meeting")!!)
        val firstAudio = JSONObject(storage.getString("audio-$id")!!)
        assertEquals(id, firstEdit.getString("localId"))
        assertEquals(id, firstAudio.getString("localId"))
        assertEquals(personalCaptureMutationId(id), firstEdit.getString("mutationId"))

        // Simulate partial upload progress before network drop/restart, then retry enqueue.
        storage.commit(mapOf("audio-$id" to firstAudio.put("nextPart", 2).put("sha256", "abc").toString()))
        assertFalse(queue.enqueue(own, "elevenlabs"))
        val retriedAudio = JSONObject(storage.getString("audio-$id")!!)
        assertEquals(2, retriedAudio.getInt("nextPart"))
        assertEquals("abc", retriedAudio.getString("sha256"))
        assertEquals(firstEdit.getString("mutationId"), JSONObject(storage.getString("edit-$meeting")!!).getString("mutationId"))
    }

    @Test fun enqueueAudioIsIdempotentAndPreservesUploadProgressOnManualRetry() {
        val session = AccountSession("https://account.invalid", "user-1", "tok", Long.MAX_VALUE)
        val storage = MemoryCalendarStorage()
        val cal = AccountCalendar(session, storage, null, recoverAudio = {}, completedAudioFile = { null })
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", "user-1").put("features", JSONObject().put("audioStorage", true))
        }
        val meetingId = UUID.randomUUID().toString()
        cal.enqueueAudio(meetingId, id, "elevenlabs")
        val backup = cal.upload(id)!!
        assertEquals(PRIVATE_AUDIO, backup.getString("provider"))
        assertEquals(id, backup.getString("localId"))
        // Simulate partial backup upload progress and repeated user tap on "Transcribir en mi cuenta".
        storage.commit(mapOf("audio-$id" to backup.put("nextPart", 3).put("sha256", "deadbeef").toString()))
        cal.enqueueAudio(meetingId, id, "elevenlabs")
        assertEquals(3, cal.upload(id)!!.getInt("nextPart"))
        assertEquals("deadbeef", cal.upload(id)!!.getString("sha256"))
        assertEquals("elevenlabs", JSONObject(storage.getString("promote-$id")!!).getString("provider"))

        // If promotion already started (audio-$id has elevenlabs) and had a problem, enqueueAudio resumes without duplicating promote.
        storage.commit(mapOf("promote-$id" to null, "audio-$id" to JSONObject().put("meeting", meetingId)
            .put("provider", "elevenlabs").put("nextPart", 2).put("problem", 400).put("problemReason", "provider_not_allowed").toString()))
        cal.enqueueAudio(meetingId, id, "elevenlabs")
        assertNull(storage.getString("promote-$id"))
        val resumed = cal.upload(id)!!
        assertEquals(2, resumed.getInt("nextPart"))
        assertFalse(resumed.has("problem"))
        assertFalse(resumed.has("problemReason"))
    }

    @Test fun providerNotAllowedFallsBackToDirectCloudTranscriptionAndPublishesWithoutDuplicates() {
        val session = AccountSession("https://account.invalid", "user-1", "tok", Long.MAX_VALUE)
        val storage = MemoryCalendarStorage()
        val textCache = AccountTranscriptCache(tmp.newFolder("phone-text"))
        val audioFile = tmp.newFile("$id.m4a").apply { writeBytes(byteArrayOf(1, 2, 3, 4)) }
        val cal = AccountCalendar(
            session = session,
            storage = storage,
            mediaStore = null,
            recoverAudio = {},
            completedAudioFile = { null },
            phoneTextFiles = textCache,
            phoneRecordings = { listOf(recording.copy(hallEAccountScope = session.scope)) },
            phoneAudio = { if (it == id) audioFile else null },
        )
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", "user-1").put("features", JSONObject()
                .put("audioStorage", true)
                .put("transcriptArchive", true)
                .put("transcriptImportQuota", true)
                .put("directCloudTranscription", true))
        }
        assertTrue(cal.personalTranscriptions.enqueue(recording.copy(hallEAccountScope = session.scope), "elevenlabs", privateBackupFirst = false))

        val meetingId = personalMeetingID(id)
        val meetings = mutableMapOf<String, JSONObject>()
        val imports = mutableMapOf<String, JSONObject>()
        var meetingPuts = 0
        var manifestCalls = 0
        var directCalls = 0
        val timestamped = "[0:00:00.100–0:00:02.000 · S0] Hola desde fallback directo."

        cal.sync(
            request = { path, method, body, _ ->
                when {
                    path.startsWith("/meetings?") && method == "GET" ->
                        JSONObject().put("meetings", JSONArray(meetings.values.toList())).put("version", "0".repeat(32))
                    "/recordings/" in path && method == "PUT" -> {
                        manifestCalls++
                        throw AccountHttpError(400, "provider_not_allowed")
                    }
                    "/imports/" in path && method == "PUT" -> {
                        val importId = path.substringAfterLast('/')
                        val row = JSONObject().put("id", importId).put("meetingId", meetingId)
                            .put("source", "local-import").put("status", "completed")
                            .put("transcript", body!!.getString("transcript"))
                        imports[importId] = row
                        meetings[meetingId]?.put("recordings", JSONArray().put(row))
                        JSONObject().put("recording", row)
                    }
                    path == "/meetings/$meetingId" && method == "PUT" -> {
                        meetingPuts++
                        val saved = JSONObject(body!!.toString()).put("id", meetingId).put("revision", 1).put("recordings", JSONArray())
                        meetings[meetingId] = saved
                        JSONObject().put("meeting", saved)
                    }
                    else -> JSONObject()
                }
            },
            directTranscribe = { _, _ ->
                directCalls++
                DirectTranscriptionResult.Success(timestamped)
            }
        )

        assertEquals(1, meetingPuts)
        assertEquals(1, manifestCalls)
        assertEquals(1, directCalls)
        assertNull(cal.upload(id))
        assertEquals("synced", cal.phoneTranscripts.state(id)?.getString("phase"))
        assertEquals(timestamped, cal.phoneTranscripts.localText(id))
        assertEquals(1, imports.size)
        assertEquals(timestamped, imports.values.single().getString("transcript"))
    }

    @Test fun providerNotAllowedFallbackBoundsTransientRetriesAndParksRecoverableProblem() {
        val session = AccountSession("https://account.invalid", "user-1", "tok", Long.MAX_VALUE)
        val storage = MemoryCalendarStorage()
        val textCache = AccountTranscriptCache(tmp.newFolder("phone-text-fail"))
        val audioFile = tmp.newFile("$id.m4a").apply { writeBytes(byteArrayOf(1, 2, 3, 4)) }
        val own = recording.copy(hallEAccountScope = session.scope)
        val cal = AccountCalendar(
            session = session,
            storage = storage,
            mediaStore = null,
            recoverAudio = {},
            completedAudioFile = { null },
            phoneTextFiles = textCache,
            phoneRecordings = { listOf(own) },
            phoneAudio = { if (it == id) audioFile else null },
        )
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", "user-1").put("features", JSONObject()
                .put("audioStorage", true)
                .put("transcriptArchive", true)
                .put("directCloudTranscription", true))
        }
        assertTrue(cal.personalTranscriptions.enqueue(own, "elevenlabs", privateBackupFirst = false))

        val meetingId = personalMeetingID(id)
        val meetingRow = JSONObject().put("id", meetingId).put("title", "Review")
            .put("startAt", "1970-01-01T00:00:10Z").put("endAt", "1970-01-01T00:00:13Z")
            .put("revision", 1).put("deleted", false).put("recordings", JSONArray())
        var manifestCalls = 0
        var directCalls = 0
        val server: (String, String, JSONObject?, ByteArray?) -> JSONObject = { path, method, _, _ ->
            when {
                path.startsWith("/meetings?") -> JSONObject().put("meetings", JSONArray().put(meetingRow)).put("version", "0".repeat(32))
                path == "/meetings/$meetingId" && method == "PUT" -> JSONObject().put("meeting", meetingRow)
                "/recordings/" in path && method == "PUT" -> { manifestCalls++; throw AccountHttpError(400, "provider_not_allowed") }
                else -> JSONObject()
            }
        }
        val transientDirect: (java.io.File, java.util.Locale) -> DirectTranscriptionResult = { _, _ ->
            directCalls++
            DirectTranscriptionResult.TransientFailure(IOException("network blip"))
        }

        // Attempts 1 and 2 defer without looping on /recordings manifest PUT.
        repeat(2) {
            assertThrows(IOException::class.java) { cal.sync(server, directTranscribe = transientDirect) }
            assertTrue(cal.upload(id)!!.getBoolean("directFallbackPending"))
        }
        // Attempt 3 exhausts retries and parks clear recoverable problem (no infinite loop).
        cal.sync(server, directTranscribe = transientDirect)
        assertEquals(1, manifestCalls)
        assertEquals(3, directCalls)
        val parked = cal.upload(id)!!
        assertEquals(400, parked.getInt("problem"))
        assertEquals("provider_not_allowed", parked.getString("problemReason"))
        assertTrue(parked.getBoolean("directFallbackExhausted"))
        assertFalse(parked.has("directFallbackPending"))
        assertTrue(cal.phoneAudioStates(listOf(own))[id]!!.contains("permitido"))
        assertTrue(AgendaCopy.phoneRecordingLine(own.status, parked, staging = false, uploaded = false).contains("permitido"))

        // Next sync does not retry automatically (no infinite loop).
        cal.sync(server, directTranscribe = transientDirect)
        assertEquals(3, directCalls)

        // Manual retry clears parked flags cleanly.
        cal.retryUpload(id)
        val retried = cal.upload(id)!!
        assertFalse(retried.has("problem"))
        assertFalse(retried.has("problemReason"))
        assertFalse(retried.has("directFallbackExhausted"))
    }
}
