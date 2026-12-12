package app.halle.companion

/**
 * Pure, clock-injected state machine for microphone conflicts (e.g. recording a WhatsApp voice note
 * while Imba-Context is recording a meeting).
 *
 * Never hard-stops on `isClientSilenced == true`. Instead:
 * 1. Immediately pauses the recorder, excluding paused intervals from the elapsed clock.
 * 2. Fires a high-priority heads-up notification over the competing app with Stop vs Keep/Auto-resume.
 * 3. Debounces `isClientSilenced == false` transitions so rapid mic handoffs never flap or crash,
 *    and automatically resumes recording once the mic is genuinely free.
 */
internal enum class MicRecordingState { RECORDING, PAUSED_BY_SILENCE, STOPPED }

internal sealed interface MicConflictEffect {
    data object PauseRecorder : MicConflictEffect
    data object ShowConflictAlert : MicConflictEffect
    data object UpdateOngoingNotification : MicConflictEffect
    data class ScheduleAutoResume(val delayMs: Long, val generation: Long) : MicConflictEffect
    data object CancelScheduledResume : MicConflictEffect
    data object ResumeRecorder : MicConflictEffect
    data object DismissConflictAlert : MicConflictEffect
    data object StopAndSave : MicConflictEffect
}

internal data class MicConfigSnapshot(val clientAudioSessionId: Int, val isClientSilenced: Boolean)

/**
 * Determines whether another app (e.g., WhatsApp voice note) is currently holding/silencing the mic.
 * While paused via `MediaRecorder.pause()` or fallback segment stop, our own AudioRecord session may
 * leave Android's active configs list, so we treat any other active unsilenced session as keeping the
 * mic busy until it finishes.
 */
internal fun isMicSilencedByOtherApp(
    configs: List<MicConfigSnapshot>,
    ownSessionId: Int?,
    isCurrentlyPaused: Boolean,
): Boolean {
    val own = ownSessionId?.let { id -> configs.firstOrNull { it.clientAudioSessionId == id } }
    if (own != null) return own.isClientSilenced
    if (isCurrentlyPaused) {
        return configs.any { it.clientAudioSessionId != ownSessionId && !it.isClientSilenced }
    }
    return false
}

internal class MicConflictController(
    val startedElapsedMs: Long,
    private val resumeDebounceMs: Long = DEFAULT_RESUME_DEBOUNCE_MS,
) {
    var state: MicRecordingState = MicRecordingState.RECORDING
        private set
    var accumulatedPausedMs: Long = 0L
        private set
    var pausedAtElapsedMs: Long? = null
        private set
    var alertAcknowledged: Boolean = false
        private set
    var lastSilenced: Boolean = false
        private set

    private var resumeGeneration: Long = 0L
    private var resumeScheduled: Boolean = false

    fun onSilenceChanged(silenced: Boolean, nowElapsedMs: Long): List<MicConflictEffect> {
        if (state == MicRecordingState.STOPPED) return emptyList()
        lastSilenced = silenced
        if (silenced) {
            return when (state) {
                MicRecordingState.RECORDING -> {
                    state = MicRecordingState.PAUSED_BY_SILENCE
                    pausedAtElapsedMs = nowElapsedMs
                    alertAcknowledged = false
                    resumeGeneration++
                    resumeScheduled = false
                    listOf(
                        MicConflictEffect.CancelScheduledResume,
                        MicConflictEffect.PauseRecorder,
                        MicConflictEffect.UpdateOngoingNotification,
                        MicConflictEffect.ShowConflictAlert,
                    )
                }
                MicRecordingState.PAUSED_BY_SILENCE -> {
                    if (resumeScheduled) {
                        resumeGeneration++
                        resumeScheduled = false
                        listOf(MicConflictEffect.CancelScheduledResume)
                    } else emptyList()
                }
                MicRecordingState.STOPPED -> emptyList()
            }
        }
        // silenced == false
        if (state != MicRecordingState.PAUSED_BY_SILENCE || resumeScheduled) return emptyList()
        val generation = ++resumeGeneration
        resumeScheduled = true
        return listOf(MicConflictEffect.ScheduleAutoResume(resumeDebounceMs, generation))
    }

    fun onAutoResumeTimer(generation: Long, nowElapsedMs: Long): List<MicConflictEffect> {
        if (state != MicRecordingState.PAUSED_BY_SILENCE || !resumeScheduled || generation != resumeGeneration || lastSilenced) {
            return emptyList()
        }
        resumeScheduled = false
        finishPausedInterval(nowElapsedMs)
        state = MicRecordingState.RECORDING
        alertAcknowledged = false
        return listOf(
            MicConflictEffect.ResumeRecorder,
            MicConflictEffect.DismissConflictAlert,
            MicConflictEffect.UpdateOngoingNotification,
        )
    }

    /** User tapped "Seguir grabando" on the heads-up notification: acknowledge alert and keep auto-resume armed. */
    fun onUserKeepRecording(nowElapsedMs: Long): List<MicConflictEffect> {
        if (state == MicRecordingState.STOPPED) return emptyList()
        if (state != MicRecordingState.PAUSED_BY_SILENCE) {
            return listOf(MicConflictEffect.DismissConflictAlert)
        }
        alertAcknowledged = true
        if (!lastSilenced) {
            resumeGeneration++
            resumeScheduled = false
            finishPausedInterval(nowElapsedMs)
            state = MicRecordingState.RECORDING
            return listOf(
                MicConflictEffect.CancelScheduledResume,
                MicConflictEffect.ResumeRecorder,
                MicConflictEffect.DismissConflictAlert,
                MicConflictEffect.UpdateOngoingNotification,
            )
        }
        return listOf(MicConflictEffect.DismissConflictAlert)
    }

    /** User tapped "Reanudar" in the ongoing notification or Órbita UI while paused. */
    fun onUserResume(nowElapsedMs: Long): List<MicConflictEffect> {
        if (state != MicRecordingState.PAUSED_BY_SILENCE) return emptyList()
        resumeGeneration++
        resumeScheduled = false
        finishPausedInterval(nowElapsedMs)
        state = MicRecordingState.RECORDING
        alertAcknowledged = false
        return listOf(
            MicConflictEffect.CancelScheduledResume,
            MicConflictEffect.ResumeRecorder,
            MicConflictEffect.DismissConflictAlert,
            MicConflictEffect.UpdateOngoingNotification,
        )
    }

    /** User tapped "Detener reunión" on the heads-up alert, ongoing notification, or Órbita UI. */
    fun onUserStop(nowElapsedMs: Long): List<MicConflictEffect> {
        if (state == MicRecordingState.STOPPED) return emptyList()
        if (state == MicRecordingState.PAUSED_BY_SILENCE) finishPausedInterval(nowElapsedMs)
        state = MicRecordingState.STOPPED
        resumeGeneration++
        resumeScheduled = false
        return listOf(
            MicConflictEffect.CancelScheduledResume,
            MicConflictEffect.DismissConflictAlert,
            MicConflictEffect.StopAndSave,
        )
    }

    fun totalPausedMs(nowElapsedMs: Long): Long {
        val currentPause = pausedAtElapsedMs?.let { (nowElapsedMs - it).coerceAtLeast(0L) } ?: 0L
        return accumulatedPausedMs + currentPause
    }

    fun activeRecordedMs(nowElapsedMs: Long): Long =
        ((nowElapsedMs - startedElapsedMs) - totalPausedMs(nowElapsedMs)).coerceAtLeast(0L)

    private fun finishPausedInterval(nowElapsedMs: Long) {
        pausedAtElapsedMs?.let { start ->
            accumulatedPausedMs += (nowElapsedMs - start).coerceAtLeast(0L)
        }
        pausedAtElapsedMs = null
    }

    companion object {
        const val DEFAULT_RESUME_DEBOUNCE_MS = 600L
    }
}
