package app.halle.companion

import android.app.AlertDialog
import android.app.Instrumentation
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import android.view.ViewGroup
import android.widget.CheckBox
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

/** Staging-only synthetic presenter; no real session, account, calendars or network. */
internal object ProjectNameFormProbe {
    fun run(instrumentation: Instrumentation): String {
        check(BuildConfig.STAGING && BuildConfig.DEBUG)
        val activity = instrumentation.startActivitySync(Intent()
            .setClassName(instrumentation.targetContext, CalendarClashTestActivity::class.java.name)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        val session = AccountSession("https://fixture.invalid", UUID.randomUUID().toString(), "synthetic", Long.MAX_VALUE)
        val selected = linkedSetOf<String>()
        var actions = 0
        var dialog: AlertDialog? = null
        try {
            val meeting = JSONObject().put("title", "Riela reunión sintética")
                .put("participants", JSONArray().put("ana@example.test").put("beto@example.test"))
            instrumentation.runOnMainSync {
                val ui = OrbitaKit(activity)
                dialog = projectNameForm(activity, ui, null, "Riela", listOf(meeting), selected, true,
                    isCurrent = { session.userId.isNotBlank() },
                    save = { _, _ -> actions++ }, invite = { _, _ -> actions++ }).show()
            }
            instrumentation.waitForIdleSync()
            val screenshot = File(activity.cacheDir, "project-first-invite-synthetic.png")
            instrumentation.runOnMainSync {
                val current = requireNotNull(dialog)
                val decor = requireNotNull(current.window).decorView
                fun descendants(view: View): List<View> = listOf(view) +
                    if (view is ViewGroup) (0 until view.childCount).flatMap { descendants(view.getChildAt(it)) } else emptyList()
                val checks = descendants(decor).filterIsInstance<CheckBox>()
                check(listOf("ana@example.test", "beto@example.test").all { email -> checks.any { it.text.startsWith(email) } })
                checks.first { it.text.startsWith("ana@example.test") }.performClick()
                check(selected == setOf("ana@example.test") && actions == 0)
                check(current.getButton(AlertDialog.BUTTON_NEUTRAL).text == "Crear e invitar")
                check(decor.width > 0 && decor.height > 0)
                val image = Bitmap.createBitmap(decor.width, decor.height, Bitmap.Config.ARGB_8888)
                decor.draw(Canvas(image))
                screenshot.outputStream().use { check(image.compress(Bitmap.CompressFormat.PNG, 100, it)) }
                image.recycle()
                current.getButton(AlertDialog.BUTTON_NEGATIVE).performClick()
            }
            check(actions == 0)
            return "Synthetic first-save form: selection did not write or call a service. Dialog: ${screenshot.absolutePath}"
        } finally {
            instrumentation.runOnMainSync { dialog?.dismiss(); activity.finish() }
        }
    }
}
