package app.halle.companion

import android.app.Activity
import android.app.Instrumentation
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.SystemClock
import androidx.core.content.FileProvider
import java.io.File

/**
 * Copiar transcripción, Descargar .md and Compartir… against the real Android services
 * that unit tests cannot reach: the clipboard, the share chooser, the document picker and
 * a FileProvider grant. Synthetic Markdown only — no account, no server, no recording.
 *
 * Staging builds hide these actions in the UI, so this is how they are device-checked.
 * Every system screen is intercepted by a blocking [Instrumentation.ActivityMonitor]:
 * nothing opens, and nothing leaves the app.
 *
 * Run (the app under test must be installed; it starts on Órbita, signed in or not):
 *   adb shell am instrument -w -r <app id>.test/app.halle.companion.TranscriptSharingInstrumentation
 */
class TranscriptSharingInstrumentation : Instrumentation() {
    private val passed = mutableListOf<String>()
    private var workflow: String? = null
    private var fixtureId: String? = null

    override fun onCreate(arguments: Bundle?) {
        super.onCreate(arguments)
        workflow = arguments?.getString("workflow")
        fixtureId = arguments?.getString("fixture")
        start()
    }

    override fun onStart() {
        val out = Bundle()
        var activity: Activity? = null
        try {
            if (workflow != null) {
                check(BuildConfig.STAGING && BuildConfig.DEBUG) { "Workflow checks need the isolated staging debug build" }
                val report = when (workflow) {
                    "calendar" -> CalendarClashInstrumentation.run(this)
                    "notification" -> PhoneTranscriptNotificationProbe.run(this)
                    "speech" -> DeviceSpeechCheck.run(this)
                    "speech-fixture" -> DeviceSpeechCheck.runFixture(this, requireNotNull(fixtureId))
                    "project-setup" -> ProjectNameFormProbe.run(this)
                    else -> error("Unknown workflow")
                }
                out.putString(Instrumentation.REPORT_KEY_STREAMRESULT, report)
                finish(Activity.RESULT_OK, out)
                return
            }
            activity = launch()
            val messages = mutableListOf<String>()
            val actions = TranscriptMarkdownActions(activity) { synchronized(messages) { messages += it } }
            copyPutsTheMarkdownOnTheClipboard(activity, actions)
            shortTranscriptIsSharedAsText(actions)
            transcriptAtTheLimitIsStillText(actions)
            longTranscriptIsSharedAsAGrantedStream(activity, actions)
            downloadOffersADocumentAndWritesIt(activity, actions, messages)
            cancelledDownloadLeavesNothingStaged(activity, actions)
            out.putString(Instrumentation.REPORT_KEY_STREAMRESULT, "OK (${passed.size} checks)\n" + passed.joinToString("\n") { "  ✓ $it" } + "\n")
            finish(Activity.RESULT_OK, out)
        } catch (t: Throwable) {
            out.putString(Instrumentation.REPORT_KEY_STREAMRESULT,
                "FAILED after ${passed.size} checks\n" + passed.joinToString("\n") { "  ✓ $it" } + "\n  ✗ " + t + "\n" + t.stackTraceToString() + "\n")
            finish(Activity.RESULT_CANCELED, out)
        } finally {
            activity?.let { a -> runOnMainSync { a.finish() } }
        }
    }

    /** The app's own launcher activity, in front, so the clipboard can be read back. */
    private fun launch(): Activity {
        val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
            .setClassName(targetContext, "app.halle.companion.MainActivity")
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val activity = startActivitySync(intent)
        waitForIdleSync()
        val until = SystemClock.uptimeMillis() + 5_000
        while (!activity.hasWindowFocus() && SystemClock.uptimeMillis() < until) SystemClock.sleep(50)
        check(activity.hasWindowFocus()) { "The app never came to the front; unlock the phone and retry." }
        return activity
    }

    private fun copyPutsTheMarkdownOnTheClipboard(activity: Activity, actions: TranscriptMarkdownActions) {
        val markdown = TranscriptMarkdown.document(title = "QA copiar", body = "Hola.\n\n**Ana:** prueba sintética.")
        runOnMainSync { actions.copy(markdown) }
        var clip: CharSequence? = null
        runOnMainSync {
            val clipboard = activity.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            clip = clipboard.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text
            // Leave the clipboard empty rather than holding test text.
            clipboard.clearPrimaryClip()
        }
        check(clip?.toString() == markdown) { "Clipboard held ${clip?.length} chars, expected the ${markdown.length}-char Markdown" }
        passed += "Copiar puts the exact Markdown on the clipboard"
    }

    private fun shortTranscriptIsSharedAsText(actions: TranscriptMarkdownActions) {
        val markdown = TranscriptMarkdown.document(title = "QA compartir", body = "Texto corto.")
        val shared = share(actions, markdown, "2026-12-04 QA compartir.md", "Transcripción · QA compartir")
        check(shared.getStringExtra(Intent.EXTRA_TEXT) == markdown) { "Short share did not carry the text" }
        check(!shared.hasExtra(Intent.EXTRA_STREAM)) { "Short share also carried a stream" }
        passed += "Compartir: chooser titled \"Compartir transcripción\", text/markdown, subject, text inline"
    }

    private fun transcriptAtTheLimitIsStillText(actions: TranscriptMarkdownActions) {
        val markdown = "a".repeat(120_000)
        val shared = share(actions, markdown, "limite.md", "Transcripción · límite")
        check(shared.getStringExtra(Intent.EXTRA_TEXT)?.length == 120_000) { "120,000 chars should still be shared as text" }
        check(!shared.hasExtra(Intent.EXTRA_STREAM)) { "120,000 chars should not be staged" }
        passed += "Compartir: exactly 120,000 chars still goes as text"
    }

    private fun longTranscriptIsSharedAsAGrantedStream(activity: Activity, actions: TranscriptMarkdownActions) {
        val body = buildString { var i = 0; while (length <= 130_000) append("Línea ").append(i++).append(" de prueba sintética.\n") }
        val markdown = TranscriptMarkdown.document(title = "QA larga", body = body)
        check(markdown.length > 120_000)
        val name = "2026-12-04 QA larga.md"
        val shared = share(actions, markdown, name, "Transcripción · QA larga")
        check(!shared.hasExtra(Intent.EXTRA_TEXT)) { "Long share still put the text in an extra" }
        @Suppress("DEPRECATION")
        val uri = shared.getParcelableExtra<Uri>(Intent.EXTRA_STREAM) ?: error("Long share carried no EXTRA_STREAM")
        check(uri.scheme == "content" && uri.authority == activity.packageName + ".recordings") { "Unexpected stream $uri" }
        check(shared.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION != 0) { "Stream has no read grant" }
        check(shared.clipData?.getItemAt(0)?.uri == uri) { "ClipData does not carry the stream, so the grant would not reach the target" }
        val read = activity.contentResolver.openInputStream(uri)!!.use { it.readBytes().toString(Charsets.UTF_8) }
        check(read == markdown) { "Stream served ${read.length} chars, expected ${markdown.length}" }
        check(File(activity.cacheDir, "transcript-exports/$name").isFile) { "Staged copy missing" }
        passed += "Compartir: ${markdown.length} chars goes as a content:// stream with a read grant and ClipData, serving the exact Markdown"
    }

    private fun downloadOffersADocumentAndWritesIt(activity: Activity, actions: TranscriptMarkdownActions, messages: MutableList<String>) {
        val markdown = TranscriptMarkdown.document(title = "QA descargar", body = "Contenido sintético.")
        val name = "2026-12-04 QA descargar.md"
        val picked = intercept(Intent.ACTION_CREATE_DOCUMENT) { actions.download(markdown, name) }
        check(picked.type == "text/markdown") { "Document type ${picked.type}" }
        check(picked.hasCategory(Intent.CATEGORY_OPENABLE)) { "Document intent is not OPENABLE" }
        check(picked.getStringExtra(Intent.EXTRA_TITLE) == name) { "Suggested name ${picked.getStringExtra(Intent.EXTRA_TITLE)}" }
        check(!picked.hasExtra(Intent.EXTRA_TEXT)) { "Document intent carried the transcript" }
        val staged = File(activity.cacheDir, "transcript-exports/$name")
        check(staged.isFile) { "Nothing was staged for the picker" }
        passed += "Descargar .md: CREATE_DOCUMENT, OPENABLE, text/markdown, suggested name, no text in the intent"

        // Stand in for the folder the person picks: a file this app's FileProvider can write.
        val target = File(activity.filesDir, "recordings/qa-transcript-download.md").apply { parentFile?.mkdirs(); writeText("old") }
        try {
            val uri = FileProvider.getUriForFile(activity, activity.packageName + ".recordings", target)
            var handled = false
            runOnMainSync { handled = actions.result(requestCode(), Activity.RESULT_OK, Intent().setData(uri)) }
            check(handled) { "The picker's result was not recognised" }
            check(target.readText() == markdown) { "Saved file does not hold the Markdown (truncate failed?)" }
            check(!staged.exists()) { "Staged copy left in the cache after saving" }
            check(synchronized(messages) { messages.lastOrNull() } == "Transcripción guardada.") { "No confirmation: $messages" }
            passed += "Descargar .md: the picked document receives exactly the Markdown, the staged copy is removed"
        } finally {
            target.delete()
        }
    }

    private fun cancelledDownloadLeavesNothingStaged(activity: Activity, actions: TranscriptMarkdownActions) {
        val name = "2026-12-04 QA cancelar.md"
        intercept(Intent.ACTION_CREATE_DOCUMENT) { actions.download("# cancelar\n", name) }
        runOnMainSync { actions.result(requestCode(), Activity.RESULT_CANCELED, null) }
        check(!File(activity.cacheDir, "transcript-exports/$name").exists()) { "A cancelled download left its copy in the cache" }
        // The long share above leaves a staged stream for the receiving app; the next
        // stage() sweeps it. Confirm nothing but at most the latest name remains.
        val left = File(activity.cacheDir, "transcript-exports").listFiles().orEmpty().map { it.name }
        check(left.size <= 1) { "Cache holds several staged transcripts: $left" }
        passed += "Descargar .md cancelled: staged copy deleted, older staged transcripts swept"
    }

    /** Opens the chooser without showing it and returns the intent it would share. */
    private fun share(actions: TranscriptMarkdownActions, markdown: String, name: String, subject: String): Intent {
        val chooser = intercept(Intent.ACTION_CHOOSER) { actions.share(markdown, name, subject) }
        check(chooser.getCharSequenceExtra(Intent.EXTRA_TITLE) == "Compartir transcripción") { "Chooser title ${chooser.getCharSequenceExtra(Intent.EXTRA_TITLE)}" }
        @Suppress("DEPRECATION")
        val inner = chooser.getParcelableExtra<Intent>(Intent.EXTRA_INTENT) ?: error("Chooser wraps no intent")
        check(inner.action == Intent.ACTION_SEND && inner.type == "text/markdown") { "Shared ${inner.action} ${inner.type}" }
        check(inner.getStringExtra(Intent.EXTRA_SUBJECT) == subject) { "Subject ${inner.getStringExtra(Intent.EXTRA_SUBJECT)}" }
        return inner
    }

    /**
     * Runs [action] on the main thread and returns the intent it started, which never opens.
     * The no-argument monitor is the one Android asks through [ActivityMonitor.onStartActivity],
     * so it can match on the action alone and answer instead of the system screen.
     */
    private fun intercept(intentAction: String, action: () -> Unit): Intent {
        var started: Intent? = null
        val monitor = object : ActivityMonitor() {
            override fun onStartActivity(intent: Intent): ActivityResult? {
                if (intent.action != intentAction) return null
                started = intent
                return ActivityResult(Activity.RESULT_CANCELED, null)
            }
        }
        addMonitor(monitor)
        try {
            runOnMainSync(action)
            waitForIdleSync()
        } finally {
            removeMonitor(monitor)
        }
        return started ?: error("$intentAction was never started")
    }

    /** The download's request code, read rather than copied so the test follows the class. */
    private fun requestCode(): Int = TranscriptMarkdownActions::class.java.getDeclaredField("REQUEST")
        .apply { isAccessible = true }.getInt(null)
}
