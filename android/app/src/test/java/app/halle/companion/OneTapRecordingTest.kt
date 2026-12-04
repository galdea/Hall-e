package app.halle.companion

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
        val consent = cal.personalTranscriptions.adoptOnDeviceDefault()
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
    private class Service {
        val meetings = mutableMapOf<String, JSONObject>()
        val projects = mutableMapOf<String, JSONObject>()
        val calls = mutableListOf<String>()
        var projectVersion = "0".repeat(32)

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
        assertArrayEquals(audio, requireNotNull(store.completedAudio(recording.id)).readBytes())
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
}
