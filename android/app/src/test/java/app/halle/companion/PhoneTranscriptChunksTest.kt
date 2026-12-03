package app.halle.companion

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.security.MessageDigest
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** A surrogate pair crosses byte 65,536. NUL, accents and a line break follow it. */
internal fun syntheticLongPhoneText(size: Int = MAX_TRANSCRIPT_BYTES): ByteArray {
    val bytes = ByteArray(size) { 'z'.code.toByte() }
    val prefixEnd = 65_535
    bytes.fill('A'.code.toByte(), 0, prefixEnd)
    "🗣é\u0000\n".toByteArray(Charsets.UTF_8).copyInto(bytes, prefixEnd)
    return bytes
}

class PhoneTranscriptChunksTest {
    @get:Rule val tmp = TemporaryFolder()

    @Test fun eightMiBResumesAnOlderOptInAcrossLostPartCommitAndWrongReadback() {
        val original = syntheticLongPhoneText()
        val text = original.decodeToString()
        val digest = MessageDigest.getInstance("SHA-256").digest(original).hex()
        val localID = UUID.randomUUID().toString()
        val meeting = UUID.randomUUID().toString()
        val expectedID = UUID.nameUUIDFromBytes("halle-phone-transcript/$localID".toByteArray()).toString()
        val storage = MemoryCalendarStorage()
        val files = AccountTranscriptCache(tmp.newFolder())
        val recording = tmp.newFile().apply { writeBytes(byteArrayOf(8, 9, 10)) }
        var capable = false
        fun reopen() = PhoneTranscriptQueue(storage, files, { true }, { capable })
        val initial = reopen()
        assertTrue(initial.enqueue(localID, meeting, false))
        initial.recognize(localID, recording, { true }) { _, _ -> text }
        assertEquals("too_large",initial.state(localID)?.optString("problem"))
        assertFalse(initial.readyForService(localID))
        assertEquals(text, initial.localText(localID))
        capable = true
        assertTrue(reopen().readyForService(localID))
        assertFalse(reopen().publish(localID, { _, _, _, _ -> throw AccountHttpError(507, "archive_quota") }, { _, _ ->
            fail("An over-quota upload must not attempt readback")
        }))
        assertEquals("quota", reopen().state(localID)?.optString("problem"))
        reopen().retry(localID)

        val base = "/meetings/$meeting/imports/$expectedID/uploads/$digest"
        val received = ByteArrayOutputStream()
        val receipt = JSONObject().put("meetingId",meeting).put("recordingId",expectedID).put("bytes",original.size).put("sha256",digest)
        var cursor = 0
        var parts = 0
        var commits = 0
        val starts = mutableListOf<Int>()
        val request = { path: String, method: String, body: JSONObject?, audio: ByteArray? ->
            assertNull(audio)
            val data = requireNotNull(body)
            when {
                path == base -> {
                    assertEquals("PUT",method)
                    assertEquals(digest,data.getString("sha256"))
                    assertTrue(data.getBoolean("consent"))
                    assertEquals(original.size,data.getInt("bytes"))
                    parts = data.getInt("parts")
                    starts += cursor
                    if (commits == 0) JSONObject().put("nextPart",cursor) else receipt
                }
                path == base + "/commit" -> {
                    assertEquals("POST",method)
                    assertEquals(parts,cursor)
                    assertArrayEquals(original,received.toByteArray())
                    commits++
                    throw IOException("Synthetic committed reply lost")
                }
                else -> {
                    assertEquals("PUT",method)
                    assertEquals(base + "/parts/" + cursor,path)
                    assertEquals("text",data.getString("type"))
                    val chunk = data.getString("data").toByteArray(Charsets.UTF_8)
                    assertTrue(chunk.size in 1..65_536)
                    received.write(chunk)
                    cursor++
                    if (cursor == 4) throw IOException("Synthetic part reply lost")
                    JSONObject().put("nextPart",cursor)
                }
            }
        }
        val correctRead = { path: String, expected: ByteArray ->
            assertEquals("/meetings/$meeting/recordings/$expectedID/transcript",path)
            verifyPhoneTextStream("text/plain; charset=utf-8", received.toByteArray().inputStream(), expected) {}
        }
        repeat(2) {
            val restarted = reopen()
            assertThrows(IOException::class.java) { restarted.publish(localID,request,correctRead) }
            assertEquals("ready",restarted.state(localID)?.optString("phase"))
        }
        // The receipt is valid. The real readback check still rejects a substituted, same-size body.
        assertFalse(reopen().publish(localID, request, { _, expected ->
            val wrong = received.toByteArray().apply { this[lastIndex] = 'X'.code.toByte() }
            verifyPhoneTextStream("text/plain",wrong.inputStream(),expected) {}
        }))
        assertEquals("integrity",reopen().state(localID)?.optString("problem"))
        reopen().retry(localID)
        assertTrue(reopen().publish(localID,request,correctRead))
        assertEquals(listOf(0,4,parts,parts),starts)
        assertEquals(1,commits)
        assertEquals("synced",reopen().state(localID)?.optString("phase"))
        assertEquals(expectedID,reopen().state(localID)?.optString("importId"))
        assertEquals(digest, reopen().state(localID)?.optString("sha256"))
        assertEquals(original.size, reopen().state(localID)?.getInt("bytes"))
        assertEquals(text,reopen().localText(localID))
        assertArrayEquals(byteArrayOf(8,9,10),recording.readBytes())
    }

    @Test fun expiredDraftRetriesTheSameTargetAndRefusesUnverifiedAcknowledgements() {
        val bytes = syntheticLongPhoneText(600_000)
        val meeting = UUID.randomUUID().toString()
        val recording = UUID.randomUUID().toString()
        var attempts = 0
        val expired = assertThrows(IOException::class.java) {
            publishPhoneTextParts(meeting,recording,bytes,{ _,_,_,_ ->
                if (attempts++ == 0) JSONObject().put("nextPart",0)
                else throw AccountHttpError(404,"archive_upload_expired")
            },{ _,_ -> fail("Expired draft must not reach readback") })
        }
        assertEquals("archive_upload_expired",(expired.cause as AccountHttpError).reason)
        assertThrows(PhoneTextIntegrityException::class.java) {
            publishPhoneTextParts(meeting,recording,bytes,{ _,_,_,_ ->
                JSONObject().put("meetingId",UUID.randomUUID().toString()).put("recordingId",recording)
                    .put("bytes",bytes.size).put("sha256",MessageDigest.getInstance("SHA-256").digest(bytes).hex())
            },{ _,_ -> fail("Wrong target must not reach readback") })
        }
        var chunks = 0
        assertThrows(IOException::class.java) {
            verifyPhoneTextStream("text/plain",bytes.inputStream(),bytes) {
                if (++chunks == 3) throw IOException("Session changed during readback")
            }
        }
    }
}
