package app.halle.companion

import java.io.IOException
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AccountRecordingDeletesTest {
    @Test fun unlinkFailurePreservesTheScopedMeetingUntilBothFilesCanBeRemoved() {
        val context = RuntimeEnvironment.getApplication()
        val session = AccountSession("https://fixture.test", "owner", "fixture", Long.MAX_VALUE)
        val scoped = MobileMeetingStore(context, session.scope)
        val draft = scoped.createDraft("Delete", sourceEventKey = UUID.randomUUID().toString())
        val dir = java.io.File(context.noBackupFilesDir, "account-audio/${session.scope}")
        val partial = java.io.File(dir, "${draft.id}.m4a.partial")
        assertTrue(partial.mkdirs())
        val obstacle = java.io.File(partial, "fixture").apply { writeText("test") }
        assertFalse(scoped.deleteRecording(draft.id))
        assertEquals(draft.sourceEventKey, scoped.find(draft.id)?.sourceEventKey)
        assertTrue(obstacle.delete())
        assertTrue(scoped.deleteRecording(draft.id))
        assertNull(scoped.find(draft.id))
        assertFalse(partial.exists())
    }

    @Test fun aDowngradedServiceLeavesTheAccountDeletionAndItsLocalAudioAlone() {
        val context = RuntimeEnvironment.getApplication()
        val session = AccountSession("https://fixture.test", "owner", "fresh-session", Long.MAX_VALUE)
        val store = MobileMeetingStore(context, session.scope)
        val storage = MemoryCalendarStorage()
        val cal = AccountCalendar(session, storage, store)
        val meeting = UUID.randomUUID().toString()
        val local = store.createDraft("Pending removal", sourceEventKey = meeting)
        AccountRecordingDeletes(storage) { 1L }.stage(meeting, local.id)
        cal.refreshFeatures { _, _, _, _ -> JSONObject().put("userId", session.userId) }
        cal.sync { _, method, _, _ ->
            assertEquals("GET", method)
            JSONObject().put("meetings", JSONArray())
        }
        assertNotNull(cal.recordingDeletes.deadline(meeting, local.id))
        assertNotNull(store.find(local.id))
    }

    @Test fun incomingRemovalUsesMeetingAndAccountOwnershipAndKeepsManualOriginals() {
        val context = RuntimeEnvironment.getApplication()
        val session = AccountSession("https://fixture.test", "owner", "fixture", Long.MAX_VALUE)
        val privateStore = MobileMeetingStore(context, session.scope)
        val personal = MobileMeetingStore(context, personalOwnerScope = session.scope)
        val legacy = MobileMeetingStore(context, personalOwnerScope = null)
        val storage = MemoryCalendarStorage()
        val cal = AccountCalendar(session, storage, privateStore, personalMedia = personal)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", session.userId).put("features", JSONObject().put("recordingDelete", true))
        }
        val meeting = UUID.randomUUID().toString()
        val removed = privateStore.createDraft("Delete", sourceEventKey = meeting)
        val sibling = privateStore.createDraft("Keep", sourceEventKey = meeting)
        val manual = legacy.createDraft("Private original")
        val scoped = personal.createDraft("Bound original")
        personal.bindPersonalTranscription(scoped.id, "${session.scope}/grant")
        storage.commit(mapOf("personal-transcription-${scoped.id}" to "deepgram", "personal-transcription-${manual.id}" to "deepgram"))
        fun removal(meetingId: String, recordingID: String) = JSONObject().put("id", meetingId).put("deleted", false)
            .put("deletedRecordings", JSONArray().put(JSONObject().put("id", recordingID)))
        val rows = JSONArray().put(removal(meeting, removed.id)).put(removal(personalMeetingID(manual.id), manual.id))
            .put(removal(personalMeetingID(scoped.id), scoped.id))
        cal.sync { _, method, _, _ ->
            assertEquals("GET", method)
            JSONObject().put("meetings", rows)
        }
        assertNull(privateStore.find(removed.id))
        assertNotNull(privateStore.find(sibling.id))
        assertNull(personal.find(scoped.id))
        assertNotNull(legacy.find(manual.id))
    }

    @Test fun accountDeleteCanBeUndoneAndReplaysTheSameIdentityAfterLostResponse() {
        val storage = MemoryCalendarStorage()
        var now = 1000L
        val meeting = UUID.randomUUID().toString()
        val recording = UUID.randomUUID().toString()
        val queue = AccountRecordingDeletes(storage) { now }
        queue.stage(meeting, recording)
        val blocked: (String, String, JSONObject?, ByteArray?) -> JSONObject = { _, _, _, _ -> error("Too early") }
        assertFalse(queue.flush({ _, _ -> error("Too early") }, blocked))
        assertTrue(queue.undo(meeting, recording))
        now += AccountRecordingDeletes.UNDO_MS
        assertFalse(queue.flush({ _, _ -> error("Undone") }, blocked))
        queue.stage(meeting, recording)
        val second = AccountRecordingDeletes(storage) { now }
        val other = AccountRecordingDeletes(MemoryCalendarStorage()) { now }
        now += AccountRecordingDeletes.UNDO_MS
        assertFalse(other.flush({ _, _ -> error("Other account") }, blocked))
        assertFalse(second.undo(meeting, recording))
        val local = { m: String, id: String -> assertEquals(meeting, m); assertEquals(recording, id); true }
        val paths = mutableListOf<String>()
        assertThrows(IOException::class.java) { second.flush(local, request = { path, method, _, _ ->
            assertEquals("DELETE", method)
            paths.add(path)
            throw IOException("Lost acknowledgement")
        }) }
        assertNotNull(second.deadline(meeting, recording))
        assertTrue(queue.flush(local, request = { path, _, _, _ -> paths.add(path); JSONObject() }))
        assertEquals(List(2) { "/meetings/$meeting/recordings/$recording" }, paths)
        assertNull(queue.deadline(meeting, recording))
    }
}
