package app.halle.companion

import android.app.Activity
import android.content.Context
import android.view.WindowManager
import java.util.WeakHashMap
import java.util.concurrent.Executors
import java.util.concurrent.Future

/** The on-device speech SDK may require a visible Activity. Only final text uses background network sync. */
internal object PhoneRecognition {
    private val visible = WeakHashMap<Activity, Boolean>()
    private val executor = Executors.newSingleThreadExecutor()
    private var running: Future<*>? = null
    private var requested = false
    @Volatile private var generation = 0L

    @Synchronized fun enter(activity: Activity) {
        visible[activity] = true
        // Hall-e is on screen, so the reminder has nothing left to ask for; recognition carries on below.
        PhoneTranscriptReminder.cancel(activity.applicationContext)
        wake(activity.applicationContext)
    }

    @Synchronized fun leave(activity: Activity) {
        visible.remove(activity)
        applyKeepScreenOn(activity, false)
        if (visible.isEmpty()) {
            generation++
            requested = false
            running?.cancel(true)
            running = null
            // Recognition cannot run from the background. Say so once, off the main thread: this reads storage.
            val app = activity.applicationContext
            executor.execute { PhoneTranscriptReminder.refresh(app, visible = onScreen()) }
        }
    }

    /** True while a Hall-e screen is resumed, which is the only state AICore will run the recognizer in. */
    @Synchronized fun onScreen() = visible.isNotEmpty()

    @Synchronized fun wake(context: Context) {
        if (visible.isEmpty()) return
        if (running != null) {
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
                val ready = calendar.preparePhoneTranscripts(active, skipDirectEligible = true) { id, audio, locale ->
                    recognizePhoneAudio(
                        app,
                        audio,
                        locale,
                        checkpointStore = calendar.phoneTranscripts.chunkCheckpointStore(),
                        checkpointKey = id
                    ) { if (!active()) throw InterruptedException() }
                }
                // AICore refused while Hall-e was leaving the screen. The job is untouched; ask for one reopen.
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
