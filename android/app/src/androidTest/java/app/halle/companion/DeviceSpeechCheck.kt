package app.halle.companion

import android.app.Instrumentation
import android.content.Intent
import android.content.Context
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.speechrecognition.SpeechRecognition
import com.google.mlkit.genai.speechrecognition.SpeechRecognizerOptions
import com.google.mlkit.genai.speechrecognition.speechRecognizerOptions
import kotlinx.coroutines.runBlocking
import java.io.File
import java.security.MessageDigest
import java.util.Locale

/** Checks the production recognizer with the pinned synthetic S12 clip copied to staging app cache. */
internal object DeviceSpeechCheck {
    fun run(instrumentation: Instrumentation): String {
        val context = instrumentation.targetContext
        val intent = Intent(context, CalendarClashTestActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val activity = instrumentation.startActivitySync(intent)
        return try { recognize(context) } finally { instrumentation.runOnMainSync { activity.finish() } }
    }

    private fun recognize(context: Context): String {
        check(BuildConfig.STAGING && BuildConfig.DEBUG)
        val file = File(context.cacheDir, "qa-s12.m4a")
        val sha = MessageDigest.getInstance("SHA-256").digest(file.readBytes()).joinToString("") { "%02x".format(it) }
        check(sha == "9ab311d2e99747ce437771ee40bb3681d173de198d230fa511423397e5d11f75")
        val language = Locale.forLanguageTag("es-CL")
        val model = phoneSpeechModelLocale(language)
        val recognizer = SpeechRecognition.getClient(speechRecognizerOptions {
            locale = model
            preferredMode = SpeechRecognizerOptions.Mode.MODE_BASIC
        })
        val status = try { runBlocking { recognizer.checkStatus() } } finally { recognizer.close() }
        if (status != FeatureStatus.AVAILABLE) {
            return "DEVICE ASR UNAVAILABLE: Spanish model ${model.toLanguageTag()} status " + when (status) {
                FeatureStatus.DOWNLOADABLE -> "downloadable"
                FeatureStatus.DOWNLOADING -> "downloading"
                else -> "unsupported or unavailable"
            }
        }
        val text = recognizePhoneAudio(context, file, language, checkpointStore = null)
        val words = text.trim().split(Regex("\\s+"))
        check(words.size >= 4) { "Insufficient speech recognized" }
        val landmarks = listOf("dani", "reporte", "permiso").count { text.contains(it, ignoreCase = true) }
        return "PASS local production recognizer ${model.toLanguageTag()}, pinned synthetic S12, ${words.size} words returned, $landmarks/3 expected terms"
    }
}
