package app.halle.companion

import android.content.Context
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.util.UUID

/** `…/meetings/{m}/photos/{p}`. The photo id is this phone's own UUID, lower case as the service keys it. */
internal fun photoPath(meetingId: String, photoId: String): String {
    val id = UUID.fromString(photoId).toString()
    require(id.equals(photoId, true))
    return meetingPath(meetingId) + "/photos/" + id
}

/**
 * The re-encoded photos waiting to be uploaded, as files, one account's worth per directory.
 *
 * They live in no-backup storage beside the account's transcripts: a photograph of someone's notes
 * is as private as the transcript it belongs to, and neither belongs in a cloud backup of the phone.
 */
internal class AccountPhotoFiles(private val directory: File?) {
    constructor(context: Context, scope: String) : this(File(context.noBackupFilesDir, "account-photos/" +
        scope.also { require(it.matches(Regex("[0-9a-f]{64}"))) }))

    private fun name(photoId: String): String {
        val id = UUID.fromString(photoId).toString()
        require(id.equals(photoId, true))
        return "$id.jpg"
    }

    /** Null where no directory was given: a calendar built without photo storage holds no photos. */
    fun file(photoId: String): File? = directory?.let { File(it, name(photoId)) }

    fun write(photoId: String, bytes: ByteArray) {
        val folder = directory ?: throw IOException("Photo storage is not configured")
        if (!folder.isDirectory && !folder.mkdirs()) throw IOException("Photo storage is unavailable")
        val partial = File(folder, name(photoId) + ".partial")
        partial.writeBytes(bytes)
        if (!partial.renameTo(File(folder, name(photoId)))) {
            partial.delete()
            throw IOException("Photo storage is unavailable")
        }
    }

    fun read(photoId: String): ByteArray? = file(photoId)?.takeIf { it.isFile }?.let {
        runCatching { it.readBytes() }.getOrNull()
    }

    fun delete(photoId: String) { file(photoId)?.delete() }

    /** Removes anything not still queued, including a write interrupted halfway. */
    fun retain(photoIds: Set<String>) {
        val keep = photoIds.map { "${it.lowercase(java.util.Locale.ROOT)}.jpg" }.toSet()
        directory?.listFiles()?.forEach { if (it.name !in keep) it.delete() }
    }
}

/**
 * Photos waiting to reach the account, one outbox row per photo.
 *
 * Paper notes are photographed where the meeting happened — a client's office, a café, a site visit
 * — so the upload has to survive being offline and being killed. Each photo is its own item: one
 * the service will not take is marked and stepped over, exactly as a refused audio upload is, and
 * never blocks the next.
 *
 * The id is chosen here, so a retry sends the same bytes to the same place and the service replays
 * its own answer instead of attaching the photo twice.
 */
internal class AccountMeetingPhotos(private val storage: CalendarStorage, private val files: AccountPhotoFiles) {
    private fun key(meetingId: String, photoId: String) = "photo-$meetingId/$photoId"

    private fun rowsFor(prefix: String) = storage.keys(prefix).mapNotNull { key ->
        storage.getString(key)?.let { runCatching { JSONObject(it) }.getOrNull() }?.takeIf {
            it.has("meeting") && it.has("photo")
        }
    }

    /** Everything still queued for [meetingId], oldest first, as the gallery shows them. */
    fun pending(meetingId: String): List<JSONObject> =
        rowsFor("photo-$meetingId/").sortedBy { it.optLong("queuedAt") }

    fun pendingCount(meetingId: String): Int = storage.keys("photo-$meetingId/").size

    /** Every meeting with something still queued. */
    fun meetings(): Set<String> = rowsFor("photo-").map { it.getString("meeting") }.toSet()

    /** The re-encoded bytes of a photo still queued, for showing it before it has been uploaded. */
    fun bytes(photoId: String): ByteArray? = files.read(photoId)

    fun state(meetingId: String, photoId: String): JSONObject? =
        storage.getString(key(meetingId, photoId))?.let { runCatching { JSONObject(it) }.getOrNull() }

    /** Queues one re-encoded photo. The bytes are written before the row, so no row is ever empty. */
    fun queue(meetingId: String, photo: EncodedPhoto, now: Long = System.currentTimeMillis()): String {
        val photoId = UUID.randomUUID().toString()
        require(photo.bytes.isNotEmpty() && photo.bytes.size <= PHOTO_MAX_BYTES)
        require(photo.width in 1..99999 && photo.height in 1..99999)
        files.write(photoId, photo.bytes)
        val row = JSONObject().put("meeting", meetingId).put("photo", photoId).put("bytes", photo.bytes.size)
            .put("width", photo.width).put("height", photo.height).put("queuedAt", now)
        if (!storage.commit(mapOf(key(meetingId, photoId) to row.toString()))) {
            files.delete(photoId)
            throw IOException("Phone storage is unavailable")
        }
        return photoId
    }

    /** Drops a photo that never reached the account, bytes and row together. */
    fun discard(meetingId: String, photoId: String): Boolean {
        if (state(meetingId, photoId) == null) return false
        check(storage.commit(mapOf(key(meetingId, photoId) to null)))
        files.delete(photoId)
        return true
    }

    fun retry(meetingId: String, photoId: String) {
        val row = state(meetingId, photoId) ?: return
        row.remove("problem")
        check(storage.commit(mapOf(key(meetingId, photoId) to row.toString())))
    }

    /** Forgets everything queued for one meeting, for a meeting the account says is gone. */
    fun forgetMeeting(meetingId: String) {
        val keys = storage.keys("photo-$meetingId/")
        if (keys.isEmpty()) return
        check(storage.commit(keys.associateWith { null }))
        sweep()
    }

    /** Deletes photo files no row still refers to. */
    fun sweep() = files.retain(rowsFor("photo-").map { it.getString("photo") }.toSet())

    /**
     * Sends every queued photo that can be sent. [sendable] decides per meeting: a meeting the
     * service has not accepted yet, or has deleted, is skipped rather than refused.
     *
     * A refusal the service will keep repeating marks that one photo and moves on; anything worth
     * another cycle goes to [defer], which leaves the row where it is. A 401 belongs to the session,
     * not to a photo, and always propagates.
     */
    fun flush(sendable: (String) -> Boolean, send: (String, ByteArray, Map<String, String>) -> JSONObject,
              defer: (Exception) -> Unit): Boolean {
        var sent = false
        for (row in rowsFor("photo-")) {
            val meetingId = row.getString("meeting")
            val photoId = row.getString("photo")
            if (row.has("problem") || !sendable(meetingId)) continue
            val bytes = files.read(photoId)
            if (bytes == null) {
                // The row outlived its file: nothing can be sent for it, ever.
                check(storage.commit(mapOf(key(meetingId, photoId) to null)))
                continue
            }
            try {
                send(photoPath(meetingId, photoId), bytes, mapOf(
                    "X-Halle-Width" to row.getInt("width").toString(),
                    "X-Halle-Height" to row.getInt("height").toString(),
                    "X-Halle-Source" to "phone"))
                check(storage.commit(mapOf(key(meetingId, photoId) to null, "version" to null)))
                files.delete(photoId)
                sent = true
            } catch (error: AccountHttpError) {
                if (error.status == 401) throw error
                when {
                    // The meeting or the photo is gone: there is nothing left to attach it to.
                    error.status == 410 || error.status == 404 -> {
                        check(storage.commit(mapOf(key(meetingId, photoId) to null)))
                        files.delete(photoId)
                    }
                    // Out of room for photos, or this meeting is full: keep the photo and say so.
                    error.status == 507 || permanentAccountFailure(error.status) ->
                        check(storage.commit(mapOf(key(meetingId, photoId) to row.put("problem",
                            error.reason ?: error.status.toString()).toString())))
                    else -> defer(error)
                }
            } catch (error: IOException) {
                defer(error)
            }
        }
        return sent
    }
}

/** Why one queued photo is not moving, in the phone's own words. */
internal fun photoProblemText(problem: String?): String = when (problem) {
    null -> "Pendiente de subir a tu cuenta."
    "photo_limit" -> "Esta reunión ya tiene el máximo de $PHOTOS_PER_MEETING fotos."
    "photo_quota" -> "Tu cuenta no tiene espacio para más fotos."
    "photo_too_large", "413" -> "Esta foto es demasiado grande para tu cuenta."
    "photo_conflict" -> "Esta foto ya está en tu cuenta con otro contenido."
    else -> "No se pudo subir esta foto a tu cuenta."
}
