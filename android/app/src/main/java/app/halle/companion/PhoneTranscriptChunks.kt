package app.halle.companion

import org.json.JSONObject
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest

internal class PhoneTextIntegrityException : IOException("Imba-Context no confirmó la copia exacta de esta transcripción.")

/** A large text import is immutable. The service cursor and exact digest survive app restarts and lost replies. */
internal fun publishPhoneTextParts(meeting: String, recording: String, bytes: ByteArray,
    request: (String, String, JSONObject?, ByteArray?) -> JSONObject, verifyReadback: (String, ByteArray) -> Unit): String {
    require(bytes.size in 1..MAX_TRANSCRIPT_BYTES)
    val digest = MessageDigest.getInstance("SHA-256").digest(bytes).hex()
    val path = meetingPath(meeting) + "/imports/" + recording + "/uploads/" + digest
    val offsets = mutableListOf(0)
    while (offsets.last() < bytes.size) {
        var end = minOf(offsets.last() + 64 * 1024, bytes.size)
        while (end < bytes.size && (bytes[end].toInt() and 0xc0) == 0x80) end--
        check(end > offsets.last())
        offsets.add(end)
    }
    val parts = offsets.lastIndex
    val manifest = JSONObject().put("consent", true).put("sha256", digest).put("bytes", bytes.size).put("parts", parts)
    val begin = request(path, "PUT", manifest, null)
    val receipt = if (begin.has("nextPart")) {
        var next = phonePartCursor(begin, 0, parts)
        try {
            while (next < parts) {
                val data = bytes.decodeToString(offsets[next], offsets[next + 1], throwOnInvalidSequence = true)
                val part = request(path + "/parts/" + next, "PUT", JSONObject().put("type", "text").put("data", data), null)
                next = phonePartCursor(part, next + 1, parts)
            }
            request(path + "/commit", "POST", JSONObject(), null)
        } catch (error: AccountHttpError) {
            if (error.reason in setOf("archive_upload_expired", "archive_part_out_of_order", "archive_incomplete")) {
                throw IOException("La transferencia se reanudará desde la última parte confirmada.", error)
            }
            throw error
        }
    } else begin
    if (receipt.optString("meetingId") != meeting || receipt.optString("recordingId") != recording ||
        receipt.optString("sha256") != digest || phoneInteger(receipt, "bytes") != bytes.size.toLong()) {
        throw PhoneTextIntegrityException()
    }
    try {
        verifyReadback(meetingPath(meeting) + "/recordings/" + recording + "/transcript", bytes)
    } catch (error: AccountHttpError) {
        // A missing read immediately after an acknowledged commit is inconclusive. Recheck via begin + GET.
        if (error.status == 404) throw IOException("Aún no se pudo confirmar la copia de Imba-Context.", error)
        throw error
    }
    return digest
}

private fun phoneInteger(json: JSONObject, key: String): Long? = when (val value = json.opt(key)) {
    is Int -> value.toLong()
    is Long -> value
    else -> null
}

private fun phonePartCursor(reply: JSONObject, minimum: Int, maximum: Int): Int {
    val cursor = phoneInteger(reply, "nextPart")
    if (cursor == null || cursor !in minimum.toLong()..maximum.toLong()) throw IOException("Imba-Context devolvió una posición de transferencia no válida.")
    return cursor.toInt()
}

/** Compare raw streamed bytes, including embedded NUL and multibyte sequences, without decoding a second copy. */
internal fun verifyPhoneTextStream(type: String?, input: InputStream, expected: ByteArray, requireOwner: () -> Unit) {
    if (!type?.substringBefore(';').equals("text/plain", ignoreCase = true)) throw IOException("Respuesta de transcripción no válida.")
    val buffer = ByteArray(64 * 1024)
    var offset = 0
    while (true) {
        requireOwner()
        val count = input.read(buffer)
        if (count < 0) break
        if (count > expected.size - offset) throw IOException("La transcripción recibida tiene un tamaño diferente.")
        for (index in 0 until count) if (buffer[index] != expected[offset + index]) {
            throw PhoneTextIntegrityException()
        }
        offset += count
    }
    requireOwner()
    if (offset != expected.size) throw IOException("La transcripción recibida está incompleta.")
}
