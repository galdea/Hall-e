package app.halle.companion

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.net.URI
import java.security.KeyStore
import java.security.cert.CertificateFactory
import java.util.UUID
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManagerFactory

/** Runs against a pinned loopback fixture or the dedicated staging hostname with platform TLS. */
class NativeAccountInteropTest {
    @get:Rule val tmp = TemporaryFolder()

    @Test fun editMacMeetingAndResumeAndroidUpload() {
        val fixturePath = System.getenv("HALL_E_NATIVE_QA")
        assumeTrue("Run via the native interop runner", !fixturePath.isNullOrBlank())
        val fixtureFile = File(requireNotNull(fixturePath))
        val fixture = JSONObject(fixtureFile.readText())
        val imported = JSONObject(File(fixtureFile.parentFile, "swift-import.json").readText())
        val origin = accountOrigin(fixture.getString("origin"))
        if (!fixture.has("certificate")) {
            require(origin == "https://imbacontext-account-staging.gabriel-aldea.workers.dev")
            require(System.getenv("HALLE_STAGE_ORIGIN") == origin)
            runAccountStory(fixture, origin, imported)
            return
        }
        require(URI(origin).host == "127.0.0.1")
        val certificate = File(fixture.getString("certificate")).inputStream().use {
            CertificateFactory.getInstance("X.509").generateCertificate(it)
        }
        val store = KeyStore.getInstance(KeyStore.getDefaultType()).apply {
            load(null, null)
            setCertificateEntry("test-worker", certificate)
        }
        val trust = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm()).apply { init(store) }
        val tls = SSLContext.getInstance("TLS").apply { init(null, trust.trustManagers, null) }
        val previousFactory = HttpsURLConnection.getDefaultSSLSocketFactory()
        try {
            HttpsURLConnection.setDefaultSSLSocketFactory(tls.socketFactory)
            readMacTranscriptArchive(fixture, origin, fixtureFile.parentFile)
            val phoneLibrary = fixture.getJSONObject("phoneLibrary")
            val libraryOrigin = accountOrigin(phoneLibrary.getString("origin"))
            require(URI(libraryOrigin).host == "127.0.0.1" && libraryOrigin != origin)
            publishLocalPhoneText(phoneLibrary, libraryOrigin, File(fixture.getString("audio")), fixtureFile.parentFile)
            publishLongPhoneText(phoneLibrary, libraryOrigin, File(fixture.getString("audio")), fixtureFile.parentFile)
            runPrivateBackup(fixture, origin, fixtureFile.parentFile)
            exercisePhoneBooking(fixtureFile, fixture, origin)
            runAccountStory(fixture, origin, imported)
        } finally {
            HttpsURLConnection.setDefaultSSLSocketFactory(previousFactory)
        }
    }

    private fun readMacTranscriptArchive(fixture: JSONObject, origin: String, folder: File) {
        val archive = JSONObject(File(folder, "swift-transcript-archive.json").readText())
        val id = archive.getString("meetingId").lowercase(java.util.Locale.ROOT)
        fun client(who: String): AccountCalendar {
            val session = AccountSession.from(origin, fixture.getJSONObject(who))
            val client = AccountCalendar(session, MemoryCalendarStorage(), null)
            client.sync { path, method, body, bytes ->
                AccountTransport.request(origin, path, method, session.token, body, bytes)
            }
            return client
        }
        val phone = client("mobile")
        val capture = phone.cached().single { it.getString("id") == id }
        assertEquals("capture", capture.getString("kind"))
        val item = capture.getJSONArray("recordings").objects().single()
        assertEquals("mac-archive", item.getString("source"))
        assertTrue(hasRemoteTranscript(item))
        assertTrue(item.isNull("transcript"))
        val text = requireNotNull(phone.loadTranscript(id, id) { AccountTransport.requestText(origin, it, phone.session.token) })
        val hash = java.security.MessageDigest.getInstance("SHA-256").digest(text.toByteArray(Charsets.UTF_8)).hex()
        assertEquals(archive.getString("sha256"), hash)
        assertFalse(client("stranger").cached().any { it.getString("id") == id })
    }

    /** Exercises the real Android text queue and HTTP client with a synthetic recognizer and a loopback Worker. */
    private fun publishLocalPhoneText(fixture: JSONObject, origin: String, audio: File, folder: File) {
        val session = AccountSession.from(origin, fixture.getJSONObject("mobile"))
        val stranger = AccountSession.from(origin, fixture.getJSONObject("stranger"))
        val id = UUID.randomUUID().toString()
        val text = "Synthetic on-device phone transcript · uno dos tres 🗣"
        val capture = MobileMeeting(id, "On-device phone transcript", null, 1700000000000L,
            null, null, null, null, MobileMeetingStatus.RECORDED, id + ".m4a", null, null, 20_000, null,
            hallEAccountScope = session.scope)
        val storage = MemoryCalendarStorage()
        val files = AccountTranscriptCache(tmp.newFolder("phone-text-interop"))
        fun client() = AccountCalendar(session, storage, null, phoneRecordings = { listOf(capture) },
            phoneAudio = { requested -> audio.takeIf { requested == id } }, phoneTextFiles = files)
        val send = { path: String, method: String, body: JSONObject?, bytes: ByteArray? ->
            check(bytes == null && "/recordings/" !in path)
            AccountTransport.request(origin, path, method, session.token, body, bytes)
        }
        val phone = client()
        val features = phone.refreshFeatures(send)
        assertTrue(features.transcriptArchive)
        assertTrue(features.transcriptImportQuota)
        assertFalse(features.audioStorage)
        assertTrue(phone.enqueuePersonalRecording(capture, ON_DEVICE_TRANSCRIPTION))
        assertTrue(phone.preparePhoneTranscripts({true}) { file, _ -> assertEquals(audio, file); text })
        assertThrows(LostResponse::class.java) {
            phone.sync { path, method, body, bytes ->
                val reply = send(path, method, body, bytes)
                if ("/imports/" in path) throw LostResponse(path)
                reply
            }
        }
        val resumed = client()
        resumed.sync(send)
        val meeting = personalMeetingID(id)
        val row = resumed.cached().single { it.getString("id") == meeting }
        val imported = row.getJSONArray("recordings").objects().single()
        val recording = imported.getString("id")
        assertEquals("synced", resumed.phoneTranscripts.state(id)?.getString("phase"))
        assertEquals("local-import", imported.getString("source"))
        val readPath = meetingPath(meeting) + "/recordings/" + recording + "/transcript"
        val fetched = AccountTransport.requestText(origin, readPath, session.token)
        assertEquals(text, fetched)
        val denied = assertThrows(AccountHttpError::class.java) { AccountTransport.requestText(origin, readPath, stranger.token) }
        assertEquals(401, denied.status) // The production private roster excludes this otherwise valid identity.
        val digest = java.security.MessageDigest.getInstance("SHA-256").digest(fetched.toByteArray(Charsets.UTF_8)).hex()
        File(folder, "android-local-transcript.json").writeText(JSONObject().put("meetingId", meeting)
            .put("recordingId", recording).put("sha256", digest).toString())
    }

    /** A separate, pre-existing scheduled meeting must remain the only parent of the long transcript. */
    private fun publishLongPhoneText(fixture: JSONObject, origin: String, audio: File, folder: File) {
        val phone = AccountSession.from(origin, fixture.getJSONObject("mobile"))
        val meeting = UUID.randomUUID().toString()
        val recording = UUID.randomUUID().toString()
        val appointment = JSONObject().put("mutationId", UUID.randomUUID().toString()).put("baseRevision", 0)
            .put("kind", "meeting").put("title", "Long synthetic phone transcript")
            .put("startAt", "2020-01-01T09:00:00Z").put("endAt", "2020-01-01T10:00:00Z")
        val original = syntheticLongPhoneText()
        val digest = java.security.MessageDigest.getInstance("SHA-256").digest(original).hex()
        val booked = AccountTransport.request(origin, meetingPath(meeting), "PUT", phone.token, appointment).getJSONObject("meeting")
        val capture = MobileMeeting(recording, "Long synthetic phone transcript", null, 1577869200000L,
            null, null, meeting, null, MobileMeetingStatus.RECORDED, recording + ".m4a", null, null, 20_000, null)
        val storage = MemoryCalendarStorage()
        val files = AccountTranscriptCache(tmp.newFolder("phone-long-text-interop"))
        fun reopen() = AccountCalendar(phone, storage, null, phoneTextFiles = files,
            completedAudioFile = { audio.takeIf { _ -> it == recording } }, linkedRecording = { capture.takeIf { _ -> it == recording } })
        val send = { path: String, method: String, body: JSONObject?, bytes: ByteArray? ->
            check(bytes == null && "/recordings/" !in path)
            check(method != "PUT" || "/imports/" in path)
            AccountTransport.request(origin, path, method, phone.token, body, bytes)
        }
        val first = reopen()
        assertTrue(first.refreshFeatures(send).transcriptImportChunks)
        first.enqueueAudio(meeting, recording, ON_DEVICE_TRANSCRIPTION)
        assertTrue(first.preparePhoneTranscripts({ true }) { _, _ -> original.decodeToString() })
        val readback = { path: String, expected: ByteArray ->
            assertTrue(original.contentEquals(expected))
            AccountTransport.verifyPhoneText(phone, path, expected) {}
        }
        for (point in listOf("/parts/3", "/commit")) {
            assertThrows(LostResponse::class.java) {
                reopen().sync({ path, method, body, bytes ->
                    val result = send(path, method, body, bytes)
                    if (path.endsWith(point)) throw LostResponse(point)
                    result
                }, readback)
            }
        }
        val resumed = reopen()
        resumed.sync(send, readback)
        assertFalse(resumed.preparePhoneTranscripts({ true }) { _, _ -> error("Repeated recognition on replay") })
        assertEquals("synced", resumed.phoneTranscripts.state(recording)?.optString("phase"))
        val item = resumed.cached().single { it.getString("id") == meeting }
        assertEquals(booked.getInt("revision"), item.getInt("revision"))
        assertEquals("meeting", item.getString("kind"))
        val imported = item.getJSONArray("recordings").objects().single()
        val id = UUID.nameUUIDFromBytes("halle-phone-transcript/$recording".toByteArray(Charsets.UTF_8)).toString()
        assertEquals(id, imported.getString("id"))
        assertEquals("local-import", imported.getString("source"))
        assertEquals(original.size, imported.getInt("transcriptBytes"))
        assertEquals(digest, imported.getString("sha256"))
        val path = meetingPath(meeting) + "/recordings/" + id + "/transcript"
        AccountTransport.verifyPhoneText(phone, path, original) {}
        val other = AccountSession.from(origin, fixture.getJSONObject("stranger"))
        val denied = assertThrows(AccountHttpError::class.java) { AccountTransport.verifyPhoneText(other, path, original) {} }
        assertEquals(401, denied.status)
        File(folder, "android-long-local-transcript.json").writeText(JSONObject().put("meetingId", meeting)
            .put("recordingId", id).put("sha256", digest).put("bytes", original.size).toString())
    }

    private fun runPrivateBackup(fixture: JSONObject, origin: String, folder: File) {
        val phone = AccountSession.from(origin, fixture.getJSONObject("mobile"))
        val audio = File(fixture.getString("audio"))
        val id = UUID.randomUUID().toString()
        val recording = MobileMeeting(id, "Synthetic phone recording", null, 1700000000000L,
            null, null, null, null, MobileMeetingStatus.RECORDED, "$id.m4a", null, null, 200, null,
            hallEAccountScope = phone.scope)
        val storage = MemoryCalendarStorage()
        fun client() = AccountCalendar(phone, storage, null, phoneRecordings = { listOf(recording) },
            phoneAudio = { requested -> audio.takeIf { requested == id } })
        val send = { path: String, method: String, body: JSONObject?, bytes: ByteArray? ->
            AccountTransport.request(origin, path, method, phone.token, body, bytes)
        }
        client().refreshFeatures(send)
        // This fixture exercises private storage, independently of the fresh-account cloud default.
        assertTrue(client().enqueuePersonalRecording(recording, PRIVATE_AUDIO))
        assertThrows(LostResponse::class.java) {
            client().sync { path, method, body, bytes ->
                val reply = send(path, method, body, bytes)
                if (path.endsWith("/complete")) throw LostResponse(path)
                reply
            }
        }
        val restarted = client()
        restarted.sync(send)
        val meetingId = personalMeetingID(id)
        val meeting = restarted.cached().single { it.getString("id") == meetingId }
        assertEquals("capture", meeting.getString("kind"))
        val item = meeting.getJSONArray("recordings").objects().single()
        assertEquals("stored", item.getString("status"))
        assertEquals(id, item.getString("id"))
        assertTrue(item.getBoolean("audioAvailable"))
        assertFalse(item.getBoolean("transcriptAvailable"))
        val verified = java.io.ByteArrayOutputStream()
        AccountTransport.readAudio(phone, meetingId, id, item.getString("audioSha256"), verified) { true }
        org.junit.Assert.assertArrayEquals(audio.readBytes(), verified.toByteArray())
        File(folder, "android-storage.json").writeText(JSONObject().put("meetingId", meetingId)
            .put("recordingId", id).put("sha256", item.getString("audioSha256")).toString())
    }

    private fun runAccountStory(fixture: JSONObject, origin: String, imported: JSONObject) {
        val mobile = AccountSession.from(origin, fixture.getJSONObject("mobile"))
        val stranger = AccountSession.from(origin, fixture.getJSONObject("stranger"))
        assertNotEquals(stranger.scope, mobile.scope)
        val meetingId = fixture.getString("meetingId")
        val importedId = imported.getString("meetingId")
        val importedProject = requireNotNull(AccountProject.read(imported.getJSONObject("project")))
        assertNotEquals(meetingId, importedId)
        val path = meetingPath(meetingId)
        val snapshot = AccountTransport.request(origin, snapshotPath(null), token = mobile.token)
        val original = snapshot.getJSONArray("meetings").objects()
        fun importedSelection(meetings: List<JSONObject>) = AccountProject.read(
            meetings.single { it.getString("id") == importedId }.getJSONObject("project")
        )
        assertEquals(importedProject, importedSelection(original))
        val meeting = original.single { it.getString("id") == meetingId }
        val version = snapshot.getString("version")
        assertTrue(AccountTransport.request(origin, snapshotPath(version), token = mobile.token).getBoolean("unchanged"))

        val project = requireNotNull(AccountProject.read(fixture.getJSONObject("project")))
        assertNotEquals(project.id, importedProject.id)
        val change = JSONObject(meeting.toString()).put("baseRevision", meeting.getInt("revision"))
            .put("mutationId", UUID.randomUUID().toString())
        stageProject(change, ProjectChange(project), AccountProject.read(meeting.optJSONObject("project")))
        val body = meetingRequest(change)
        repeat(2) {
            val receipt = AccountTransport.request(origin, path, "PUT", mobile.token, body).getJSONObject("meeting")
            assertTrue(projectSelectionAccepted(change, receipt))
            assertEquals(meeting.getInt("revision") + 1, receipt.getInt("revision"))
            assertEquals(project, AccountProject.read(receipt.getJSONObject("project")))
        }

        val audio = File(fixture.getString("audio"))
        val recordingId = fixture.optString("recordingId", UUID.randomUUID().toString())
        val outbox = tmp.newFile("upload.json")
        outbox.writeText(JSONObject().put("meeting", meetingId).put("provider", "deepgram").put("nextPart", 0).toString())
        fun resume(dropResponseFor: String?) {
            val state = JSONObject(outbox.readText())
            sendAccountRecording(recordingId, state, audio, { endpoint, method, json, bytes ->
                val reply = AccountTransport.request(origin, endpoint, method, mobile.token, json, bytes)
                if (dropResponseFor != null && endpoint.endsWith(dropResponseFor)) {
                    throw LostResponse(dropResponseFor)
                }
                reply
            }) { outbox.writeText(state.toString()) }
        }
        assertThrows(LostResponse::class.java) { resume("/parts/0") }
        assertEquals(0, JSONObject(outbox.readText()).getInt("nextPart"))
        assertThrows(LostResponse::class.java) { resume("/complete") }
        assertTrue(JSONObject(outbox.readText()).getInt("nextPart") > 0)
        resume(null)

        val changed = AccountTransport.request(origin, snapshotPath(version), token = mobile.token)
            .getJSONArray("meetings").objects()
        assertEquals(importedProject, importedSelection(changed))
        val edited = changed.single { it.getString("id") == meetingId }
        assertEquals(project, AccountProject.read(edited.getJSONObject("project")))
        val stored = edited.getJSONArray("recordings").objects().single { it.getString("id") == recordingId }
        val validStates = setOf("queued", "completed", "submitting")
        assertTrue("Unexpected upload status: ${stored.getString("status")}", stored.getString("status") in validStates)
        val other = AccountTransport.request(origin, "/meetings", token = stranger.token)
        assertFalse(other.getJSONArray("meetings").objects().any { it.getString("id") in setOf(meetingId, importedId) })
        val denied = assertThrows(AccountHttpError::class.java) {
            AccountTransport.request(origin, "$path/recordings/$recordingId", token = stranger.token)
        }
        assertEquals(404, denied.status)
    }

    private class LostResponse(endpoint: String) : IOException(endpoint)
}
