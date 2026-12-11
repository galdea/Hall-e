package app.halle.companion

import android.app.Activity
import android.app.AlertDialog
import android.app.Instrumentation
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.widget.TextView
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.time.Instant
import java.util.UUID

/** Called only by the staging instrumentation runner. No device calendars or accounts are read. */
internal object CalendarClashInstrumentation {
    fun run(instrumentation: Instrumentation): String {
        check(BuildConfig.STAGING) { "Calendar fixture requires staging" }
        val intent = Intent().setClassName(instrumentation.targetContext, CalendarClashTestActivity::class.java.name)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val activity = instrumentation.startActivitySync(intent)
        val owner = AccountSession("https://calendar-fixture.invalid", UUID.randomUUID().toString(), "synthetic", Long.MAX_VALUE)
        val links = LinkedGoogleCalendars(activity, owner.scope)
        val emails = listOf("first@example.test", "second@example.test")
        val start = Instant.parse("2027-04-06T09:00:00Z")
        val end = start.plusSeconds(3600)
        val checked = mutableListOf<String>()
        var writes = 0
        var dialog: AlertDialog? = null
        try {
            emails.forEach { links.link(it, listOf(LinkedCalendar(it, "Synthetic")), emails) }
            val http = CalendarHttp { path, token, body ->
                check(body == null)
                val email = token.removePrefix("fixture:")
                check(email in emails)
                when {
                    path.startsWith("users/me/calendarList?") -> GoogleReply(200, JSONObject().put("items", JSONArray().put(
                        JSONObject().put("id", email).put("primary", true).put("accessRole", "owner"))))
                    path.startsWith("calendars/") -> {
                        checked += email
                        val rows = JSONArray()
                        if (email == emails.last()) rows.put(JSONObject().put("id", "synthetic-busy")
                            .put("summary", "Private fixture title")
                            .put("start", JSONObject().put("dateTime", start.toString()))
                            .put("end", JSONObject().put("dateTime", end.toString())))
                        GoogleReply(200, JSONObject().put("timeZone", "UTC").put("items", rows))
                    }
                    else -> error("Unexpected synthetic provider call")
                }
            }
            val schedule = LinkedSchedule(activity, owner, http, current = { owner }, getRoster = { emails },
                getToken = { "fixture:" + it }, deviceBusy = { _, _ -> false })
            fun propose(from: Instant, until: Instant) {
                try {
                    schedule.requireAvailable(from, until, emails.first(), emails.first())
                    writes++
                } catch (e: GoogleRejected) {
                    check(e.textRes == R.string.schedule_overlap)
                    dialog = calendarConflictDialog(AlertDialog.Builder(activity)) { writes++ }.show()
                }
            }
            instrumentation.runOnMainSync { propose(start, end) }
            instrumentation.waitForIdleSync()
            check(checked.toSet() == emails.toSet()) { "Both synthetic calendars must be checked" }
            check(writes == 0 && dialog?.isShowing == true) { "Warning must precede the write" }
            val screenshot = File(activity.cacheDir, "calendar-clash-synthetic.png")
            instrumentation.runOnMainSync {
                val decor = requireNotNull(dialog?.window).decorView
                val warning = requireNotNull(dialog).findViewById<TextView>(android.R.id.message)?.text.toString()
                check(warning.contains("calendarios conectados") && !warning.contains("Private fixture title"))
                check(decor.width > 0 && decor.height > 0)
                val image = Bitmap.createBitmap(decor.width, decor.height, Bitmap.Config.ARGB_8888)
                decor.draw(Canvas(image))
                screenshot.outputStream().use { check(image.compress(Bitmap.CompressFormat.PNG, 100, it)) }
                image.recycle()
                requireNotNull(dialog).getButton(AlertDialog.BUTTON_NEGATIVE).performClick()
            }
            instrumentation.waitForIdleSync()
            check(writes == 0 && dialog?.isShowing == false) { "Cancel must not write" }
            instrumentation.runOnMainSync { propose(end, end.plusSeconds(3600)) }
            check(writes == 1) { "Rescheduling to a free slot must write once" }
            writes = 0
            checked.clear()
            instrumentation.runOnMainSync { propose(start, end) }
            instrumentation.waitForIdleSync()
            check(writes == 0 && dialog?.isShowing == true && checked.toSet() == emails.toSet())
            instrumentation.runOnMainSync { requireNotNull(dialog).getButton(AlertDialog.BUTTON_POSITIVE).performClick() }
            instrumentation.waitForIdleSync()
            check(writes == 1 && dialog?.isShowing == false) { "Explicit acceptance must write once" }
            return "Calendar clash: two synthetic emails checked; cancel 0 writes; reschedule 1; accept 1. Dialog: ${screenshot.absolutePath}"
        } finally {
            instrumentation.runOnMainSync { dialog?.dismiss(); activity.finish() }
            links.clearOnDeletion()
        }
    }
}
