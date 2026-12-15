package app.halle.companion

/** Best effort acoustic quiet detection. No speech or audio leaves the recorder. */
internal class QuietRecordingReminder(
    private val quietThreshold: Int = 120,
    private val quietDurationMs: Long = 20_000L,
) {
    private var quietSince: Long? = null
    private var alerted = false

    fun reset() { quietSince = null; alerted = false }

    /** A missing sample means audio was unavailable, not that the meeting was quiet. */
    fun sample(nowMs: Long, amplitude: Int?): Boolean {
        if (amplitude == null || amplitude > quietThreshold) {
            reset()
            return false
        }
        val since = quietSince ?: nowMs.also { quietSince = it }
        if (!alerted && nowMs - since >= quietDurationMs) {
            alerted = true
            return true
        }
        return false
    }
}
