package app.halle.companion

import java.io.IOException
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * One tap: press Record, press Stop, and the name and project on the screen are what the account and the Mac
 * end up holding. Nothing here asks the owner a question after the recording has stopped.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OneTapRecordingTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private val owner = AccountSession("https://example.invalid", "synthetic-owner", "test-only", Long.MAX_VALUE)
    private val words = "Transcripción de prueba."
    private val audio = byteArrayOf(7, 7, 7, 7)

    private fun confirmFeatures(cal: AccountCalendar) {
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", false).put("transcriptArchive", true)
                .put("transcriptImportQuota", true).put("projectSync", true))
        }
    }

    /** Exactly what one tap on Grabar then Terminar does, minus the microphone. */
    private fun capture(cal: AccountCalendar, store: MobileMeetingStore, title: String,
                        project: AccountProject? = null): MobileMeeting {
        val consent = cal.personalTranscriptions.adoptOnDeviceDefault(store.recordedBefore())
        val draft = store.createDraft(title, adHoc = true)
        store.bindPersonalTranscription(draft.id, consent?.id)
        cal.personalTranscriptions.selectProject(draft.id, project)
        cal.notePhoneCaptureEdit(draft.id)
        val file = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id))
        file.writeBytes(audio)
        // Four seconds: short enough that the old build would have asked before anything could sync.
        assertTrue(store.completeRecording(draft.id, file, 4_000))
        return requireNotNull(store.find(draft.id))
    }

    /** A service that records the order it was asked, so project creation can be checked against the meeting. */
    private open class Service {
        val meetings = mutableMapOf<String, JSONObject>()
        val projects = mutableMapOf<String, JSONObject>()
        val calls = mutableListOf<String>()
        var projectVersion = "0".repeat(32)

        /** Runs before a meeting PUT is stored: refuses it, or answers it outright. */
        open fun inspect(id: String, body: JSONObject): JSONObject? = null

        fun request(path: String, method: String, body: JSONObject?, bytes: ByteArray?): JSONObject {
            assertNull("Audio must stay on the phone", bytes)
            calls += "$method $path"
            if (path.startsWith("/projects?") || path == "/projects") {
                return JSONObject().put("projects", JSONArray(projects.values.toList())).put("version", projectVersion)
            }
            if (path.startsWith("/projects/")) {
                val id = path.substringAfterLast('/')
                val data = requireNotNull(body)
                val row = JSONObject().put("id", id).put("name", data.getString("name"))
                    .put("revision", data.getInt("baseRevision") + 1).put("archived", false).put("deleted", false)
                projects[id] = row
                projectVersion = "1".repeat(32)
                return JSONObject().put("project", row)
            }
            if (path.startsWith("/meetings?")) return JSONObject().put("meetings", JSONArray(meetings.values.toList()))
            if ("/imports/" in path) {
                val meeting = path.split('/')[2]
                val id = path.substringAfterLast('/')
                val receipt = JSONObject().put("id", id).put("meetingId", meeting).put("source", "local-import")
                    .put("status", "completed").put("transcript", requireNotNull(body).getString("transcript"))
                requireNotNull(meetings[meeting]).put("recordings", JSONArray().put(receipt))
                return JSONObject().put("recording", receipt)
            }
            val id = path.substringAfterLast('/')
            val data = requireNotNull(body)
            inspect(id, data)?.let { return JSONObject().put("meeting", it) }
            val previous = meetings[id]
            val saved = JSONObject(data.toString()).put("id", id)
                .put("revision", (previous?.optInt("revision") ?: 0) + 1)
                .put("recordings", previous?.optJSONArray("recordings") ?: JSONArray())
            // The service answers with the project it stored, which is how the phone clears its outbox entry.
            if (data.has("project")) saved.put("project", data.opt("project"))
            else previous?.opt("project")?.let { saved.put("project", it) }
            meetings[id] = saved
            return JSONObject().put("meeting", saved)
        }
    }

    /** Mirrors AccountSync.run: the registry is sent before any meeting can point at one of its projects. */
    private fun syncAll(cal: AccountCalendar, service: Service) {
        cal.projectRegistry.sync(service::request)
        cal.sync(service::request)
    }

    @Test fun pressRecordPressStopAndTheNameAndProjectOnScreenAreWhatTheAccountKeeps() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        // Nothing was ever chosen in Ajustes, so the capture transcribes on the phone without being asked.
        assertFalse(cal.personalTranscriptions.defaultChosen())
        val created = cal.createRegistryProject("Lanzamiento")
        val project = AccountProject(created, "Lanzamiento")
        val recording = capture(cal, store, "Pauta semanal", project)
        assertEquals(ON_DEVICE_TRANSCRIPTION, requireNotNull(cal.personalTranscriptions.consent()).provider)
        assertFalse(recording.shortDecisionPending)

        // The queue fills itself: no "Transcribir en mi cuenta…" and no consent dialog in between.
        assertTrue(cal.preparePhoneTranscripts({ true }) { _, _ -> words })
        val service = Service()
        syncAll(cal, service)

        val meeting = personalMeetingID(recording.id)
        // The project reaches the registry before any meeting points at it, exactly as AccountSync orders them.
        assertEquals(listOf(
            "PUT /projects/$created", "GET /projects",
            "PUT /meetings/$meeting",
            "PUT /meetings/$meeting/imports/" + PhoneTranscriptQueue.importID(recording.id),
        ), service.calls.filterNot { it.startsWith("GET /meetings") }.map { it.substringBefore("?") })
        val saved = requireNotNull(service.meetings[meeting])
        assertEquals("Pauta semanal", saved.getString("title"))
        assertEquals("capture", saved.getString("kind"))
        assertEquals(created.toString(), saved.getJSONObject("project").getString("id"))
        assertEquals(words, saved.getJSONArray("recordings").getJSONObject(0).getString("transcript"))
        assertEquals("synced", cal.phoneTranscripts.state(recording.id)?.getString("phase"))
        assertTrue(cal.mutationIds().isEmpty())
        // Once synced with confirmed transcript, local `.m4a` is auto-deleted while metadata & transcript remain.
        assertNull(store.completedAudio(recording.id))
        assertNotNull(store.find(recording.id)?.audioAutoDeletedAtMs)
        assertEquals(words, cal.phoneTranscripts.localText(recording.id))
    }

    @Test fun aRenameBeforeTheFirstSyncTravelsWithTheMeetingItCreates() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val recording = capture(cal, store, "Grabación 16:55")
        assertTrue(cal.preparePhoneTranscripts({ true }) { _, _ -> words })
        // The owner types a real name while the text is still waiting to go out.
        assertTrue(store.updateTitle(recording.id, "Kickoff del equipo"))
        val project = AccountProject(cal.createRegistryProject("Operaciones"), "Operaciones")
        cal.personalTranscriptions.selectProject(recording.id, project)
        cal.notePhoneCaptureEdit(recording.id)

        val service = Service()
        syncAll(cal, service)
        val saved = requireNotNull(service.meetings[personalMeetingID(recording.id)])
        assertEquals("Kickoff del equipo", saved.getString("title"))
        assertEquals(project.id.toString(), saved.getJSONObject("project").getString("id"))
        assertEquals(1, service.calls.count { it.startsWith("PUT /meetings/" + personalMeetingID(recording.id)) &&
            "/imports/" !in it })
    }

    @Test fun aRenameAfterTheTranscriptSyncedIsSentAsAnEditSoTheMacSeesIt() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val recording = capture(cal, store, "Grabación 16:55")
        assertTrue(cal.preparePhoneTranscripts({ true }) { _, _ -> words })
        val service = Service()
        syncAll(cal, service)
        val meeting = personalMeetingID(recording.id)
        assertEquals(1, requireNotNull(service.meetings[meeting]).getInt("revision"))

        // Nothing changed here, so a later cycle sends nothing: a Mac-side rename is never overwritten.
        syncAll(cal, service)
        assertEquals(1, requireNotNull(service.meetings[meeting]).getInt("revision"))

        val reopened = AccountCalendar(app, owner)
        assertTrue(store.updateTitle(recording.id, "Kickoff del equipo"))
        val project = AccountProject(reopened.createRegistryProject("Marketing"), "Marketing")
        reopened.personalTranscriptions.selectProject(recording.id, project)
        reopened.notePhoneCaptureEdit(recording.id)
        syncAll(reopened, service)

        val edited = requireNotNull(service.meetings[meeting])
        assertEquals("Kickoff del equipo", edited.getString("title"))
        assertEquals(2, edited.getInt("revision"))
        assertEquals(project.id.toString(), edited.getJSONObject("project").getString("id"))
        assertTrue(reopened.mutationIds().isEmpty())
        // The transcript is not published again: only the meeting row changed.
        assertEquals(1, service.calls.count { "/imports/" in it })
        syncAll(reopened, service)
        assertEquals(2, requireNotNull(service.meetings[meeting]).getInt("revision"))
    }

    @Test fun aPhoneUpgradingWithRecordingsOfItsOwnIsAskedInsteadOfBeingTurnedOn() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        // The storage an older build leaves: nothing written about transcription anywhere, and a library
        // that already holds a recording. Nothing in that says whether "Desactivada" was ever chosen.
        val older = store.createDraft("Antes de actualizar", adHoc = true)
        val file = requireNotNull(store.claimRecording(older.id))
        assertTrue(store.markRecordingStarted(older.id))
        file.writeBytes(audio)
        assertTrue(store.completeRecording(older.id, file, 6_000))
        assertFalse(cal.personalTranscriptions.defaultChosen())

        val draft = store.createDraft("Después de actualizar", adHoc = true)
        val used = store.recordedBefore(except = draft.id)
        assertTrue(used)
        assertTrue(cal.personalTranscriptions.defaultUnknown(used))
        assertNull(cal.personalTranscriptions.adoptOnDeviceDefault(used))
        store.bindPersonalTranscription(draft.id, cal.personalTranscriptions.consent()?.id)
        val second = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id))
        second.writeBytes(audio)
        assertTrue(store.completeRecording(draft.id, second, 5_000))
        // Nothing was transcribed and nothing reached the account: the record screen asks first.
        assertNull(cal.phoneTranscripts.state(draft.id))
        assertFalse(cal.preparePhoneTranscripts({ true }) { _, _ -> error("Nothing was opted in") })
        val service = Service()
        syncAll(cal, service)
        assertTrue(service.meetings.isEmpty())

        // One tap on "Activar" answers for this phone, and the question never comes back.
        cal.personalTranscriptions.setDefault(ON_DEVICE_TRANSCRIPTION)
        assertFalse(cal.personalTranscriptions.defaultUnknown(usedPhone = true))
        assertEquals(ON_DEVICE_TRANSCRIPTION, requireNotNull(cal.personalTranscriptions.consent()).provider)
        assertFalse(AccountCalendar(app, owner).personalTranscriptions.defaultUnknown(usedPhone = true))
    }

    @Test fun aRenameAfterAudioWentToAProviderIsSentAsAnEditToo() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        // This capture is carried by the audio queue, not the phone transcript queue: its details must
        // still follow it, or the owner renames a meeting the account never hears about.
        cal.personalTranscriptions.setDefault("deepgram")
        val recording = capture(cal, store, "Grabación 16:55")
        assertTrue(cal.enqueuePersonalRecording(requireNotNull(store.find(recording.id)), "deepgram"))
        val service = Service()
        syncAll(cal, service)
        val meeting = personalMeetingID(recording.id)
        assertEquals("Grabación 16:55", requireNotNull(service.meetings[meeting]).getString("title"))

        val reopened = AccountCalendar(app, owner)
        assertTrue(store.updateTitle(recording.id, "Kickoff del equipo"))
        // The project moves too: a recording already sent is not frozen, it is edited where it landed.
        val project = AccountProject(reopened.createRegistryProject("Operaciones"), "Operaciones")
        reopened.personalTranscriptions.selectProject(recording.id, project)
        reopened.notePhoneCaptureEdit(recording.id)
        assertTrue(reopened.mutationIds().isEmpty())
        syncAll(reopened, service)
        val edited = requireNotNull(service.meetings[meeting])
        assertEquals("Kickoff del equipo", edited.getString("title"))
        assertEquals(2, edited.getInt("revision"))
        assertEquals(project.id.toString(), edited.getJSONObject("project").getString("id"))
        assertTrue(reopened.mutationIds().isEmpty())
    }

    /** A service that remembers every mutation key, replays it, and refuses a different body behind it. */
    private class KeyedService(private val loseFirstAnswer: Boolean = false) : Service() {
        private val bodies = mutableMapOf<String, String>()
        val keys = mutableMapOf<String, String>()
        var reuseRefusals = 0
            private set
        private var lost = false
        override fun inspect(id: String, body: JSONObject): JSONObject? {
            val key = body.optString("mutationId")
            val sent = JSONObject(body.toString()).apply { remove("mutationId") }.toString()
            val earlier = bodies[key]
            if (earlier != null && earlier != sent) { reuseRefusals++; throw AccountHttpError(409, "mutation_key_reused") }
            // The same mutation again is the same mutation: it is answered with what it did the first time.
            if (earlier != null) return meetings[id]
            bodies[key] = sent
            keys[id] = key
            if (loseFirstAnswer && !lost) {
                // The service stored it; the phone never hears so. Its key is spent all the same.
                lost = true
                meetings[id] = JSONObject(body.toString()).put("id", id).put("revision", 1).put("recordings", JSONArray())
                throw IOException("connection dropped after the service committed")
            }
            return null
        }
    }

    @Test fun aLostAnswerNeverPutsASecondBodyBehindTheSameMutationKey() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val recording = capture(cal, store, "Grabación 16:55")
        assertTrue(cal.preparePhoneTranscripts({ true }) { _, _ -> words })
        val service = KeyedService(loseFirstAnswer = true)
        // The creation reaches the service and its answer is lost on the way back.
        assertThrows(IOException::class.java) { syncAll(cal, service) }
        val meeting = personalMeetingID(recording.id)

        // The owner renames it before anything else happens. The staged body may not change: its key is spent.
        assertTrue(store.updateTitle(recording.id, "Kickoff del equipo"))
        cal.notePhoneCaptureEdit(recording.id)
        syncAll(cal, service)
        syncAll(cal, service)
        assertEquals(0, service.reuseRefusals)
        val saved = requireNotNull(service.meetings[meeting])
        assertEquals("Kickoff del equipo", saved.getString("title"))
        assertTrue(cal.mutationIds().isEmpty())
        assertEquals(words, saved.getJSONArray("recordings").getJSONObject(0).getString("transcript"))
    }

    @Test fun aRefusedMutationKeyWaitsForTheMeetingInsteadOfAskingTheOwner() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val recording = capture(cal, store, "Grabación 16:55")
        assertTrue(cal.preparePhoneTranscripts({ true }) { _, _ -> words })
        val service = KeyedService()
        syncAll(cal, service)
        val meeting = personalMeetingID(recording.id)
        assertEquals(1, requireNotNull(service.meetings[meeting]).getInt("revision"))

        // Force the case the service refuses: the same key, a different body. Nothing in the app writes
        // this, so it is staged by hand to prove the refusal is recovered from rather than shown.
        val prefs = app.getSharedPreferences("private-calendar-" + owner.scope, android.content.Context.MODE_PRIVATE)
        val creation = JSONObject(requireNotNull(service.meetings[meeting]).toString())
        val spent = requireNotNull(service.keys[meeting])
        val reused = JSONObject().put("title", "Nombre forzado").put("kind", "capture")
            .put("startAt", creation.getString("startAt")).put("endAt", creation.getString("endAt"))
            .put("deleted", false).put("baseRevision", 0).put("mutationId", spent)
        assertTrue(prefs.edit().putString("edit-$meeting", reused.toString()).commit())

        // The meeting is not in this phone's snapshot yet either: the refusal must simply wait for it.
        assertTrue(prefs.edit().remove("snapshot").remove("version").commit())

        val reopened = AccountCalendar(app, owner)
        syncAll(reopened, service)
        assertEquals(1, service.reuseRefusals)
        // No conflict is parked on the entry, and nothing is asked of the owner: the pull that ends the
        // cycle brings the meeting in, and the next one sends the change against the revision it reports.
        assertNull(reopened.pending(meeting)?.opt("problem"))
        assertEquals(spent, reopened.pending(meeting)?.optString("mutationId"))
        syncAll(reopened, service)
        assertEquals(2, service.reuseRefusals)
        assertNull(reopened.pending(meeting)?.opt("problem"))
        assertNotEquals(spent, reopened.pending(meeting)?.optString("mutationId"))
        syncAll(reopened, service)
        val saved = requireNotNull(service.meetings[meeting])
        assertEquals("Nombre forzado", saved.getString("title"))
        assertEquals(2, saved.getInt("revision"))
        assertTrue(reopened.mutationIds().isEmpty())
    }

    @Test fun aPhoneThatChoseDesactivadaKeepsThatChoiceAndCapturesNothingToTheAccount() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        cal.personalTranscriptions.setDefault(null)
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val recording = capture(cal, store, "Sin transcripción")
        assertNull(cal.personalTranscriptions.consent())
        assertNull(cal.phoneTranscripts.state(recording.id))
        assertFalse(cal.preparePhoneTranscripts({ true }) { _, _ -> error("Nothing was opted in") })
        val service = Service()
        syncAll(cal, service)
        assertTrue(service.meetings.isEmpty())
        assertArrayEquals(audio, requireNotNull(store.completedAudio(recording.id)).readBytes())
    }

    @Test fun anInterruptedCaptureWithFinalizedAudioAutoEnqueuesForTranscriptionAndSyncs() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val consent = cal.personalTranscriptions.adoptOnDeviceDefault(store.recordedBefore())
        val draft = store.createDraft("Reunión interrumpida", adHoc = true)
        store.bindPersonalTranscription(draft.id, consent?.id)
        val file = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id))
        file.writeBytes(audio)
        assertTrue(store.finalizeInterruptedRecording(draft.id, file, "Conflicto de micrófono", 15_000))
        val interrupted = requireNotNull(store.find(draft.id))
        assertEquals(MobileMeetingStatus.INTERRUPTED, interrupted.status)

        assertTrue(cal.preparePhoneTranscripts({ true }) { _, _ -> words })
        assertEquals("ready", cal.phoneTranscripts.state(draft.id)?.optString("phase"))

        val service = Service()
        syncAll(cal, service)
        val meeting = personalMeetingID(draft.id)
        val saved = requireNotNull(service.meetings[meeting])
        assertEquals("Reunión interrumpida", saved.getString("title"))
        assertEquals(words, saved.getJSONArray("recordings").getJSONObject(0).getString("transcript"))
        assertEquals("synced", cal.phoneTranscripts.state(draft.id)?.optString("phase"))
    }

    @Test fun repeated503OnPrivateAudioUploadParksProblemAfterThreeAttemptsSoSyncSucceeds() {
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", true).put("transcriptArchive", true)
                .put("transcriptImportQuota", true).put("projectSync", true))
        }
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val draft = store.createDraft("Legacy private upload", adHoc = true)
        val file = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id))
        file.writeBytes(audio)
        assertTrue(store.completeRecording(draft.id, file, 12_000))
        val rec = requireNotNull(store.find(draft.id))
        val meeting = personalMeetingID(rec.id)
        cal.enqueueAudio(meeting, rec.id, PRIVATE_AUDIO)
        val prefs = app.getSharedPreferences("private-calendar-" + owner.scope, android.content.Context.MODE_PRIVATE)
        val staged = JSONObject(requireNotNull(prefs.getString("audio-${rec.id}", null))).put("personal", true)
        assertTrue(prefs.edit().putString("audio-${rec.id}", staged.toString()).commit())

        val existingMeeting = JSONObject()
            .put("id", meeting)
            .put("title", "Legacy private upload")
            .put("kind", "capture")
            .put("startAt", "2026-12-05T21:15:29.917Z")
            .put("endAt", "2026-12-05T21:15:41.917Z")
            .put("deleted", false)
            .put("revision", 1)
            .put("recordings", JSONArray())
            .put("photos", JSONArray())
        val service = object {
            fun request(path: String, method: String, body: JSONObject?, bytes: ByteArray?): JSONObject {
                if (path.startsWith("/meetings?")) return JSONObject().put("meetings", JSONArray().put(existingMeeting))
                if (path.contains("/recordings/") && path.contains("/parts/")) throw AccountHttpError(503, "service_unavailable")
                if (path.contains("/recordings/")) return JSONObject().put("status", "uploading").put("partSize", 1024)
                if (path.startsWith("/meetings/") && method == "PUT") {
                    val saved = JSONObject(body!!.toString()).put("id", meeting).put("revision", 1).put("recordings", JSONArray())
                    return JSONObject().put("meeting", saved)
                }
                return JSONObject()
            }
        }
        repeat(2) {
            val err = assertThrows(AccountHttpError::class.java) { cal.sync(service::request) }
            assertEquals(503, err.status)
        }
        // Third 503 marks problem=503 and lets sync complete cleanly without blocking other work.
        cal.sync(service::request)
        assertEquals(503, cal.upload(rec.id)?.optInt("problem"))
        assertEquals(3, cal.upload(rec.id)?.optInt("attempts"))
    }

    @Test fun aParkedPrivateUploadResumesByItselfOnceTheCooldownPasses() {
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", true).put("transcriptArchive", true).put("transcriptImportQuota", true))
        }
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val draft = store.createDraft("Servicio ocupado", adHoc = true)
        val file = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id))
        file.writeBytes(audio)
        assertTrue(store.completeRecording(draft.id, file, 12_000))
        val rec = requireNotNull(store.find(draft.id))
        val meeting = personalMeetingID(rec.id)
        cal.enqueueAudio(meeting, rec.id, PRIVATE_AUDIO)
        val prefs = app.getSharedPreferences("private-calendar-" + owner.scope, android.content.Context.MODE_PRIVATE)
        val staged = JSONObject(requireNotNull(prefs.getString("audio-${rec.id}", null))).put("personal", true)
        assertTrue(prefs.edit().putString("audio-${rec.id}", staged.toString()).commit())

        val existingMeeting = JSONObject()
            .put("id", meeting).put("title", "Servicio ocupado").put("kind", "capture")
            .put("startAt", "2026-12-05T21:15:29.917Z").put("endAt", "2026-12-05T21:15:41.917Z")
            .put("deleted", false).put("revision", 1)
            .put("recordings", JSONArray()).put("photos", JSONArray())
        var partAttempts = 0
        val service = object {
            var busy = true
            fun request(path: String, method: String, body: JSONObject?, bytes: ByteArray?): JSONObject {
                if (path.startsWith("/meetings?")) return JSONObject().put("meetings", JSONArray().put(existingMeeting))
                if (path.contains("/recordings/") && path.contains("/parts/")) {
                    partAttempts++
                    if (busy) throw AccountHttpError(503, "service_unavailable")
                    return JSONObject().put("status", "completed")
                }
                if (path.contains("/recordings/")) return JSONObject().put("status", "uploading").put("partSize", 1024)
                if (path.startsWith("/meetings/") && method == "PUT") {
                    val saved = JSONObject(body!!.toString()).put("id", meeting).put("revision", 1).put("recordings", JSONArray())
                    return JSONObject().put("meeting", saved)
                }
                return JSONObject()
            }
        }
        repeat(2) { assertThrows(AccountHttpError::class.java) { cal.sync(service::request) } }
        cal.sync(service::request)
        assertEquals(503, cal.upload(rec.id)?.optInt("problem"))
        val parked = requireNotNull(cal.upload(rec.id)).optLong("parkedAt")
        assertTrue("Parking is stamped so it can expire on its own", parked > 0L)

        // Still inside the cooldown: no tap, and no retry either.
        val before = partAttempts
        cal.sync(service::request)
        assertEquals(before, partAttempts)
        assertEquals(503, cal.upload(rec.id)?.optInt("problem"))

        // Older than the cooldown: Imba-Context retries without the owner having to do anything.
        val aged = JSONObject(requireNotNull(prefs.getString("audio-${rec.id}", null)))
            .put("parkedAt", System.currentTimeMillis() - PARKED_UPLOAD_COOLDOWN_MS - 1_000L)
        assertTrue(prefs.edit().putString("audio-${rec.id}", aged.toString()).commit())
        service.busy = false
        cal.sync(service::request)
        assertTrue("The parked upload was tried again", partAttempts > before)
        assertNull("A resumed upload is no longer parked", cal.upload(rec.id)?.opt("parkedAt"))
    }
}
