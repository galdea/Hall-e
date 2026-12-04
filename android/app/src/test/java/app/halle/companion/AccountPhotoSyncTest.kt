package app.halle.companion

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.time.Instant
import java.util.UUID

/**
 * Photos across a sync cycle, where the meeting they belong to is still on its way.
 *
 * Paper notes are photographed while the meeting is being created, so the ordinary case is a photo
 * queued against a meeting the service has never heard of. It has to wait for the meeting, go up
 * right after it, and disappear only if the meeting itself is abandoned.
 */
class AccountPhotoSyncTest {
    @get:Rule val tmp = TemporaryFolder()
    private val session = AccountSession("https://account.invalid", "user-1", "tok", Long.MAX_VALUE)
    private val storage = MemoryCalendarStorage()
    private val files by lazy { AccountPhotoFiles(tmp.newFolder("photos")) }
    private val cal by lazy {
        AccountCalendar(session, storage, null, recoverAudio = {}, completedAudioFile = { null }, photoFiles = files)
    }
    private val id = UUID.randomUUID().toString()
    private val start = Instant.parse("2026-11-20T10:00:00Z")
    private val end = start.plusSeconds(1800)

    private fun row(revision: Int = 1, deleted: Boolean = false, photos: JSONArray = JSONArray()) =
        JSONObject().put("id", id).put("title", if (deleted) "" else "Visita a terreno")
            .put("startAt", start.toString()).put("endAt", end.toString())
            .put("revision", revision).put("deleted", deleted).put("recordings", JSONArray()).put("photos", photos)

    private fun enablePhotos() {
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", session.userId).put("features", JSONObject().put("meetingPhotos", true))
        }
    }

    private fun photo() = EncodedPhoto(ByteArray(24) { it.toByte() }, 1200, 900)

    /** Runs one cycle, recording the photo paths sent and answering every request plainly. */
    private fun sync(answer: (String, String, JSONObject?) -> JSONObject): List<String> {
        val sentPhotos = mutableListOf<String>()
        cal.sync({ path, method, body, _ -> answer(path, method, body) }, null,
            sendPhoto = { path, _, _ -> sentPhotos += path; JSONObject() })
        return sentPhotos
    }

    @Test fun aPhotoWaitsForItsMeetingAndGoesUpOnTheCycleThatAcceptsIt() {
        enablePhotos()
        cal.stage(id, "Visita a terreno", start, end, base = 0, deleting = false)
        val photoId = cal.photos.queue(id, photo())

        // The meeting is still in the outbox: nothing can be attached to it yet.
        var put = 0
        val waiting = mutableListOf<String>()
        // A cycle that ends in a retryable failure still rethrows it; what matters is what was sent.
        assertThrows(AccountHttpError::class.java) {
            waiting += sync { _, method, _ ->
                if (method == "PUT") { put++; throw AccountHttpError(503, "busy") }
                JSONObject().put("meetings", JSONArray())
            }
        }
        assertEquals(1, put)
        assertTrue(waiting.isEmpty())
        assertEquals(1, cal.photos.pendingCount(id))

        // The accepted PUT puts the meeting in the snapshot, and the photo goes up in the same cycle.
        val sent = sync { _, method, _ ->
            if (method == "PUT") JSONObject().put("meeting", row(revision = 1))
            else JSONObject().put("meetings", JSONArray().put(row(revision = 1)))
        }
        assertNull(cal.pending(id))
        assertEquals(listOf("/meetings/$id/photos/$photoId"), sent)
        assertEquals(0, cal.photos.pendingCount(id))
        assertTrue(sync { _, _, _ -> JSONObject().put("meetings", JSONArray().put(row(revision = 1))) }.isEmpty())
    }

    @Test fun discardingAMeetingTheAccountNeverHadTakesItsPhotosWithIt() {
        enablePhotos()
        cal.stage(id, "Visita a terreno", start, end, base = 0, deleting = false)
        val photoId = cal.photos.queue(id, photo())
        cal.discard(id)
        assertEquals(0, cal.photos.pendingCount(id))
        assertNull(cal.photos.bytes(photoId))
    }

    @Test fun discardingAnEditToAnExistingMeetingKeepsItsPhotos() {
        enablePhotos()
        storage.commit(mapOf("snapshot" to JSONArray().put(row(revision = 1)).toString()))
        cal.stage(id, "Otro título", start, end, base = 1, deleting = false)
        val photoId = cal.photos.queue(id, photo())
        cal.discard(id)
        assertEquals(1, cal.photos.pendingCount(id))
        assertNotNull(cal.photos.bytes(photoId))
        assertEquals(listOf("/meetings/$id/photos/$photoId"),
            sync { _, _, _ -> JSONObject().put("meetings", JSONArray().put(row(revision = 1))) })
    }

    @Test fun aMeetingTheAccountDeletedDropsTheQueuedPhotosRatherThanRetryingThem() {
        enablePhotos()
        // The phone has already been told the meeting is gone; the photo was queued before that.
        storage.commit(mapOf("snapshot" to JSONArray().put(row(revision = 2, deleted = true)).toString()))
        val photoId = cal.photos.queue(id, photo())
        val sent = sync { _, _, _ -> JSONObject().put("meetings", JSONArray().put(row(revision = 2, deleted = true))) }
        assertTrue(sent.isEmpty())
        assertEquals(0, cal.photos.pendingCount(id))
        assertNull(cal.photos.bytes(photoId))
    }

    @Test fun aServiceWithoutPhotosIsNeverSentOne() {
        storage.commit(mapOf("snapshot" to JSONArray().put(row(revision = 1)).toString()))
        cal.photos.queue(id, photo())
        assertFalse(cal.features().meetingPhotos)
        assertTrue(sync { _, _, _ -> JSONObject().put("meetings", JSONArray().put(row(revision = 1))) }.isEmpty())
        assertEquals(1, cal.photos.pendingCount(id))
    }

    @Test fun whatTheAccountHoldsSurvivesAnEditSentFromThisPhone() {
        enablePhotos()
        val held = JSONArray().put(JSONObject().put("id", UUID.randomUUID().toString()).put("bytes", 1024))
        storage.commit(mapOf("snapshot" to JSONArray().put(row(revision = 1, photos = held)).toString()))
        cal.stage(id, "Otro título", start, end, base = 1, deleting = false)
        assertThrows(AccountHttpError::class.java) {
            sync { _, method, _ ->
                // The accepted meeting comes back without its photos, as the PUT reply does.
                if (method == "PUT") JSONObject().put("meeting", row(revision = 2).apply { remove("photos") })
                else throw AccountHttpError(503, "busy")
            }
        }
        assertEquals(held.toString(), cal.cached().single().getJSONArray("photos").toString())
        assertEquals(50 - 1, cal.photoRoom(id))
    }

    @Test fun theRoomLeftCountsWhatIsHeldAndWhatIsQueued() {
        enablePhotos()
        val held = JSONArray()
        repeat(48) { held.put(JSONObject().put("id", UUID.randomUUID().toString())) }
        storage.commit(mapOf("snapshot" to JSONArray().put(row(revision = 1, photos = held)).toString()))
        assertEquals(2, cal.photoRoom(id))
        cal.photos.queue(id, photo())
        assertEquals(1, cal.photoRoom(id))
        cal.photos.queue(id, photo())
        assertEquals(0, cal.photoRoom(id))
        // A meeting this phone has never heard of is not treated as full.
        assertEquals(PHOTOS_PER_MEETING, cal.photoRoom(UUID.randomUUID().toString()))
    }
}
