package app.halle.companion

import android.app.Activity
import android.content.Context
import android.view.WindowManager
import java.util.WeakHashMap
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit

/** The on-device speech SDK may require a visible Activity. Only final text uses background network sync. */
internal object PhoneRecognition {
    private val visible = WeakHashMap<Activity, Boolean>()
    private val executor = Executors.newSingleThreadExecutor()
    private val timer = Executors.newSingleThreadScheduledExecutor()
    private var running: Future<*>? = null
    private var requested = false
    @Volatile private var generation = 0L
    /** Invalidated by the next [enter] or [leave], so only the latest departure ever cancels anything. */
    private var departure = 0L

    /**
     * How long a departure waits before recognition is cancelled. Moving between Imba-Context's own screens takes
     * a moment with nothing resumed, and chunked recognition can be minutes of work to throw away.
     */
    internal var graceMillis = 5_000L
    internal var schedule: (Long, () -> Boolean) -> Unit = { delayMs, action ->
        timer.schedule(Runnable { action() }, delayMs, TimeUnit.MILLISECONDS)
    }

    @Synchronized fun enter(activity: Activity) {
        visible[activity] = true
        // A screen is back before the grace period ran out: the work in flight is kept.
        departure++
        // A foreground-wait reminder is no longer needed; keep a failed-job alert actionable.
        PhoneTranscriptReminder.cancelForegroundWait(activity.applicationContext)
        wake(activity.applicationContext)
    }

    @Synchronized fun leave(activity: Activity) {
        visible.remove(activity)
        applyKeepScreenOn(activity, false)
        if (visible.isEmpty()) {
            val token = ++departure
            val app = activity.applicationContext
            schedule(graceMillis) { cancelAfterGrace(app, token) }
        }
    }

    /**
     * Runs once the grace period expires. Another Imba-Context screen having opened meanwhile cancels nothing.
     * Returns whether this departure is the one that stopped recognition.
     */
    @Synchronized internal fun cancelAfterGrace(context: Context, token: Long): Boolean {
        if (token != departure || visible.isNotEmpty()) return false
        generation++
        requested = false
        running?.cancel(true)
        running = null
        // Recognition cannot run from the background. Say so once, off the main thread: this reads storage.
        executor.execute { PhoneTranscriptReminder.refresh(context, visible = onScreen()) }
        return true
    }

    /** True while a Imba-Context screen is resumed, which is the only state AICore will run the recognizer in. */
    @Synchronized fun onScreen() = visible.isNotEmpty()

    @Synchronized fun wake(context: Context) {
        if (visible.isEmpty()) return
        if (running != null) {
            // A screen that opened while recognition was already running still has to stay awake for it.
            setKeepScreenOn(true)
            requested = true
            return
        }
        val app = context.applicationContext
        val epoch = generation
        setKeepScreenOn(true)
        running = executor.submit {
            try {
                val sessions = AccountSessions(app)
                val owner = sessions.current() ?: return@submit
                val active = { epoch == generation && !Thread.currentThread().isInterrupted && sessions.current() == owner }
                val calendar = AccountCalendar(app, owner)
                val ready = calendar.preparePhoneTranscripts(active, skipDirectEligible = true,
                    stillVisible = ::onScreen) { id, audio, locale ->
                    recognizePhoneAudio(
                        app,
                        audio,
                        locale,
                        checkpointStore = calendar.phoneTranscripts.chunkCheckpointStore(),
                        checkpointKey = id
                    ) { if (!active()) throw InterruptedException() }
                }
                // AICore refused while Imba-Context was leaving the screen. The job is untouched; ask for one reopen.
                if (calendar.foregroundRequired) PhoneTranscriptReminder.refresh(app, visible = onScreen())
                if (ready && active()) {
                    AccountSyncJob.scheduleTransfer(app)
                    AccountSync.run(app) {}
                }
            } finally {
                finished(app, epoch)
            }
        }
    }

    @Synchronized private fun setKeepScreenOn(enabled: Boolean) {
        for (activity in visible.keys.toList()) {
            applyKeepScreenOn(activity, enabled)
        }
    }

    private fun applyKeepScreenOn(activity: Activity, enabled: Boolean) {
        runCatching {
            activity.runOnUiThread {
                if (enabled) activity.window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                else activity.window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
        }
    }

    @Synchronized private fun finished(context: Context, epoch: Long) {
        if (epoch != generation) return
        setKeepScreenOn(false)
        running = null
        if (requested) {
            requested = false
            wake(context)
        }
    }
}
