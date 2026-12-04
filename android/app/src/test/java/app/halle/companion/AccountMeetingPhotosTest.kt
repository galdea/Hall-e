package app.halle.companion

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.IOException
import java.util.UUID

/**
 * The queue a photographed page of notes waits in.
 *
 * These photos are taken where the meeting happened, often with no signal, so the queue has to
 * survive being offline and being killed, and one photo the service will not take must never stop
 * the next one. Every test here is one of those two promises.
 */
class AccountMeetingPhotosTest {
    @get:Rule val tmp = TemporaryFolder()
    private val storage = MemoryCalendarStorage()
    private val meeting = UUID.randomUUID().toString()
    private val other = UUID.randomUUID().toString()
    private val folder by lazy { tmp.newFolder("photos") }
    private val files by lazy { AccountPhotoFiles(folder) }
    private val photos by lazy { AccountMeetingPhotos(storage, files) }
    private fun photo(size: Int = 32) = EncodedPhoto(ByteArray(size) { it.toByte() }, 800, 600)

    /** Sends everything sendable, recording the paths; [fail] decides what the service answers. */
    private fun flush(sendable: (String) -> Boolean = { true }, fail: (String) -> Exception? = { null }):
        Triple<List<String>, Boolean, List<Exception>> {
        val paths = mutableListOf<String>()
        val deferred = mutableListOf<Exception>()
        val any = photos.flush(sendable, { path, _, _ ->
            fail(path)?.let { throw it }
            paths += path
            JSONObject()
        }, { deferred += it })
        return Triple(paths, any, deferred)
    }

    @Test fun aQueuedPhotoKeepsItsBytesAndItsPlaceInTheMeeting() {
        val id = photos.queue(meeting, photo(), now = 2)
        val second = photos.queue(meeting, photo(16), now = 1)
        assertEquals(2, photos.pendingCount(meeting))
        assertEquals(0, photos.pendingCount(other))
        // Oldest first: the pages are uploaded and shown in the order they were photographed.
        assertEquals(listOf(second, id), photos.pending(meeting).map { it.getString("photo") })
        assertEquals(32, photos.bytes(id)?.size)
        assertEquals(setOf(meeting), photos.meetings())
        val row = photos.state(meeting, id)!!
        assertEquals(800, row.getInt("width"))
        assertEquals(600, row.getInt("height"))
        assertNull(photos.state(meeting, UUID.randomUUID().toString()))
    }

    @Test fun aPhotoIsOnlySentOnceAndTakesItsRowAndItsFileWithIt() {
        val id = photos.queue(meeting, photo())
        val (paths, any, deferred) = flush()
        assertEquals(listOf("/meetings/$meeting/photos/$id"), paths)
        assertTrue(any)
        assertTrue(deferred.isEmpty())
        assertEquals(0, photos.pendingCount(meeting))
        assertNull(photos.bytes(id))
        assertFalse(files.file(id)!!.exists())
        assertFalse(flush().second)
    }

    @Test fun thePhotoCarriesTheSizeItWasEncodedAtAndWhereItCameFrom() {
        photos.queue(meeting, photo())
        var seen: Map<String, String> = emptyMap()
        photos.flush({ true }, { _, bytes, headers -> seen = headers; assertEquals(32, bytes.size); JSONObject() }, {})
        assertEquals(mapOf("X-Halle-Width" to "800", "X-Halle-Height" to "600", "X-Halle-Source" to "phone"), seen)
    }

    @Test fun aMeetingTheServiceHasNotAcceptedYetIsSteppedOverRatherThanRefused() {
        val id = photos.queue(meeting, photo())
        val (paths, any, deferred) = flush(sendable = { false })
        assertTrue(paths.isEmpty())
        assertFalse(any)
        assertTrue(deferred.isEmpty())
        // Nothing is lost: it goes out on the cycle after the meeting exists.
        assertEquals(1, photos.pendingCount(meeting))
        assertEquals(listOf(id), flush().first.map { it.substringAfterLast('/') })
    }

    @Test fun onePhotoTheServiceWillNotTakeNeverBlocksTheNext() {
        val refused = photos.queue(meeting, photo(), now = 1)
        val fine = photos.queue(meeting, photo(), now = 2)
        val (paths, any, deferred) = flush(fail = {
            if (it.endsWith(refused)) AccountHttpError(409, "photo_limit") else null
        })
        assertEquals(listOf(fine), paths.map { it.substringAfterLast('/') })
        assertTrue(any)
        assertTrue(deferred.isEmpty())
        assertEquals("photo_limit", photos.state(meeting, refused)?.optString("problem"))
        assertEquals("Esta reunión ya tiene el máximo de $PHOTOS_PER_MEETING fotos.",
            photoProblemText(photos.state(meeting, refused)?.optString("problem")))
        // A marked photo is stepped over for good, until it is retried by hand.
        assertTrue(flush().first.isEmpty())
        photos.retry(meeting, refused)
        assertEquals(listOf(refused), flush().first.map { it.substringAfterLast('/') })
    }

    @Test fun anAccountWithNoRoomLeftMarksThePhotoRatherThanDroppingIt() {
        val id = photos.queue(meeting, photo())
        flush(fail = { AccountHttpError(507, "photo_quota") })
        assertEquals("photo_quota", photos.state(meeting, id)?.optString("problem"))
        assertEquals("Tu cuenta no tiene espacio para más fotos.", photoProblemText("photo_quota"))
        assertNotNull(photos.bytes(id))
    }

    @Test fun aPhotoWithNothingLeftToAttachItToIsDropped() {
        for (status in listOf(404, 410)) {
            val id = photos.queue(meeting, photo())
            flush(fail = { AccountHttpError(status, "gone") })
            assertEquals("$status", 0, photos.pendingCount(meeting))
            assertNull(photos.bytes(id))
        }
    }

    @Test fun aSessionThatEndedBelongsToTheAccountAndNotToThePhoto() {
        val id = photos.queue(meeting, photo())
        assertThrows(AccountHttpError::class.java) {
            photos.flush({ true }, { _, _, _ -> throw AccountHttpError(401, "expired") }, {})
        }
        assertEquals(1, photos.pendingCount(meeting))
        assertNull(photos.state(meeting, id)?.optString("problem")?.ifBlank { null })
    }

    @Test fun beingOfflineLeavesTheQueueExactlyWhereItWas() {
        val id = photos.queue(meeting, photo())
        val (paths, any, deferred) = flush(fail = { IOException("No network") })
        assertTrue(paths.isEmpty())
        assertFalse(any)
        assertEquals(1, deferred.size)
        assertEquals(1, photos.pendingCount(meeting))
        assertNotNull(photos.bytes(id))
        assertEquals(listOf(id), flush().first.map { it.substringAfterLast('/') })
    }

    @Test fun aRowThatOutlivedItsFileIsDroppedWithoutASend() {
        val id = photos.queue(meeting, photo())
        assertTrue(files.file(id)!!.delete())
        val (paths, any, _) = flush()
        assertTrue(paths.isEmpty())
        assertFalse(any)
        assertEquals(0, photos.pendingCount(meeting))
    }

    @Test fun whatWasNeverUploadedCanBeTakenBack() {
        val id = photos.queue(meeting, photo())
        assertTrue(photos.discard(meeting, id))
        assertFalse(photos.discard(meeting, id))
        assertEquals(0, photos.pendingCount(meeting))
        assertNull(photos.bytes(id))
    }

    @Test fun aMeetingThatIsGoneTakesOnlyItsOwnPhotos() {
        val mine = photos.queue(meeting, photo())
        val theirs = photos.queue(other, photo())
        photos.forgetMeeting(meeting)
        assertEquals(0, photos.pendingCount(meeting))
        assertNull(photos.bytes(mine))
        assertEquals(1, photos.pendingCount(other))
        assertNotNull(photos.bytes(theirs))
    }

    @Test fun aFileNoRowClaimsIsSweptAway() {
        val kept = photos.queue(meeting, photo())
        val orphan = UUID.randomUUID().toString()
        files.write(orphan, ByteArray(4))
        // A write interrupted halfway leaves a .partial behind; it belongs to no row either.
        java.io.File(folder, UUID.randomUUID().toString() + ".jpg.partial").writeBytes(ByteArray(4))
        photos.sweep()
        assertNotNull(photos.bytes(kept))
        assertNull(photos.bytes(orphan))
        assertEquals(listOf("$kept.jpg"), folder.list()!!.toList())
    }

    @Test fun onlyAnIdThisPhoneCouldHaveChosenNamesAFile() {
        for (bad in listOf("", "..", "../escape", "not-a-uuid", UUID.randomUUID().toString() + ".jpg")) {
            assertThrows(bad, IllegalArgumentException::class.java) { files.file(bad) }
            assertThrows(bad, IllegalArgumentException::class.java) { photoPath(meeting, bad) }
        }
    }

    @Test fun aCalendarWithNoPhotoStorageHoldsNoPhotos() {
        val nowhere = AccountMeetingPhotos(MemoryCalendarStorage(), AccountPhotoFiles(null))
        assertThrows(IOException::class.java) { nowhere.queue(meeting, photo()) }
        assertEquals(0, nowhere.pendingCount(meeting))
    }
}
