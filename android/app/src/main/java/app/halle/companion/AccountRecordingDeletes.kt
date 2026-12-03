package app.halle.companion

import org.json.JSONObject
import java.util.UUID

/** The store belongs to one account and origin. Keep the receipt until a terminal acknowledgement. */
internal class AccountRecordingDeletes(private val storage: CalendarStorage, private val now: () -> Long = System::currentTimeMillis) {
    private fun key(meetingId: String, id: String) = "remove-recording-$meetingId/$id"

    fun deadline(meetingId: String, id: String): Long? = storage.getString(key(meetingId, id))?.toLongOrNull()

    fun stage(meetingId: String, id: String) = synchronized(lock) {
        require(UUID.fromString(meetingId).toString() == meetingId && UUID.fromString(id).toString() == id)
        if (deadline(meetingId, id) == null) check(storage.commit(mapOf(key(meetingId, id) to (now() + UNDO_MS).toString())))
    }

    fun undo(meetingId: String, id: String): Boolean = synchronized(lock) {
        val end = deadline(meetingId, id) ?: return@synchronized false
        end > now() && storage.commit(mapOf(key(meetingId, id) to null))
    }

    fun flush(removeLocal: (String, String) -> Boolean, request: (String, String, JSONObject?, ByteArray?) -> JSONObject): Boolean {
        var changed = false
        for (key in storage.keys("remove-recording-")) {
            val (meeting, recording) = key.removePrefix("remove-recording-").split('/')
            val due = synchronized(lock) { deadline(meeting, recording)?.let { it <= now() } == true }
            if (!due || !removeLocal(meeting, recording)) continue
            val audioKey = "audio-$recording"
            val upload = storage.getString(audioKey)?.let(::JSONObject)
            if (upload?.optString("meeting") == meeting) check(storage.commit(mapOf(audioKey to null)))
            try {
                request(meetingPath(meeting) + "/recordings/" + recording, "DELETE", null, null)
            } catch (error: AccountHttpError) {
                if (error.status != 404 && !(error.status == 410 && error.reason in setOf("recording_deleted", "meeting_deleted"))) throw error
            }
            check(storage.commit(mapOf(key to null, "version" to null)))
            changed = true
        }
        return changed
    }

    companion object {
        const val UNDO_MS = 10_000L
        private val lock = Any()
    }
}
