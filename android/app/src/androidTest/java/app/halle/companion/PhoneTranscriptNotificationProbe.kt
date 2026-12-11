package app.halle.companion

import android.Manifest
import android.app.Instrumentation
import android.app.NotificationManager
import android.app.job.JobScheduler
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.os.Build
import android.os.SystemClock
import android.view.View
import androidx.core.app.NotificationManagerCompat
import java.io.File
import java.util.UUID

/** Physical probe for a fresh, separate staging installation; no live service or provider. */
internal object PhoneTranscriptNotificationProbe {
    fun run(instrumentation: Instrumentation): String {
        val app = instrumentation.targetContext.applicationContext
        check(BuildConfig.STAGING) { "SKIP: requires a separate staging package" }
        val accountPrefs = app.getSharedPreferences("account-sessions-v1", Context.MODE_PRIVATE)
        val reminderPrefs = app.getSharedPreferences("phone-transcript-reminders", Context.MODE_PRIVATE)
        val sessions = AccountSessions(app)
        val manager = app.getSystemService(NotificationManager::class.java)
        val scheduler = app.getSystemService(JobScheduler::class.java)
        check(accountPrefs.all.isEmpty() && reminderPrefs.all.all { (key, value) -> key == "retry-alert" && value == false } && sessions.stored() == null &&
            manager.activeNotifications.isEmpty() && scheduler.allPendingJobs.isEmpty()) {
            "SKIP: staging package contains account, notification, or scheduled-job data"
        }
        check(NotificationManagerCompat.from(app).areNotificationsEnabled() &&
            (Build.VERSION.SDK_INT < 33 || app.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED)) {
            "SKIP: notification permission is disabled"
        }
        // Never reach a live provider; the real sync scheduler can only see a loopback origin.
        val session = AccountSession("https://127.0.0.1:1", UUID.randomUUID().toString(), UUID.randomUUID().toString(),
            System.currentTimeMillis() + 600_000)
        val id = UUID.randomUUID().toString()
        val cacheDir = File(app.noBackupFilesDir, "phone-final-text/${session.scope}")
        var ownsSession = false
        try {
            sessions.save(session)
            ownsSession = true
            val cal = AccountCalendar(app, session)
            check(cal.phoneTranscripts.enqueue(id, UUID.randomUUID().toString(), personal = true, onDeviceOnly = true))
            check(AccountTranscriptCache(cacheDir).write(id, "Synthetic notification probe.") { true })
            cal.phoneTranscripts.fail(id, "model")
            PhoneTranscriptReminder.refresh(app, visible = false)
            val deliveryDeadline = SystemClock.uptimeMillis() + 5_000
            while (manager.activeNotifications.none { it.id == PhoneTranscriptReminder.NOTIFICATION_ID } &&
                SystemClock.uptimeMillis() < deliveryDeadline) SystemClock.sleep(50)
            val notices = manager.activeNotifications.filter { it.id == PhoneTranscriptReminder.NOTIFICATION_ID }
            check(notices.size == 1) { "SKIP: notification channel did not deliver a visible app notification" }
            val notice = notices.single().notification
            check(notice.extras.getCharSequence("android.title")?.toString() == "Reintentar transcripción")
            // Render only the app-provided notification RemoteViews, if Android exposes one.
            val content = if (Build.VERSION.SDK_INT >= 24) runCatching {
                android.app.Notification.Builder.recoverBuilder(app, notice).createContentView()
            }.getOrNull() else notice.contentView
            var image: File? = null
            if (content != null) instrumentation.runOnMainSync {
                image = runCatching {
                    val view = content.apply(app, null)
                    view.measure(View.MeasureSpec.makeMeasureSpec(720, View.MeasureSpec.EXACTLY),
                        View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
                    view.layout(0, 0, view.measuredWidth, view.measuredHeight)
                    require(view.height > 0)
                    val picture = android.graphics.Picture()
                    val canvas = picture.beginRecording(view.width, view.height)
                    try { view.draw(canvas) } finally { picture.endRecording() }
                    val bitmap = Bitmap.createBitmap(picture, view.width, view.height, Bitmap.Config.ARGB_8888)
                    try {
                        File(app.cacheDir, "synthetic-transcription-notification.png").also { file ->
                            file.outputStream().use { check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it)) }
                        }
                    } finally { bitmap.recycle() }
                }.getOrNull()
            }
            val tap = requireNotNull(notice.contentIntent)
            fun dispatchTap() {
                if (Build.VERSION.SDK_INT >= 34) {
                    val options = android.app.ActivityOptions.makeBasic()
                        .setPendingIntentBackgroundActivityStartMode(android.app.ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED)
                    tap.send(app, 0, null, null, null, null, options.toBundle())
                } else tap.send()
            }
            dispatchTap()
            val deadline = SystemClock.uptimeMillis() + 10_000
            while (cal.phoneTranscripts.state(id)?.optString("phase") != "ready" && SystemClock.uptimeMillis() < deadline)
                SystemClock.sleep(50)
            check(cal.phoneTranscripts.state(id)?.optString("phase") == "ready") { "Notification tap did not retry the queued job" }
            check(cal.phoneTranscripts.state(id)?.optBoolean("onDeviceOnly") == true)
            dispatchTap()
            instrumentation.waitForIdleSync()
            check(cal.phoneTranscripts.state(id)?.optString("phase") == "ready") { "Repeat tap changed the retried job" }
            return "PASS real notification tap and idempotent retry; isolated image: ${image?.absolutePath ?: "unavailable (system template)"}"
        } finally {
            if (ownsSession && sessions.current() == session) {
                AccountCalendar(app, session).phoneTranscripts.discard(id)
                sessions.logout(session, false)
                scheduler.cancel(0x484143)
                PhoneTranscriptReminder.cancel(app)
                app.deleteSharedPreferences("private-calendar-${session.scope}")
                cacheDir.deleteRecursively()
                accountPrefs.edit().clear().commit()
                reminderPrefs.edit().clear().commit()
            }
        }
    }
}
