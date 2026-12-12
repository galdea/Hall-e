package app.halle.companion

import android.app.Activity
import android.content.Intent
import android.net.Uri
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.File
import java.io.IOException
import java.time.Instant
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ProductionReadinessAndroidTest {
    private val app get() = RuntimeEnvironment.getApplication()

    private fun clearFileProviderCache() {
        runCatching {
            val field = androidx.core.content.FileProvider::class.java.getDeclaredField("sCache")
            field.isAccessible = true
            (field.get(null) as? MutableMap<*, *>)?.clear()
        }
    }

    @Test fun markdownShareAlwaysAttachesActualMdFileViaExtraStreamNeverExtraText() {
        // FileProvider caches configured roots per authority across Robolectric tests even though each test
        // gets a fresh temporary cacheDir; reset before and after so no other test (e.g. MeetingPhotoActionsTest)
        // inherits this test's temporary cacheDir root.
        clearFileProviderCache()
        try {
            val activity = Robolectric.buildActivity(Activity::class.java).create().get()
            val messages = mutableListOf<String>()
            val actions = TranscriptMarkdownActions(activity) { messages += it }
            val markdown = TranscriptMarkdown.document(
                title = "Revisión rápida",
                project = "Imba-Context",
                participants = listOf("Ana", "Luis"),
                notes = "Confirmar entrega.",
                summary = "Todo listo para staging.",
                actionItems = listOf("Subir build"),
                body = "[0:00:01.000–0:00:03.000 · S0] Hola.",
            )
            // Deliberately tiny (< 300 chars) to prove even short transcripts NEVER fall back to EXTRA_TEXT.
            assertTrue(markdown.length < 500)
            val fileName = "2026-07-13 Revisión rápida.md"
            val subject = TranscriptMarkdown.subject("Revisión rápida")

            actions.share(markdown, fileName, subject)
            assertTrue("No error messages expected: $messages", messages.isEmpty())

            val chooser = shadowOf(activity).nextStartedActivity
            assertNotNull(chooser)
            assertEquals(Intent.ACTION_CHOOSER, chooser.action)
            @Suppress("DEPRECATION")
            val target = chooser.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
            assertNotNull(target)
            assertEquals(Intent.ACTION_SEND, target!!.action)
            assertEquals("text/markdown", target.type)
            assertEquals(subject, target.getStringExtra(Intent.EXTRA_SUBJECT))
            assertNull("Transcript Markdown must NEVER be dumped as plain EXTRA_TEXT", target.getStringExtra(Intent.EXTRA_TEXT))
            @Suppress("DEPRECATION")
            val streamUri = target.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
            assertNotNull("Must ALWAYS attach .md file via EXTRA_STREAM", streamUri)
            assertEquals("content", streamUri!!.scheme)
            assertTrue(streamUri.toString().endsWith(".md"))
            assertTrue((target.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION) != 0)
            assertNotNull(target.clipData)

            val staged = File(File(activity.cacheDir, "transcript-exports"), fileName)
            assertTrue(staged.isFile)
            assertEquals(markdown, staged.readText(Charsets.UTF_8))
        } finally {
            clearFileProviderCache()
        }
    }

    @Test fun availableProcessorsSurviveCachingAndNeverOverrideConsent() {
        fun read(value: Any): AccountFeatures {
            val features = JSONObject().put("audioStorage", true).put("transcriptArchive", true)
                .put("recordingProviders", value)
            val parsed = AccountFeatures.from(JSONObject().put("features", features))
            return AccountFeatures.from(JSONObject().put("features", parsed.json()))
        }
        val current = read(JSONArray().put("speechmatics:eu1").put("deepgram"))
        assertEquals(listOf("deepgram", "speechmatics", ON_DEVICE_TRANSCRIPTION), current.transcriptionProviders(false))
        assertEquals(ON_DEVICE_TRANSCRIPTION, current.meetingProvider(null, false))
        assertNull(current.meetingProvider(null, true))
        assertNull(current.meetingProvider("elevenlabs", true))
        assertEquals("speechmatics", current.meetingProvider("speechmatics", true))
        for (bad in listOf(JSONArray(), JSONArray().put("speechmatics:us1"), "malformed")) {
            assertEquals(listOf(ON_DEVICE_TRANSCRIPTION), read(bad).transcriptionProviders(false))
        }
    }

    @Test fun newContractKeepsAudioLocalUntilAProviderIsChosen() {
        val owner = AccountSession("https://account.example.test", "trial-user", "tok-2", Long.MAX_VALUE)
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", true).put("transcriptArchive", true)
                .put("recordingProviders", JSONArray().put("deepgram")))
        }
        val queue = cal.personalTranscriptions
        queue.setDefault("elevenlabs", explicit = false)
        fun next() = queue.adoptAutomaticDefault(true, true, false, requireProviderChoice = true)
        val local = requireNotNull(next())
        assertEquals(ON_DEVICE_TRANSCRIPTION, local.provider)
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val draft = store.createDraft("Reunión local", adHoc = true)
        store.bindPersonalTranscription(draft.id, local.id)
        val partial = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id))
        partial.writeBytes(byteArrayOf(1, 2, 3, 4))
        assertTrue(store.completeRecording(draft.id, partial, 8_000L))
        cal.offerAutomaticPersonalRecordings()
        assertNull(cal.upload(draft.id))
        assertTrue(cal.phoneTranscripts.state(draft.id)?.optBoolean("onDeviceOnly") == true)
        queue.setDefault("deepgram")
        assertEquals("deepgram", next()?.provider)
        queue.setDefault(null)
        assertNull(next())
    }

    @Test fun signedInAccountWithCloudAudioStorageAutomaticallyQueuesCloudTranscription() {
        val owner = AccountSession("https://account.example.test", "cloud-user", "tok-1", Long.MAX_VALUE)
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", true)
                .put("transcriptArchive", true)
                .put("projectSync", true)
                .put("audioDelivery", true)
                .put("recordingRequeue", true))
        }
        assertTrue(cal.features().audioDelivery)
        assertTrue(cal.features().recordingRequeue)

        // Legacy service without a processor list retains its previous default.
        val consent = cal.personalTranscriptions.adoptAutomaticDefault(
            audioStorage = true, transcriptArchive = true, usedPhone = true,
        )
        assertEquals(DEFAULT_CLOUD_TRANSCRIPTION_PROVIDER, consent?.provider)

        // Complete a recording and verify offerAutomaticPersonalRecordings queues cloud upload with zero button clicks.
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val draft = store.createDraft("Reunión automática", adHoc = true)
        store.bindPersonalTranscription(draft.id, consent?.id)
        val partial = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id))
        partial.writeBytes(byteArrayOf(1, 2, 3, 4))
        assertTrue(store.completeRecording(draft.id, partial, 8_000L))

        cal.offerAutomaticPersonalRecordings()
        assertTrue(cal.personalTranscriptions.previouslyAuthorized(draft.id))
        assertNotNull("Audio upload must be queued automatically", cal.upload(draft.id))
    }

    @Test fun m20AccountResetWithUncheckedLocalCalendarAutoSelectsReaddedGoogleCalendar() {
        // User had Google calendar 1 selected, Samsung calendar 2 unchecked.
        // Step 1: Google account removed -> only Samsung calendar 2 remains.
        val afterRemove = reconcileCalendarSelection(
            available = setOf(2L),
            storedSelected = setOf(1L),
            storedSeen = setOf(1L, 2L),
            initialized = true,
            explicitlyNone = false,
        )
        assertEquals(emptySet<Long>(), afterRemove.selected)
        // Step 2: Google account re-added -> Android assigns brand-new ID 7.
        // Because user never explicitly chose "none", ID 7 is automatically selected!
        val afterReadd = reconcileCalendarSelection(
            available = setOf(2L, 7L),
            storedSelected = afterRemove.selected,
            storedSeen = afterRemove.seen,
            initialized = afterRemove.initialized,
            explicitlyNone = false,
        )
        assertEquals(setOf(7L), afterReadd.selected)

        // By contrast, if user explicitly unchecked every calendar, it stays empty.
        val explicit = reconcileCalendarSelection(
            available = setOf(2L, 7L),
            storedSelected = emptySet(),
            storedSeen = setOf(1L, 2L),
            initialized = true,
            explicitlyNone = true,
        )
        assertEquals(emptySet<Long>(), explicit.selected)
    }

    @Test fun logoutRevocationRaceStillQueuesServerSideRevokeWithoutTouchingNewerSession() {
        val sessions = AccountSessions(app, { it.toByteArray() }, { String(it) })
        val first = AccountSession("https://account.example.test", "user-1", "tok-first", System.currentTimeMillis() + 60_000L)
        val newer = AccountSession("https://account.example.test", "user-2", "tok-newer", System.currentTimeMillis() + 60_000L)
        sessions.save(first)

        // Background 401 clears `active` with revoke = false right before user taps "Cerrar sesión".
        assertTrue(sessions.logout(first, revoke = false))
        assertNull(sessions.stored())

        // User's explicit "Cerrar sesión" arrives with revoke = true: still queues server revocation!
        assertFalse(sessions.logout(first, revoke = true))
        val creds = app.getSharedPreferences("account-sessions-v1", android.content.Context.MODE_PRIVATE)
        assertEquals(1, creds.all.keys.count { it.startsWith("revoke-") })

        // Repeated call does not duplicate the queued revocation.
        assertFalse(sessions.logout(first, revoke = true))
        assertEquals(1, creds.all.keys.count { it.startsWith("revoke-") })

        // Even if a newer session is active, revoking `first` does not disturb `newer`.
        sessions.save(newer)
        assertFalse(sessions.logout(first, revoke = true))
        assertEquals(newer, sessions.current())

        // Revoke error isolation: a failing first revocation does not block a second revocation.
        assertTrue(sessions.logout(newer, revoke = true))
        assertEquals(2, creds.all.keys.count { it.startsWith("revoke-") })
        val attempted = mutableListOf<String>()
        assertThrows(AccountHttpError::class.java) {
            sessions.revokePending { s ->
                attempted += s.token
                if (s.token == "tok-first") throw AccountHttpError(500, "internal")
            }
        }
        assertEquals(setOf("tok-first", "tok-newer"), attempted.toSet())
        // `tok-newer` succeeded and was removed; `tok-first` remains queued for retry.
        assertEquals(1, creds.all.keys.count { it.startsWith("revoke-") })
    }

    @Test fun syncIsolatesTransientFailureOnOneMeetingSoOtherMutationsAndPullStillRun() {
        val session = AccountSession("https://account.example.test", "iso-user", "tok", Long.MAX_VALUE)
        val storage = MemoryCalendarStorage()
        val cal = AccountCalendar(session, storage, null, recoverAudio = {}, completedAudioFile = { null })
        val failingId = "00000000-0000-0000-0000-000000000001"
        val succeedingId = "00000000-0000-0000-0000-000000000002"
        val t1 = Instant.parse("2026-12-07T10:00:00Z")
        val t2 = Instant.parse("2026-12-07T11:00:00Z")
        val t3 = Instant.parse("2026-12-07T12:00:00Z")
        cal.stage(failingId, "Failing meeting", t1, t2, base = 0, deleting = false)
        cal.stage(succeedingId, "Good meeting", t2, t3, base = 0, deleting = false)

        val saved = mutableListOf<String>()
        var pulled = false
        assertThrows(IOException::class.java) {
            cal.sync { path, method, body, _ ->
                when {
                    method == "PUT" && path == "/meetings/$failingId" -> throw IOException("transient glitch")
                    method == "PUT" && path == "/meetings/$succeedingId" -> {
                        saved += succeedingId
                        val row = JSONObject(requireNotNull(body).toString()).put("id", succeedingId).put("revision", 1)
                        JSONObject().put("meeting", row)
                    }
                    method == "GET" && path.startsWith("/meetings?") -> {
                        pulled = true
                        JSONObject().put("meetings", JSONArray()).put("version", "0".repeat(32))
                    }
                    else -> JSONObject()
                }
            }
        }
        assertEquals(listOf(succeedingId), saved)
        assertTrue("Snapshot pull must still run despite one isolated failure", pulled)
        assertNotNull("Failed mutation remains queued for retry", cal.pending(failingId))
        assertNull("Succeeding mutation cleared from outbox", cal.pending(succeedingId))
    }

    @Test fun requeueRemoteRecordingCallsPostRequeueAndUpdatesCachedRow() {
        val session = AccountSession("https://account.example.test", "req-user", "tok", Long.MAX_VALUE)
        val storage = MemoryCalendarStorage()
        val cal = AccountCalendar(session, storage, null, recoverAudio = {}, completedAudioFile = { null })
        val meetingId = UUID.randomUUID().toString()
        val recordingId = UUID.randomUUID().toString()
        val snapshot = JSONArray().put(
            JSONObject().put("id", meetingId).put("title", "Demo").put("startAt", "2026-12-07T10:00:00Z")
                .put("endAt", "2026-12-07T10:30:00Z").put("revision", 1).put("deleted", false)
                .put("recordings", JSONArray().put(JSONObject().put("id", recordingId).put("status", "failed").put("detail", "provider_credentials")))
        )
        storage.commit(mapOf("snapshot" to snapshot.toString()))

        var calledPath = ""
        var calledMethod = ""
        val updated = cal.requeueRemoteRecording(meetingId, recordingId) { path, method, _, _ ->
            calledPath = path
            calledMethod = method
            JSONObject().put("id", recordingId).put("meetingId", meetingId).put("status", "queued")
        }
        assertEquals("/meetings/$meetingId/recordings/$recordingId/requeue", calledPath)
        assertEquals("POST", calledMethod)
        assertEquals("queued", updated?.getString("status"))
        assertEquals("queued", cal.cached().single().getJSONArray("recordings").getJSONObject(0).getString("status"))
    }
}
