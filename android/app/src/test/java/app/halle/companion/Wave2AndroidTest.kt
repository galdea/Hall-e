package app.halle.companion

import android.app.Activity
import android.content.Context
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
import java.time.ZoneOffset
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Wave2AndroidTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private val owner = AccountSession("https://account.example.test", "wave2-owner", "tok-w2", Long.MAX_VALUE, "owner@example.test")
    private val audioBytes = byteArrayOf(0x11, 0x22, 0x33, 0x44, 0x55)

    private fun clearFileProviderCache() {
        runCatching {
            val field = androidx.core.content.FileProvider::class.java.getDeclaredField("sCache")
            field.isAccessible = true
            (field.get(null) as? MutableMap<*, *>)?.clear()
        }
    }

    private fun recordCompletedAudio(store: MobileMeetingStore, title: String, project: String? = "Imba-Context"): MobileMeeting {
        val draft = store.createDraft(title, projectName = project, adHoc = true)
        val partial = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id))
        partial.writeBytes(audioBytes)
        assertTrue(store.completeRecording(draft.id, partial, 42_000L))
        return requireNotNull(store.find(draft.id))
    }

    private fun confirmCloudFeatures(cal: AccountCalendar) {
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", true)
                .put("transcriptArchive", true)
                .put("lazyTranscripts", true)
                .put("projectSync", true)
                .put("audioDelivery", true)
                .put("recordingRequeue", true))
        }
    }

    @Test fun cloudAudioIsNeverDeletedWhilePendingQueuedProcessingFailedOrFetchFails_andAutoDeletesOnlyAfterConfirmedTranscriptSave() {
        clearFileProviderCache()
        try {
            val cal = AccountCalendar(app, owner)
            confirmCloudFeatures(cal)
            val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
            val meeting = recordCompletedAudio(store, "Revisión con cliente")
            val meetingId = personalMeetingID(meeting.id)
            val audioFile = requireNotNull(store.completedAudio(meeting.id))
            assertTrue(audioFile.isFile)

            // 1. Safety invariant: active/paused/draft/interrupted-partial recordings can NEVER be pruned.
            val activeDraft = store.createDraft("En curso", adHoc = true)
            assertFalse(store.pruneTranscribedAudio(activeDraft.id))
            val activePartial = requireNotNull(store.claimRecording(activeDraft.id))
            assertTrue(store.markRecordingStarted(activeDraft.id))
            activePartial.writeBytes(audioBytes)
            assertFalse(store.pruneTranscribedAudio(activeDraft.id))
            assertTrue(store.markRecordingPaused(activeDraft.id, 100L, 1_000L, 0L))
            assertFalse(store.pruneTranscribedAudio(activeDraft.id))
            assertTrue(store.interruptRecording(activeDraft.id, "interrupted", 1_000L))
            assertFalse("Raw .m4a.partial must never be pruned", store.pruneTranscribedAudio(activeDraft.id))
            assertTrue(activePartial.isFile)

            // 2. Safety invariant: queued/uploading/processing/review/failed remote statuses NEVER delete audio.
            val transcriptText = "[0:00:01.000–0:00:05.000 · S0] Revisamos el roadmap y acordamos entrega el viernes."
            val transcriptBytes = transcriptText.toByteArray(Charsets.UTF_8).size
            var remoteStatus = "queued"
            var transcriptAvailable = false
            var fetchShouldFail = false
            var fetchedBlank = false

            fun snapshotReply(): JSONObject {
                val rec = JSONObject().put("id", meeting.id).put("status", remoteStatus)
                    .put("transcriptAvailable", transcriptAvailable)
                    .put("transcriptStoredSeparately", transcriptAvailable)
                    .put("audioAvailable", true)
                if (transcriptAvailable) rec.put("transcriptBytes", transcriptBytes)
                val row = JSONObject().put("id", meetingId).put("title", meeting.title)
                    .put("kind", "capture").put("startAt", "2026-12-07T10:00:00Z")
                    .put("endAt", "2026-12-07T10:30:00Z").put("revision", 1).put("deleted", false)
                    .put("recordings", JSONArray().put(rec))
                return JSONObject().put("meetings", JSONArray().put(row))
            }

            // Mark previouslyAuthorized so offerAutomaticPersonalRecordings doesn't re-queue upload during status checks.
            assertTrue(cal.enqueuePersonalRecording(meeting, "deepgram"))
            assertTrue("Upload queued must keep audio and report pending cloud transcription", cal.hasPendingCloudTranscription())
            cal.pruneConfirmedAudio { transcriptText }
            assertNotNull("Audio must NEVER be deleted while upload is queued", store.completedAudio(meeting.id))

            fun mockRequest(path: String, method: String, body: JSONObject?, @Suppress("UNUSED_PARAMETER") bytes: ByteArray?): JSONObject = when {
                method == "PUT" && path == "/meetings/$meetingId" -> {
                    val saved = JSONObject(requireNotNull(body).toString())
                        .put("id", meetingId).put("revision", 1).put("recordings", JSONArray())
                    JSONObject().put("meeting", saved)
                }
                method == "GET" && path.startsWith("/meetings?") -> snapshotReply()
                else -> JSONObject()
            }

            // Simulate upload finished (outbox cleared) while remote status transitions through non-completed states.
            cal.discardUpload(meeting.id)
            for (nonCompleted in listOf("uploading", "stored", "queued", "submitting", "processing", "review", "failed")) {
                remoteStatus = nonCompleted
                transcriptAvailable = false
                cal.sync(
                    request = ::mockRequest,
                    fetchTranscript = { transcriptText },
                )
                assertNotNull("Audio must NEVER be deleted while remote status is $nonCompleted", store.completedAudio(meeting.id))
                assertTrue(audioFile.isFile)
            }

            // 3. Safety invariant: remote says completed + transcriptAvailable, BUT download fails -> NEVER delete!
            remoteStatus = "completed"
            transcriptAvailable = true
            fetchShouldFail = true
            cal.sync(
                request = ::mockRequest,
                fetchTranscript = {
                    if (fetchShouldFail) throw IOException("Transient download error")
                    if (fetchedBlank) "   " else transcriptText
                },
            )
            assertNotNull("Audio must NEVER be deleted when transcript download fails", store.completedAudio(meeting.id))
            assertTrue(audioFile.isFile)

            // 4. Safety invariant: remote returns blank transcript -> NEVER delete!
            fetchShouldFail = false
            fetchedBlank = true
            cal.sync(
                request = ::mockRequest,
                fetchTranscript = { "   " },
            )
            assertNotNull("Audio must NEVER be deleted when transcript is blank", store.completedAudio(meeting.id))
            assertTrue(audioFile.isFile)

            // 5. Success: transcript downloads cleanly, saves to AccountTranscriptCache -> `.m4a` auto-deletes immediately!
            fetchedBlank = false
            var fetchCalls = 0
            cal.sync(
                request = ::mockRequest,
                fetchTranscript = { path ->
                    fetchCalls++
                    assertEquals("/meetings/$meetingId/recordings/${meeting.id}/transcript", path)
                    transcriptText
                },
            )
            assertEquals(1, fetchCalls)
            assertFalse("Local .m4a file must be deleted from disk", audioFile.exists())
            assertNull(store.completedAudio(meeting.id))
            assertNull(store.playbackUri(meeting.id))

            // 6. Verify metadata, Spanish UI copy, actions, cached transcript, and 1-tap `.md` sharing survive permanently!
            val persisted = requireNotNull(store.find(meeting.id))
            assertEquals("Revisión con cliente", persisted.title)
            assertEquals("Imba-Context", persisted.projectName)
            assertEquals(MobileMeetingStatus.RECORDED, persisted.status)
            assertNull(persisted.audioFileName)
            assertNotNull(persisted.audioAutoDeletedAtMs)
            assertFalse(cal.hasPendingCloudTranscription())

            // Actions hide PLAY & SHARE_AUDIO and keep DELETE.
            val actions = OrbitaBridgePolicy.recordingActions(persisted.status, finalAudio = false, partialAudio = false)
            assertEquals(listOf(PhoneRecordingAction.DELETE), actions)
            assertEquals(emptyList<PhoneRecordingAction>(), accountRecordingActions(persisted.status, playable = false, queued = false, uploadProblem = false, uploaded = true))

            // Spanish audio-cleaned cues in both Orbita & AccountCalendarActivity.
            assertEquals(AUDIO_AUTO_DELETED_COPY_ES, cal.phoneAudioStates(listOf(persisted))[persisted.id])
            assertEquals(AUDIO_AUTO_DELETED_COPY_ES, AgendaCopy.phoneRecordingLine(persisted.status, null, staging = false, uploaded = true, audioAutoDeleted = true))

            // Transcript is readable offline from local cache and shares as an actual `.md` attachment via FileProvider.
            val cachedRec = cal.cached().single().getJSONArray("recordings").getJSONObject(0)
            val offlineTranscript = requireNotNull(cal.cachedTranscript(cachedRec))
            assertEquals(transcriptText, offlineTranscript)

            val activity = Robolectric.buildActivity(Activity::class.java).create().get()
            val messages = mutableListOf<String>()
            val shareActions = TranscriptMarkdownActions(activity) { messages += it }
            val md = TranscriptMarkdown.document(
                title = persisted.title,
                project = persisted.projectName,
                notes = "Nota local conservada.",
                body = offlineTranscript,
            )
            shareActions.share(md, "2026-12-07 Revisión con cliente.md", TranscriptMarkdown.subject(persisted.title))
            assertTrue("No share errors expected: $messages", messages.isEmpty())
            val chooser = shadowOf(activity).nextStartedActivity
            assertEquals(Intent.ACTION_CHOOSER, chooser.action)
            @Suppress("DEPRECATION")
            val sendIntent = chooser.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
            assertNotNull(sendIntent)
            @Suppress("DEPRECATION")
            val uri = sendIntent!!.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
            assertNotNull("1-tap Compartir .md must still attach .md file after audio deletion", uri)
            assertTrue(uri.toString().endsWith(".md"))
            assertNull(sendIntent.getStringExtra(Intent.EXTRA_TEXT))
        } finally {
            clearFileProviderCache()
        }
    }

    @Test fun macRecordedAccountMeetingExposesTranscriptMetadataAndResolvesDirectMeetingId() {
        val macMeetingId = UUID.randomUUID().toString()
        val macRecId = UUID.randomUUID().toString()
        val macSource = JSONObject()
            .put("id", macMeetingId)
            .put("title", "Grabación desde Mac")
            .put("kind", "capture")
            .put("startAt", "2026-12-07T14:00:00Z")
            .put("endAt", "2026-12-07T14:25:00Z")
            .put("recordings", JSONArray().put(
                JSONObject()
                    .put("id", macRecId)
                    .put("source", "mac-archive")
                    .put("status", "completed")
                    .put("transcriptAvailable", true)
                    .put("transcriptStoredSeparately", true)
                    .put("audioDeletedAt", 1733580000000L)
            ))
        val appointment = requireNotNull(accountAppointment(macSource, null, ZoneOffset.UTC))
        assertEquals("account-meeting:$macMeetingId", appointment.row.getString("id"))
        assertTrue(appointment.row.getBoolean("hasAccountTranscript"))
        assertTrue(appointment.row.getBoolean("hasTranscript"))
        assertFalse(appointment.row.getBoolean("transcribingInCloud"))
        assertEquals(AUDIO_AUTO_DELETED_COPY_ES, appointment.row.getString("accountAudioState"))

        // GAP-A2: resolveTranscriptMeetingId strips `account-meeting:` for Mac rows and maps personal UUIDs via personalMeetingID.
        assertEquals(macMeetingId, resolveTranscriptMeetingId("account-meeting:$macMeetingId"))
        val phoneId = UUID.randomUUID().toString()
        assertEquals(personalMeetingID(phoneId), resolveTranscriptMeetingId(phoneId))

        // While transcribing in cloud, row marks transcribingInCloud=true and hasTranscript=false.
        val processingSource = JSONObject()
            .put("id", macMeetingId)
            .put("title", "Grabación en proceso")
            .put("kind", "capture")
            .put("startAt", "2026-12-07T15:00:00Z")
            .put("endAt", "2026-12-07T15:10:00Z")
            .put("recordings", JSONArray().put(
                JSONObject().put("id", macRecId).put("status", "processing").put("transcriptAvailable", false)
            ))
        val pendingRow = requireNotNull(accountAppointment(processingSource, null, ZoneOffset.UTC))
        assertFalse(pendingRow.row.getBoolean("hasAccountTranscript"))
        assertTrue(pendingRow.row.getBoolean("transcribingInCloud"))
        assertEquals("Transcribiendo en Imba-Context…", pendingRow.row.getString("accountAudioState"))
    }

    @Test fun leaveWorkspaceClearsLocalCredentialsEvenWhenOfflineOrRevoked() {
        val sessions = FixtureSignedInMainActivity.testSessions(app)
        val signedIn = FixtureSignedInMainActivity.seed(app)
        val scoped = app.getSharedPreferences("shared-session-credentials-" + signedIn.scope, Context.MODE_PRIVATE)
        assertTrue(scoped.edit().putString("credentials", "opaque-revoked-fixture").commit())

        val client = SharedSessionClient(app, sessions)
        assertTrue(client.hasStoredEntry())

        // Even when remote POST /leave fails (offline or 401 revoked) or stored blob cannot be decrypted,
        // leaveWorkspace must ALWAYS clear local pairing credentials so the phone is never stranded paired.
        client.leaveWorkspace { _, _, _ -> throw IOException("HTTP 401 token revoked") }
        assertFalse("Local pairing vault must be cleared even when remote leave fails", client.hasStoredEntry())
        assertNull(scoped.getString("credentials", null))
    }
}
