package app.halle.companion

import java.io.IOException
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PhoneTranscriptJourneyTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private val owner = AccountSession("https://example.invalid", "synthetic-owner", "test-only", Long.MAX_VALUE)
    private val words = "Hola, reunión de prueba. 🎙️"
    private val audio = byteArrayOf(1, 2, 3, 4)

    private fun confirmFeatures(cal: AccountCalendar, capped: Boolean = true) {
        cal.refreshFeatures { _, _, _, _ -> JSONObject().put("userId", owner.userId)
            .put("features",JSONObject().put("audioStorage",false).put("transcriptArchive",true).put("transcriptImportQuota",capped)) }
    }

    private fun finish(store: MobileMeetingStore, draft: MobileMeeting) {
        val file = requireNotNull(store.claimRecording(draft.id))
        assertTrue(store.markRecordingStarted(draft.id))
        file.writeBytes(audio)
        assertTrue(store.completeRecording(draft.id, file, 21_000))
    }

    private class Service(val words: String) {
        val meetings = mutableMapOf<String, JSONObject>()
        val imports = mutableMapOf<String, JSONObject>()
        var dropReply = false
        var full = false
        var captureWrites = 0
        var importWrites = 0

        fun request(path: String, method: String, body: JSONObject?, bytes: ByteArray?): JSONObject {
            assertNull("Audio must stay on the phone",bytes)
            if (path.startsWith("/meetings?") && method == "GET") return JSONObject().put("meetings",JSONArray(meetings.values.toList()))
            assertEquals("PUT", method)
            val data = requireNotNull(body)
            if ("/imports/" in path) {
                val meeting = path.split('/')[2]
                assertTrue(meetings.containsKey(meeting))
                assertEquals(setOf("consent","transcript"), data.keys().asSequence().toSet())
                assertEquals(words,data.getString("transcript"))
                assertTrue(data.getBoolean("consent"))
                importWrites++
                if (full) throw AccountHttpError(507,"archive_quota")
                val id = path.substringAfterLast('/')
                val receipt = imports.getOrPut(id) {
                    JSONObject().put("id",id).put("meetingId",meeting).put("source","local-import")
                        .put("status","completed").put("transcript",words)
                }
                requireNotNull(meetings[meeting]).put("recordings",JSONArray().put(receipt))
                if (dropReply) {
                    dropReply = false
                    throw IOException("Synthetic lost acknowledgement")
                }
                return JSONObject().put("recording",receipt)
            }
            assertFalse(path.contains("/recordings"))
            assertEquals("capture",data.getString("kind"))
            val id = path.substringAfterLast('/')
            captureWrites++
            val saved = meetings.getOrPut(id) { JSONObject(data.toString()).put("id",id).put("revision",1).put("recordings",JSONArray()) }
            return JSONObject().put("meeting",saved)
        }
    }

    @Test fun consentAtCapturePublishesOnlyTextAndReplaysAfterLostReceipt() {
        val cal = AccountCalendar(app,owner)
        confirmFeatures(cal)
        cal.personalTranscriptions.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.forLanguageTag("es-ES"))
        val media = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val draft = media.createDraft("Phone capture", adHoc = true)
        val consent = requireNotNull(cal.personalTranscriptions.consent()).id
        media.bindPersonalTranscription(draft.id, consent)
        finish(media, draft)

        val other = AccountCalendar(app,owner.copy(userId="unrelated"))
        assertFalse(other.enqueuePersonalRecording(requireNotNull(media.find(draft.id)), ON_DEVICE_TRANSCRIPTION))
        var calls = 0
        assertTrue(cal.preparePhoneTranscripts({ true }) { file, locale ->
            assertEquals("es-ES", locale.toLanguageTag())
            assertArrayEquals(audio, file.readBytes())
            calls++
            words
        })
        val server = Service(words)
        server.dropReply = true
        assertThrows(IOException::class.java) { cal.sync(server::request) }
        val resumed = AccountCalendar(app,owner)
        assertEquals("ready", resumed.phoneTranscripts.state(draft.id)?.getString("phase"))
        // Safety invariant: audio must stay intact while local text is not yet synced.
        assertArrayEquals(audio, requireNotNull(media.completedAudio(draft.id)).readBytes())
        resumed.sync(server::request)
        assertFalse(resumed.preparePhoneTranscripts({true}) { _, _ -> error("Repeated recognition") })
        assertEquals(1,calls)
        assertEquals(1,server.captureWrites)
        assertEquals(2,server.importWrites)
        assertEquals(setOf(personalMeetingID(draft.id)),server.meetings.keys)
        assertEquals(1,server.imports.size)
        assertEquals(words,resumed.phoneTranscripts.localText(draft.id))
        assertEquals("synced",resumed.phoneTranscripts.state(draft.id)?.getString("phase"))
        // Once synced with confirmed local text, `.m4a` is auto-deleted while metadata & transcript stay permanently.
        assertNull(media.completedAudio(draft.id))
        assertNotNull(media.find(draft.id)?.audioAutoDeletedAtMs)
        assertEquals("Phone capture", media.find(draft.id)?.title)
        assertNull(other.phoneTranscripts.state(draft.id))
        assertNull(other.phoneTranscripts.localText(draft.id))
    }

    @Test fun linkedRecordingUsesOriginalMeetingAndRetriesQuotaWithoutTouchingAudio() {
        val cal = AccountCalendar(app,owner)
        confirmFeatures(cal)
        val meeting = UUID.randomUUID().toString()
        val draft = cal.media.createDraft("Scheduled review", sourceEventKey = meeting)
        cal.enqueueAudio(meeting,draft.id,ON_DEVICE_TRANSCRIPTION)
        assertFalse(cal.preparePhoneTranscripts({true}) { _,_ -> error("Recorded before stop") })
        finish(cal.media,draft)
        assertTrue(cal.preparePhoneTranscripts({true}) { _,_ -> words })
        val server = Service(words)
        server.meetings[meeting] = JSONObject().put("id",meeting).put("title","Scheduled review").put("revision",4)
        server.full = true
        cal.sync(server::request)
        assertEquals("quota",cal.phoneTranscripts.state(draft.id)?.getString("problem"))
        val quotaMessage = requireNotNull(cal.phoneTranscripts.statusText(draft.id))
        assertTrue("espacio" in quotaMessage && "reintentar" in quotaMessage && "exportar" in quotaMessage)
        assertTrue(cal.phoneTranscripts.hasLocalText(draft.id))
        assertTrue(cal.phoneTranscripts.canRetry(draft.id))
        // Safety invariant: failed quota sync must NEVER delete the local audio.
        assertArrayEquals(audio, requireNotNull(cal.media.completedAudio(draft.id)).readBytes())
        cal.phoneTranscripts.retry(draft.id)
        server.full = false
        cal.sync(server::request)
        assertEquals(0,server.captureWrites)
        assertEquals(meeting,server.imports.values.single().getString("meetingId"))
        assertEquals(4,server.meetings[meeting]?.getInt("revision"))
        // Once synced, `.m4a` is auto-deleted while metadata & local text stay intact.
        assertNull(cal.media.completedAudio(draft.id))
        assertNotNull(cal.media.find(draft.id)?.audioAutoDeletedAtMs)
        assertEquals(words, cal.phoneTranscripts.localText(draft.id))
    }

    @Test fun olderFreeServiceHoldsCompletedTextUntilQuotaCapabilityArrives() {
        val cal = AccountCalendar(app,owner)
        confirmFeatures(cal,capped=false)
        val store = MobileMeetingStore(app, personalOwnerScope=owner.scope)
        val draft = store.createDraft("Offline capture", adHoc=true)
        finish(store,draft)
        assertTrue(cal.enqueuePersonalRecording(requireNotNull(store.find(draft.id)), ON_DEVICE_TRANSCRIPTION))
        assertFalse(cal.preparePhoneTranscripts({true}) { _,_ -> words })
        val service = Service(words)
        cal.sync(service::request)
        assertEquals(0,service.captureWrites)
        assertEquals(0,service.importWrites)
        assertEquals("ready",cal.phoneTranscripts.state(draft.id)?.optString("phase"))
        val newSession = AccountCalendar(app,owner.copy(token="new-token"))
        confirmFeatures(newSession)
        newSession.sync(service::request)
        assertEquals(1,service.importWrites)
        assertEquals("synced",newSession.phoneTranscripts.state(draft.id)?.optString("phase"))
    }

    @Test fun olderServiceKeepsLongTextExportableAndSignOutDuringRecognitionCannotPublish() {
        val cal = AccountCalendar(app,owner)
        confirmFeatures(cal)
        val store = MobileMeetingStore(app, personalOwnerScope=owner.scope)
        val draft = store.createDraft("Synthetic long capture", adHoc=true)
        finish(store,draft)
        assertTrue(cal.enqueuePersonalRecording(requireNotNull(store.find(draft.id)),ON_DEVICE_TRANSCRIPTION))
        var active = true
        assertFalse(cal.preparePhoneTranscripts({active}) { _,_ -> active=false; words })
        assertFalse(cal.phoneTranscripts.hasLocalText(draft.id))
        assertEquals("waiting",cal.phoneTranscripts.state(draft.id)?.optString("phase"))
        val large = "é".repeat(270_000)
        assertFalse(cal.preparePhoneTranscripts({true}) { _,_ -> large })
        assertFalse(cal.phoneTranscripts.canRetry(draft.id))
        assertEquals("too_large",cal.phoneTranscripts.state(draft.id)?.optString("problem"))
        val legacyMessage = requireNotNull(cal.phoneTranscripts.statusText(draft.id))
        assertTrue("512 KiB" in legacyMessage && "exportar" in legacyMessage && "reintentará" in legacyMessage)
        assertEquals(large,cal.phoneTranscripts.localText(draft.id))
        val service=Service(words)
        cal.sync(service::request)
        assertEquals(0,service.captureWrites)
        assertEquals(0,service.importWrites)
        assertArrayEquals(audio,requireNotNull(store.completedAudio(draft.id)).readBytes())
        cal.forgetAccount()
        assertNull(cal.phoneTranscripts.localText(draft.id))
        assertNull(cal.phoneTranscripts.state(draft.id))
    }

    @Test fun savedTextAboveEightMiBOffersExportEvenOnAServiceWithLongTranscriptSupport() {
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ -> JSONObject().put("userId", owner.userId).put("features",
            JSONObject().put("transcriptArchive", true).put("transcriptImportQuota", true).put("transcriptImportChunks", true)) }
        val queue = cal.phoneTranscripts
        val id = UUID.randomUUID().toString()
        queue.enqueue(id, personalMeetingID(id), true)
        queue.recognize(id, app.cacheDir, { true }) { _, _ -> "x".repeat(MAX_TRANSCRIPT_BYTES + 1) }
        assertTrue(queue.hasLocalText(id))
        assertFalse(queue.readyForService(id))
        val copy = requireNotNull(queue.statusText(id))
        assertTrue("8 MiB" in copy && "exportar" in copy)
        assertFalse("512 KiB" in copy || "reintentará" in copy)
    }

    @Test fun formatDirectTranscriptPreservesTimestampsSpeakersAndDeduplicates() {
        val payload = JSONObject()
            .put("provider", "elevenlabs")
            .put("model", "scribe_v2")
            .put("text", "Fallback text")
            .put("segments", JSONArray()
                .put(JSONObject().put("speaker", 0).put("start", 0.1).put("end", 2.0).put("text", "Hola, ¿nos juntamos?"))
                // Exact duplicate segment must not be emitted twice.
                .put(JSONObject().put("speaker", 0).put("start", 0.1).put("end", 2.0).put("text", "Hola, ¿nos juntamos?"))
                .put(JSONObject().put("speaker", 1).put("start", 2.2).put("end", 3.1).put("text", "Sí, dale."))
                .put(JSONObject().put("speaker", "speaker_2").put("start", 3661.5).put("end", 3665.0).put("text", "Perfecto."))
                .put(JSONObject().put("speaker", 0).put("start", 3666.0).put("end", 3667.0).put("text", "   "))
            )
        val formatted = formatDirectTranscript(payload)
        assertEquals(
            "[0:00:00.100–0:00:02.000 · S0] Hola, ¿nos juntamos?\n" +
                "[0:00:02.200–0:00:03.100 · S1] Sí, dale.\n" +
                "[1:01:01.500–1:01:05.000 · S2] Perfecto.",
            formatted
        )
        assertEquals(
            "Solo texto plano",
            formatDirectTranscript(JSONObject().put("text", "  Solo texto plano  "))
        )
    }

    @Test fun directCloudTranscriptionRunsWithoutActivityIsSkippedByForegroundAndPreservesTimestamps() {
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", false)
                .put("transcriptArchive", true)
                .put("transcriptImportQuota", true)
                .put("directCloudTranscription", true))
        }
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val draft = store.createDraft("Llamada en segundo plano", adHoc = true)
        finish(store, draft)
        assertTrue(cal.enqueuePersonalRecording(requireNotNull(store.find(draft.id)), ON_DEVICE_TRANSCRIPTION))

        // Foreground ML Kit path skips jobs eligible for background direct cloud transcription.
        assertFalse(cal.requiresForegroundRecognition(draft.id))
        assertFalse(cal.preparePhoneTranscripts(active = { true }, skipDirectEligible = true) { _, _, _ ->
            error("On-device ML Kit must not hijack direct cloud job")
        })
        assertEquals("waiting", cal.phoneTranscripts.state(draft.id)?.optString("phase"))

        // Background direct cloud path runs without any Activity and preserves timestamps/speakers.
        val timestamped = "[0:00:00.100–0:00:02.000 · S0] Hola.\n[0:00:02.200–0:00:03.100 · S1] Dale."
        assertTrue(cal.prepareDirectPhoneTranscripts(active = { true }) { _, _ ->
            DirectTranscriptionResult.Success(timestamped)
        })
        assertEquals("ready", cal.phoneTranscripts.state(draft.id)?.optString("phase"))
        assertEquals(timestamped, cal.phoneTranscripts.localText(draft.id))

        val service = Service(timestamped)
        cal.sync(service::request)
        assertEquals("synced", cal.phoneTranscripts.state(draft.id)?.optString("phase"))
        assertEquals(1, service.captureWrites)
        assertEquals(1, service.importWrites)
        assertEquals(timestamped, service.imports.values.single().getString("transcript"))
    }

    @Test fun directCloudQuotaOrTransientExhaustionFallsBackCleanlyToLocalRecognition() {
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", false)
                .put("transcriptArchive", true)
                .put("transcriptImportQuota", true)
                .put("directCloudTranscription", true))
        }
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val quotaDraft = store.createDraft("Quota exceeded", adHoc = true)
        finish(store, quotaDraft)
        assertTrue(cal.enqueuePersonalRecording(requireNotNull(store.find(quotaDraft.id)), ON_DEVICE_TRANSCRIPTION))

        // Permanent 429 beta_monthly_quota_exceeded falls back to local recognition immediately.
        assertFalse(cal.prepareDirectPhoneTranscripts(active = { true }) { _, _ ->
            DirectTranscriptionResult.PermanentFailure(429, "beta_monthly_quota_exceeded")
        })
        assertTrue(cal.requiresForegroundRecognition(quotaDraft.id))
        assertTrue(cal.preparePhoneTranscripts(active = { true }, skipDirectEligible = true) { _, _, _ ->
            "Transcripción local fallback"
        })
        assertEquals("ready", cal.phoneTranscripts.state(quotaDraft.id)?.optString("phase"))
        assertEquals("Transcripción local fallback", cal.phoneTranscripts.localText(quotaDraft.id))

        // Transient errors stop retrying direct after 3 attempts and fall back instead of looping forever.
        val transientDraft = store.createDraft("Transient offline", adHoc = true)
        finish(store, transientDraft)
        assertTrue(cal.enqueuePersonalRecording(requireNotNull(store.find(transientDraft.id)), ON_DEVICE_TRANSCRIPTION))
        var deferredCount = 0
        repeat(3) {
            cal.prepareDirectPhoneTranscripts(active = { true }, onDeferred = { deferredCount++ }) { _, _ ->
                DirectTranscriptionResult.TransientFailure(IOException("timeout"))
            }
        }
        assertEquals(2, deferredCount)
        assertTrue(cal.requiresForegroundRecognition(transientDraft.id))
        assertTrue(cal.preparePhoneTranscripts(active = { true }, skipDirectEligible = true) { _, _, _ ->
            "Fallback tras 3 reintentos"
        })
        assertEquals("ready", cal.phoneTranscripts.state(transientDraft.id)?.optString("phase"))

        // Discarding a job cleans up its chunk checkpoint as well.
        val cpDir = java.io.File(app.noBackupFilesDir, "phone-final-text/${owner.scope}-chunks")
        val cpStore = FileChunkCheckpointStore(cpDir)
        cpStore.save(transientDraft.id, ChunkTranscriptionCheckpoint("fp", 2, 1, listOf(ChunkCheckpointEntry(0, "p0"))))
        assertNotNull(cpStore.load(transientDraft.id))
        cal.phoneTranscripts.discard(transientDraft.id)
        assertNull(cpStore.load(transientDraft.id))
    }

    @Test fun incompleteTranscriptKeepsItsAudioEvenOnceSynced() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        cal.personalTranscriptions.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.forLanguageTag("es-ES"))
        val media = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val draft = media.createDraft("Reunión con hueco", adHoc = true)
        media.bindPersonalTranscription(draft.id, requireNotNull(cal.personalTranscriptions.consent()).id)
        finish(media, draft)

        // A chunked pass that gave up on chunk 1 leaves its gaps in the checkpoint for the queue to read.
        val checkpoints = cal.phoneTranscripts.chunkCheckpointStore()
        val gapped = "Primera parte\n[Fragmento 2/2 sin transcribir]"
        assertTrue(cal.preparePhoneTranscripts({ true }) { _, _ ->
            checkpoints.save(draft.id, ChunkTranscriptionCheckpoint("fp", 2, 2,
                listOf(ChunkCheckpointEntry(0, "Primera parte")), listOf(1)))
            gapped
        })
        assertTrue(cal.phoneTranscripts.isIncomplete(draft.id))
        assertNull("The checkpoint is cleared only after the text is durable", checkpoints.load(draft.id))

        val server = Service(gapped)
        cal.sync(server::request)
        assertEquals("synced", cal.phoneTranscripts.state(draft.id)?.optString("phase"))
        // Synced, confirmed, non-blank, and still not a replacement for the recording.
        assertEquals(0, cal.pruneConfirmedAudio())
        assertArrayEquals(audio, requireNotNull(media.completedAudio(draft.id)).readBytes())
        assertNull(media.find(draft.id)?.audioAutoDeletedAtMs)
    }

    @Test fun nearEmptyTranscriptOfALongRecordingKeepsItsAudioEvenOnceSynced() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        cal.personalTranscriptions.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.forLanguageTag("es-ES"))
        val media = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val draft = media.createDraft("Reunión larga casi vacía", adHoc = true)
        media.bindPersonalTranscription(draft.id, requireNotNull(cal.personalTranscriptions.consent()).id)
        val file = requireNotNull(media.claimRecording(draft.id))
        assertTrue(media.markRecordingStarted(draft.id))
        file.writeBytes(audio)
        assertTrue(media.completeRecording(draft.id, file, 10 * 60_000L))

        // Recognition "succeeded" with a few words for ten minutes of audio.
        assertTrue(cal.preparePhoneTranscripts({ true }) { _, _ -> "Hola" })
        val server = Service("Hola")
        cal.sync(server::request)
        assertEquals("synced", cal.phoneTranscripts.state(draft.id)?.optString("phase"))
        assertEquals(0, cal.pruneConfirmedAudio())
        assertArrayEquals(audio, requireNotNull(media.completedAudio(draft.id)).readBytes())
        assertNull(media.find(draft.id)?.audioAutoDeletedAtMs)
    }

    @Test fun anExplicitOnDeviceChoiceIsNeverUploadedForDirectTranscription() {
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", false).put("transcriptArchive", true)
                .put("transcriptImportQuota", true).put("directCloudTranscription", true))
        }
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        // Answered in Ajustes: "En este teléfono".
        cal.personalTranscriptions.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.forLanguageTag("es-ES"))
        val chosen = store.createDraft("Elegida en Ajustes", adHoc = true)
        finish(store, chosen)
        assertTrue(cal.enqueuePersonalRecording(requireNotNull(store.find(chosen.id)), ON_DEVICE_TRANSCRIPTION))

        assertFalse(cal.prepareDirectPhoneTranscripts(active = { true }) { _, _ ->
            fail("Audio must not leave a phone the owner chose for transcription")
            DirectTranscriptionResult.Success("nunca")
        })
        assertEquals("waiting", cal.phoneTranscripts.state(chosen.id)?.optString("phase"))
        // It is not stranded either: on-device recognition still owns it.
        assertTrue(cal.requiresForegroundRecognition(chosen.id))
        assertTrue(cal.preparePhoneTranscripts(active = { true }, skipDirectEligible = true) { _, _, _ -> words })
        assertEquals("ready", cal.phoneTranscripts.state(chosen.id)?.optString("phase"))
    }

    @Test fun directTranscriptionUploadsOneRecordingPerPass() {
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", false).put("transcriptArchive", true)
                .put("transcriptImportQuota", true).put("directCloudTranscription", true))
        }
        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val drafts = (1..3).map { n ->
            val draft = store.createDraft("Pendiente $n", adHoc = true)
            finish(store, draft)
            assertTrue(cal.enqueuePersonalRecording(requireNotNull(store.find(draft.id)), ON_DEVICE_TRANSCRIPTION))
            draft
        }
        var uploads = 0
        fun pass() = cal.prepareDirectPhoneTranscripts(active = { true }) { _, _ ->
            uploads++
            DirectTranscriptionResult.Success(words)
        }
        pass()
        assertEquals("A single pass uploads one recording, whatever is queued behind it", 1, uploads)
        assertEquals(1, drafts.count { cal.phoneTranscripts.state(it.id)?.optString("phase") == "ready" })
        // The rest are not stranded: each later pass takes the next one.
        pass()
        assertEquals(2, uploads)
        pass()
        assertEquals(3, uploads)
        assertEquals(drafts.size, drafts.count { cal.phoneTranscripts.state(it.id)?.optString("phase") == "ready" })
    }

    @Test fun storeReadyDirectKeepsRecognizedTextAndLeavesTerminalFailuresAlone() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        val jobs = cal.phoneTranscripts
        val locale = java.util.Locale.forLanguageTag("es-ES")

        val kept = UUID.randomUUID().toString()
        val keptMeeting = personalMeetingID(kept)
        assertTrue(jobs.enqueue(kept, keptMeeting, personal = true, locale = locale))
        jobs.recognize(kept, java.io.File(app.cacheDir, "unused.m4a"), { true }) { _, _ -> words }
        assertEquals("ready", jobs.state(kept)?.optString("phase"))
        assertTrue(jobs.storeReadyDirect(kept, keptMeeting, true, locale, "texto de la nube"))
        assertEquals("The text the owner already has is never overwritten", words, jobs.localText(kept))

        for (problem in listOf("removed", "conflict")) {
            val id = UUID.randomUUID().toString()
            val meeting = personalMeetingID(id)
            assertTrue(jobs.enqueue(id, meeting, personal = true, locale = locale))
            jobs.fail(id, problem)
            assertFalse(jobs.storeReadyDirect(id, meeting, true, locale, words))
            assertEquals("failed", jobs.state(id)?.optString("phase"))
            assertEquals(problem, jobs.state(id)?.optString("problem"))
            assertNull(jobs.localText(id))
        }
    }

    @Test fun aRefusalWhileHallEIsOffScreenLeavesTheJobWaitingRatherThanFailed() {
        val cal = AccountCalendar(app, owner)
        confirmFeatures(cal)
        cal.personalTranscriptions.setDefault(ON_DEVICE_TRANSCRIPTION, java.util.Locale.forLanguageTag("es-ES"))
        val media = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val draft = media.createDraft("Salida de pantalla", adHoc = true)
        media.bindPersonalTranscription(draft.id, requireNotNull(cal.personalTranscriptions.consent()).id)
        finish(media, draft)

        // The grace period keeps the worker alive for a few seconds after the last screen pauses. AICore
        // refuses there without always saying so, and the recording is not what is wrong.
        assertFalse(cal.preparePhoneTranscripts(active = { true }, stillVisible = { false }) { _, _, _ ->
            throw PhoneRecognitionException(PhoneRecognitionFailure.INCOMPLETE)
        })
        assertEquals("waiting", cal.phoneTranscripts.state(draft.id)?.optString("phase"))
        assertTrue(cal.foregroundRequired)

        // On screen, the same refusal is the recording's problem and is reported as one.
        assertFalse(cal.preparePhoneTranscripts(active = { true }, stillVisible = { true }) { _, _, _ ->
            throw PhoneRecognitionException(PhoneRecognitionFailure.INCOMPLETE)
        })
        assertEquals("failed", cal.phoneTranscripts.state(draft.id)?.optString("phase"))
        assertEquals("model", cal.phoneTranscripts.state(draft.id)?.optString("problem"))
    }

    @Test fun anOnDeviceChoiceFromAnOlderBuildIsStillRespected() {
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ ->
            JSONObject().put("userId", owner.userId).put("features", JSONObject()
                .put("audioStorage", false).put("transcriptArchive", true)
                .put("transcriptImportQuota", true).put("directCloudTranscription", true))
        }
        // Older builds recorded an explicit "En este teléfono" only as a stored speech language.
        cal.personalTranscriptions.setRecognitionLocale(java.util.Locale.forLanguageTag("es-ES"))
        cal.personalTranscriptions.setDefault(ON_DEVICE_TRANSCRIPTION, explicit = false)
        assertFalse(cal.personalTranscriptions.defaultChosen())

        val store = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val draft = store.createDraft("Elegida en una versión anterior", adHoc = true)
        finish(store, draft)
        assertTrue(cal.enqueuePersonalRecording(requireNotNull(store.find(draft.id)), ON_DEVICE_TRANSCRIPTION))

        assertFalse(cal.prepareDirectPhoneTranscripts(active = { true }) { _, _ ->
            fail("An explicit on-device choice binds whatever build recorded it")
            DirectTranscriptionResult.Success("nunca")
        })
        assertEquals("waiting", cal.phoneTranscripts.state(draft.id)?.optString("phase"))
        assertTrue(cal.requiresForegroundRecognition(draft.id))
    }
}
