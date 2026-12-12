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
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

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
            val followUp = JSONObject().put("title", "Riela seguimiento")
                .put("participants", JSONArray().put("ana@example.test"))
            val suggestions = CountDownLatch(1)
            instrumentation.runOnMainSync {
                val ui = OrbitaKit(activity)
                dialog = projectNameForm(activity, ui, null, "Riela", listOf(meeting, followUp), selected, true,
                    isCurrent = { session.userId.isNotBlank() },
                    save = { _, _ -> actions++ }, invite = { _, _ -> actions++ },
                    ownerEmail = "owner@example.test",
                    gmailRememberedSearch = { project, receive ->
                        check(project == "Riela" && selected.isEmpty())
                        receive(listOf("ana", "beto", "owner").map {
                            GmailProjectSuggestions.Person("$it@example.test", sender = true)
                        })
                        suggestions.countDown()
                    }).show()
            }
            check(suggestions.await(5, TimeUnit.SECONDS)) { "Remembered suggestions never arrived" }
            instrumentation.waitForIdleSync()
            val screenshot = File(activity.cacheDir, "project-first-invite-synthetic.png")
            instrumentation.runOnMainSync {
                val current = requireNotNull(dialog)
                val decor = requireNotNull(current.window).decorView
                fun descendants(view: View): List<View> = listOf(view) +
                    if (view is ViewGroup) (0 until view.childCount).flatMap { descendants(view.getChildAt(it)) } else emptyList()
                val checks = descendants(decor).filterIsInstance<CheckBox>()
                check(listOf("ana@example.test", "beto@example.test").all { email -> checks.any { it.text.startsWith(email) } })
                val ana = checks.single { it.text.startsWith("ana@example.test") }
                val beto = checks.single { it.text.startsWith("beto@example.test") }
                check(checks.size == 2 && ana.isChecked && !beto.isChecked)
                check(selected == setOf("ana@example.test") && actions == 0)
                ana.performClick()
                check(selected.isEmpty() && !current.getButton(AlertDialog.BUTTON_NEUTRAL).isEnabled)
                beto.performClick()
                check(selected == setOf("beto@example.test") && current.getButton(AlertDialog.BUTTON_NEUTRAL).isEnabled)
                beto.performClick()
                ana.performClick()
                checks.forEach { it.jumpDrawablesToCurrentState() }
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
            return "Synthetic calendar and Gmail: only frequent sender preselected, owner excluded, deselect and reselect passed, cancel sent nothing. Dialog: ${screenshot.absolutePath}"
        } finally {
            instrumentation.runOnMainSync { dialog?.dismiss(); activity.finish() }
        }
    }
}
