package app.halle.companion

/** Ownership classification for local Android captures. */
enum class CaptureOwnershipState {
    UNCLAIMED_LOCAL,
    OWNED_BY_ACTIVE_ACCOUNT,
    OWNED_BY_OTHER_ACCOUNT,
}

sealed interface ClaimResult {
    data class Imported(val meetingId: String, val accountScope: String) : ClaimResult
    data class AlreadyOwnedBySameAccount(val meetingId: String, val accountScope: String) : ClaimResult
    data class RefusedOwnedByOtherAccount(val meetingId: String, val ownerScope: String) : ClaimResult
    object RefusedNoActiveSession : ClaimResult
    object RefusedSessionMismatch : ClaimResult
    object RefusedTrashedOrIncomplete : ClaimResult
}

/**
 * Enforces HAL-13 signed-out capture privacy and explicit single-account import rules:
 * - Signed-out captures stay private local unclaimed (`UNCLAIMED_LOCAL`).
 * - Signing in or restarting never auto-claims, auto-uploads, or auto-transcribes unclaimed audio.
 * - Explicit import claims a completed capture once to the intended active session and safely refuses
 *   re-claims, cross-account claims, trashed/incomplete captures, and inactive sessions.
 */
internal object UnclaimedCapturePolicy {
    fun ownershipState(meeting: MobileMeeting, activeScope: String?): CaptureOwnershipState {
        val owner = recordingOwner(meeting) ?: return CaptureOwnershipState.UNCLAIMED_LOCAL
        return if (activeScope != null && owner == activeScope) {
            CaptureOwnershipState.OWNED_BY_ACTIVE_ACCOUNT
        } else {
            CaptureOwnershipState.OWNED_BY_OTHER_ACCOUNT
        }
    }

    fun canAutoSync(meeting: MobileMeeting, activeScope: String?): Boolean {
        if (activeScope == null || meeting.trashedAtMs != null) return false
        return ownershipState(meeting, activeScope) == CaptureOwnershipState.OWNED_BY_ACTIVE_ACCOUNT
    }

    fun canAutoTranscribe(meeting: MobileMeeting, activeScope: String?): Boolean {
        if (activeScope == null || meeting.trashedAtMs != null) return false
        return ownershipState(meeting, activeScope) == CaptureOwnershipState.OWNED_BY_ACTIVE_ACCOUNT
    }

    fun claimUnclaimedOnce(
        unownedStore: MobileMeetingStore,
        meetingId: String,
        intendedSession: AccountSession?,
        currentSession: AccountSession?,
    ): ClaimResult {
        if (intendedSession == null || currentSession == null) return ClaimResult.RefusedNoActiveSession
        if (intendedSession != currentSession) return ClaimResult.RefusedSessionMismatch

        val meeting = unownedStore.findAcrossOwners(meetingId) ?: return ClaimResult.RefusedTrashedOrIncomplete
        if (meeting.trashedAtMs != null) return ClaimResult.RefusedTrashedOrIncomplete

        return when (val existingOwner = recordingOwner(meeting)) {
            null -> {
                if (unownedStore.importUnownedRecording(meetingId, intendedSession, activeSession = { currentSession })) {
                    ClaimResult.Imported(meetingId, intendedSession.scope)
                } else {
                    ClaimResult.RefusedTrashedOrIncomplete
                }
            }
            intendedSession.scope -> ClaimResult.AlreadyOwnedBySameAccount(meetingId, intendedSession.scope)
            else -> ClaimResult.RefusedOwnedByOtherAccount(meetingId, existingOwner)
        }
    }
}
