package app.halle.companion

import android.content.Context
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UnclaimedCaptureTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()

    private fun seedCompletedUnownedRecording(title: String = "Signed-out capture"): MobileMeeting {
        val store = MobileMeetingStore(context, personalOwnerScope = null)
        val draft = store.createDraft(title = title, adHoc = true)
        val partial = store.claimRecording(draft.id)!!
        assertTrue(store.markRecordingStarted(draft.id))
        partial.writeBytes(byteArrayOf(0x00, 0x01, 0x02, 0x03))
        assertTrue(store.completeRecording(draft.id, partial, durationMs = 5_000L))
        return store.find(draft.id)!!
    }

    private fun session(seed: String): AccountSession =
        AccountSession("https://accounts.example.test", seed.repeat(64).take(64), "token-$seed", Long.MAX_VALUE)

    @Test
    fun signedOutCaptureStaysPrivateUnclaimedAcrossLoginAndRestart() {
        val captured = seedCompletedUnownedRecording()
        assertNull(recordingOwner(captured))

        val accountA = session("a")
        AccountSessions(context, { it.toByteArray() }, { String(it) }).save(accountA)

        // Signing in and recreating the store (simulated restart) never auto-claims, auto-uploads, or auto-transcribes.
        val restartedUnownedStore = MobileMeetingStore(context, personalOwnerScope = null)
        val stillUnclaimed = restartedUnownedStore.find(captured.id)!!
        assertEquals(CaptureOwnershipState.UNCLAIMED_LOCAL, UnclaimedCapturePolicy.ownershipState(stillUnclaimed, accountA.scope))
        assertFalse(UnclaimedCapturePolicy.canAutoSync(stillUnclaimed, accountA.scope))
        assertFalse(UnclaimedCapturePolicy.canAutoTranscribe(stillUnclaimed, accountA.scope))

        // Account A's personal store does not see unclaimed captures until explicit import.
        val accountAStore = MobileMeetingStore(context, personalOwnerScope = accountA.scope)
        assertNull(accountAStore.find(captured.id))
    }

    @Test
    fun explicitImportClaimsOnceAndRefusesDuplicateOrAccountSwitch() {
        val captured = seedCompletedUnownedRecording("Field memo")
        val sessions = AccountSessions(context, { it.toByteArray() }, { String(it) })
        val accountA = session("a")
        val accountB = session("b")
        sessions.save(accountA)

        val unownedStore = MobileMeetingStore(context, personalOwnerScope = null)

        // Switching accounts mid-flow refuses mismatched intended vs active session.
        val mismatch = UnclaimedCapturePolicy.claimUnclaimedOnce(unownedStore, captured.id, accountA, accountB)
        assertEquals(ClaimResult.RefusedSessionMismatch, mismatch)

        // Explicit import to intended Account A succeeds once.
        val imported = UnclaimedCapturePolicy.claimUnclaimedOnce(unownedStore, captured.id, accountA, accountA)
        assertEquals(ClaimResult.Imported(captured.id, accountA.scope), imported)

        // Second attempt by Account A reports already owned (no duplicate claim).
        val repeat = UnclaimedCapturePolicy.claimUnclaimedOnce(unownedStore, captured.id, accountA, accountA)
        assertEquals(ClaimResult.AlreadyOwnedBySameAccount(captured.id, accountA.scope), repeat)

        // Switching to Account B cannot claim or auto-sync Account A's capture.
        sessions.save(accountB)
        val claimedByA = MobileMeetingStore(context, personalOwnerScope = accountA.scope).find(captured.id)!!
        assertEquals(CaptureOwnershipState.OWNED_BY_OTHER_ACCOUNT, UnclaimedCapturePolicy.ownershipState(claimedByA, accountB.scope))
        assertFalse(UnclaimedCapturePolicy.canAutoSync(claimedByA, accountB.scope))
        assertFalse(UnclaimedCapturePolicy.canAutoTranscribe(claimedByA, accountB.scope))
        assertFalse(unownedStore.importUnownedRecording(captured.id, accountB))
        assertEquals(
            ClaimResult.RefusedOwnedByOtherAccount(captured.id, accountA.scope),
            UnclaimedCapturePolicy.claimUnclaimedOnce(unownedStore, captured.id, accountB, accountB),
        )
    }

    @Test
    fun offerAutomaticPersonalRecordingsSkipsUnclaimedAndOtherAccountCaptures() {
        val unclaimed = seedCompletedUnownedRecording("Unclaimed local")
        val accountA = session("a")
        val accountB = session("b")

        val storeB = MobileMeetingStore(context, personalOwnerScope = accountB.scope)
        val draftB = storeB.createDraft("Account B capture", adHoc = true)
        val partialB = storeB.claimRecording(draftB.id)!!
        assertTrue(storeB.markRecordingStarted(draftB.id))
        partialB.writeBytes(byteArrayOf(0x05, 0x06))
        assertTrue(storeB.completeRecording(draftB.id, partialB, durationMs = 4_000L))
        val ownedByB = storeB.find(draftB.id)!!

        val storage = MemoryCalendarStorage()
        val calA = AccountCalendar(
            session = accountA,
            storage = storage,
            mediaStore = null,
            recoverAudio = {},
            completedAudioFile = { null },
            phoneRecordings = { listOf(unclaimed, ownedByB) },
            phoneAudio = { java.io.File(context.filesDir, "recordings/$it.m4a") },
        )
        calA.refreshFeatures { _, _, _, _ ->
            org.json.JSONObject().put("userId", accountA.userId).put("features", org.json.JSONObject()
                .put("audioStorage", true)
                .put("transcriptArchive", true))
        }
        calA.offerAutomaticPersonalRecordings()
        assertNull(calA.upload(unclaimed.id))
        assertNull(calA.upload(ownedByB.id))
        assertNull(calA.phoneTranscripts.state(unclaimed.id))
        assertNull(calA.phoneTranscripts.state(ownedByB.id))
    }
}
