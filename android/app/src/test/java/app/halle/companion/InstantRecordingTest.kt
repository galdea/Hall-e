package app.halle.companion

import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class InstantRecordingTest {
    @Test fun aQuickMeetingKeepsItsIdentityAndItsAudioWithNothingToConfirmAfterwards() {
        val context = RuntimeEnvironment.getApplication()
        val store = MobileMeetingStore(context)
        val draft = store.createDraft("Grabación 16:55", scheduledStartAtMs = 100, adHoc = true)
        val partial = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id, 200, 200))
        assertTrue(store.updateTitle(draft.id, "Design feedback"))
        partial.writeBytes(byteArrayOf(1, 2, 3))
        // Under fifteen seconds: one tap keeps it, exactly like any other clip.
        assertTrue(store.completeRecording(draft.id, partial, 14_999))
        val restored = MobileMeetingStore(context)
        val saved = requireNotNull(restored.find(draft.id))
        assertEquals("Design feedback", saved.title)
        assertEquals(15_199L, requireNotNull(saved.scheduledEndAtMs))
        assertFalse(saved.shortDecisionPending)
        assertNotNull(restored.completedAudio(draft.id))
    }

    @Test fun newClipsAreKeptAndOnlyAnOlderBuildsUnansweredOneStillWaits() {
        val context = RuntimeEnvironment.getApplication()
        val store = MobileMeetingStore(context)
        for ((adHoc, duration) in listOf(true to 14_999L, true to 15_000L, false to 3L)) {
            val draft = store.createDraft("Meeting", adHoc = adHoc)
            val partial = requireNotNull(store.claimRecording(draft.id))
            assertTrue(store.markRecordingStarted(draft.id))
            partial.writeBytes(byteArrayOf(4))
            // MediaRecorder can refuse finalization for a very short capture.
            assertTrue(store.interruptRecording(draft.id, "Too short", duration))
            assertFalse(requireNotNull(store.find(draft.id)).shortDecisionPending)
            assertTrue(partial.exists())
            assertTrue(store.deleteRecording(draft.id))
            assertNull(store.find(draft.id))
            assertFalse(partial.exists())
        }
        // A library written by a build that still asked: that clip was never answered for, so it goes on
        // waiting. Reading it as kept would send a recording the owner may have stopped to discard.
        val session = AccountSession("https://example.invalid", "short-owner", "short-session", Long.MAX_VALUE)
        val owned = MobileMeetingStore(context, personalOwnerScope = session.scope)
        val legacy = owned.createDraft("Older build", adHoc = true)
        val file = requireNotNull(owned.claimRecording(legacy.id))
        assertTrue(owned.markRecordingStarted(legacy.id))
        file.writeBytes(byteArrayOf(9))
        assertTrue(owned.completeRecording(legacy.id, file, 2_000))
        val prefs = context.getSharedPreferences("mobile-meetings", android.content.Context.MODE_PRIVATE)
        val stored = requireNotNull(prefs.getString("meetings", null))
        assertTrue(stored.contains("\"shortDecisionPending\":false"))
        assertTrue(prefs.edit().putString("meetings",
            stored.replace("\"shortDecisionPending\":false", "\"shortDecisionPending\":true")).commit())
        val reopened = MobileMeetingStore(context, personalOwnerScope = session.scope)
        val waiting = requireNotNull(reopened.find(legacy.id))
        assertTrue(waiting.shortDecisionPending)
        assertEquals(session.scope, waiting.hallEAccountScope)

        // Nothing of it reaches the account until the question on its card is answered: not the automatic
        // offer every other recording of this owner takes, and not a send asked for by hand.
        val cal = AccountCalendar(context, session)
        cal.personalTranscriptions.setDefault("deepgram")
        cal.offerAutomaticPersonalRecordings()
        assertNull(cal.upload(legacy.id))
        assertNull(cal.phoneTranscripts.state(legacy.id))
        assertThrows(IllegalArgumentException::class.java) { cal.personalTranscriptions.enqueue(waiting, "deepgram") }
        assertNull(cal.upload(legacy.id))
        // "Guardar en mi cuenta" is the answer, and it is remembered.
        assertTrue(reopened.keepShortRecording(legacy.id))
        assertFalse(requireNotNull(MobileMeetingStore(context, personalOwnerScope = session.scope)
            .find(legacy.id)).shortDecisionPending)
    }

    @Test fun optedInPersonalAudioSurvivesLostPartResponseAndTheAccountReturnsItsTranscript() {
        val context = RuntimeEnvironment.getApplication()
        val session = AccountSession("https://example.invalid", "fixture-owner", "fixture-session", Long.MAX_VALUE)
        val cal = AccountCalendar(context, session)
        cal.personalTranscriptions.setDefault("deepgram")
        val store = MobileMeetingStore(context, personalOwnerScope = session.scope)
        val draft = store.createDraft("Sample meeting", adHoc = true)
        store.bindPersonalTranscription(draft.id, requireNotNull(cal.personalTranscriptions.consent()).id)
        val partial = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id))
        val bytes = byteArrayOf(1, 2, 3)
        partial.writeBytes(bytes)
        assertTrue(store.completeRecording(draft.id, partial, 20_000))

        var meeting: JSONObject? = null
        val parts = mutableMapOf<Int, ByteArray>()
        val lostPartReply = IOException("fixture: response lost")
        var partAttempts = 0
        var completed = 0
        val server: (String, String, JSONObject?, ByteArray?) -> JSONObject = { path, method, body, part ->
            when {
                path.startsWith("/meetings?") -> JSONObject().put("meetings", JSONArray().put(requireNotNull(meeting)))
                method == "PUT" && !path.contains("/recordings/") -> {
                    meeting = JSONObject(requireNotNull(body).toString()).put("id", path.substringAfterLast('/'))
                        .put("revision", 1).put("recordings", JSONArray())
                    JSONObject().put("meeting", meeting)
                }
                part != null -> {
                    val index = path.substringAfterLast('/').toInt()
                    parts.putIfAbsent(index, part)?.let { assertArrayEquals(it, part) }
                    if (++partAttempts == 1) throw lostPartReply
                    JSONObject()
                }
                path.endsWith("/complete") -> {
                    completed++
                    requireNotNull(meeting).put("recordings", JSONArray().put(JSONObject().put("id", draft.id)
                        .put("transcriptAvailable", true)))
                    JSONObject()
                }
                else -> {
                    val manifest = requireNotNull(body)
                    assertEquals("deepgram", manifest.getString("provider"))
                    assertTrue(manifest.getBoolean("consent"))
                    JSONObject().put("status", "uploading").put("partSize", 2)
                }
            }
        }
        assertSame(lostPartReply, assertThrows(IOException::class.java) { cal.sync(server) })
        val reopened = AccountCalendar(context, session)
        val queued = requireNotNull(reopened.upload(draft.id))
        assertEquals(0, queued.getInt("nextPart"))
        assertEquals(64, queued.getString("sha256").length)
        reopened.sync(server)
        assertEquals(3, partAttempts)
        assertEquals(1, completed)
        assertArrayEquals(bytes, requireNotNull(parts[0]) + requireNotNull(parts[1]))
        assertNull(reopened.upload(draft.id))
        assertNotNull(store.completedAudio(draft.id))
        val meetingId = requireNotNull(meeting).getString("id")
        assertEquals("Fixture transcript", reopened.loadTranscript(meetingId, draft.id) { path ->
            assertEquals("/meetings/$meetingId/recordings/${draft.id}/transcript", path)
            "Fixture transcript"
        })
    }

    @Test fun changingAccountCannotSeePlayOrDeleteAnotherOwnersPhoneRecording() {
        val context = RuntimeEnvironment.getApplication()
        val alice = AccountSession("https://fixture.test", "alice", "fixture-a", Long.MAX_VALUE)
        val bob = AccountSession("https://fixture.test", "bob", "fixture-b", Long.MAX_VALUE)
        val a = MobileMeetingStore(context, personalOwnerScope = alice.scope)
        val b = MobileMeetingStore(context, personalOwnerScope = bob.scope)
        val legacy = MobileMeetingStore(context, personalOwnerScope = null)
        val original = legacy.createDraft("Pre-login").id
        val recording = a.createDraft("Alice only", adHoc = true).id
        val sample = requireNotNull(a.claimRecording(recording))
        assertTrue(a.markRecordingStarted(recording))
        sample.writeBytes(byteArrayOf(1, 7, 3))
        assertTrue(a.completeRecording(recording, sample, 16_000))
        assertTrue(b.list().isEmpty())
        assertNull(b.completedAudio(recording))
        assertFalse(b.deleteRecording(recording))
        assertNull(legacy.find(recording))
        assertNotNull(legacy.find(original))
        b.createDraft("Bob only")
        assertEquals(listOf(recording), a.list().map { it.id })
        assertArrayEquals(byteArrayOf(1, 7, 3), a.completedAudio(recording)!!.readBytes())
        assertTrue(MobileMeetingStore.moveAccountRecordings(context, alice.scope).complete)
        assertNull(a.find(recording))
        assertArrayEquals(byteArrayOf(1, 7, 3), legacy.completedAudio(recording)!!.readBytes())
        assertEquals(listOf("Bob only"), b.list().map { it.title })
    }

    @Test fun aPreLoginOrStaleStartIntentCannotOpenTheMicrophoneForAnUnownedDraft() {
        val context = RuntimeEnvironment.getApplication()
        org.robolectric.Shadows.shadowOf(context).grantPermissions(android.Manifest.permission.RECORD_AUDIO)
        val unowned = MobileMeetingStore(context, personalOwnerScope = null)
        val draft = unowned.createDraft("Pre-login capture")
        val controller = org.robolectric.Robolectric.buildService(MeetingRecordingService::class.java).create()
        try {
            for (owner in listOf(null, "a".repeat(64))) {
                val launch = android.content.Intent(context, MeetingRecordingService::class.java)
                    .setAction("app.halle.companion.action.START_RECORDING").putExtra("meetingId", draft.id)
                    .putExtra("captureOwner", owner)
                controller.get().onStartCommand(launch, 0, 1)
                assertEquals(MobileMeetingStatus.DRAFT, unowned.find(draft.id)?.status)
                assertNull(unowned.activeRecording())
            }
        } finally { controller.destroy() }
    }
}
