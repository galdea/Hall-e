package app.halle.companion

import android.app.Activity
import android.content.Context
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
        wake(activity.applicationContext)
    }

    @Synchronized fun leave(activity: Activity) {
        visible.remove(activity)
        if (visible.isEmpty()) {
            generation++
            requested = false
            running?.cancel(true)
            running = null
        }
    }

    @Synchronized fun wake(context: Context) {
        if (visible.isEmpty()) return
        if (running != null) {
            requested = true
            return
        }
        val app = context.applicationContext
        val epoch = generation
        running = executor.submit {
            try {
                val sessions = AccountSessions(app)
                val owner = sessions.current() ?: return@submit
                val active = { epoch == generation && !Thread.currentThread().isInterrupted && sessions.current() == owner }
                val calendar = AccountCalendar(app, owner)
                val ready = calendar.preparePhoneTranscripts(active) { audio, locale ->
                    recognizePhoneAudio(app, audio, locale) { if (!active()) throw InterruptedException() }
                }
                if (ready && active()) {
                    AccountSyncJob.scheduleTransfer(app)
                    AccountSync.run(app) {}
                }
            } finally {
                finished(app, epoch)
            }
        }
    }

    @Synchronized private fun finished(context: Context, epoch: Long) {
        if (epoch != generation) return
        running = null
        if (requested) {
            requested = false
            wake(context)
        }
    }
}
