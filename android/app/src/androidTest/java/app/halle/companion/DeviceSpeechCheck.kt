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
    private val fixtureHashes = mapOf(
        "S12" to "9ab311d2e99747ce437771ee40bb3681d173de198d230fa511423397e5d11f75",
        "S13" to "80a50aad53eb63f1236600250e41013aaba548967c4a0e56cdb951f19db0dce1",
        "S14" to "6fccdf3137f0aad6c1988baf2e1d91257afc04e60262e91f7e813eeb8e4b6339",
        "S15" to "0567dbb9e7df7c939f947a944cd1f888d5428c83088161b9cb2f338a7a2f53a9",
        "S16" to "f976e0d3f9cd206dda8add37adb5fcae8fb313897b8636db471e0988e56ff5a0",
        "S17" to "7cd4a7597fa50807380197a9c16b4441c382eef79e9d4ee45b00edb632a808fc",
        "S18" to "ce7080e83a043373d4173d55bca5409e550ea6a19c4e1f45d9a57f2493c583b6",
        "S19A" to "defae7b2ce84e3599dfc594848dc252061c7c81449f9df15deb1a9f2924fa2b2",
        "S19B" to "fd23afbade9febf879c2124adbd18b1bd457e17a9159e46da05c3114b17262f4"
    )

    fun runFixture(instrumentation: Instrumentation, id: String): String {
        check(BuildConfig.STAGING && BuildConfig.DEBUG)
        val expected = requireNotNull(fixtureHashes[id]) { "Unknown pinned fixture" }
        val context = instrumentation.targetContext
        val file = File(context.cacheDir, "qa-speech-$id.m4a")
        val actual = MessageDigest.getInstance("SHA-256").digest(file.readBytes()).joinToString("") { "%02x".format(it) }
        check(actual == expected) { "Fixture checksum mismatch" }
        val probe = SpeechRecognition.getClient(speechRecognizerOptions {
            locale = phoneSpeechModelLocale(Locale.forLanguageTag("es-CL"))
            preferredMode = SpeechRecognizerOptions.Mode.MODE_BASIC
        })
        val status = try { runBlocking { probe.checkStatus() } } finally { probe.close() }
        check(status == FeatureStatus.AVAILABLE) { "Model is not already available; no download was attempted" }
        val intent = Intent(context, CalendarClashTestActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val activity = instrumentation.startActivitySync(intent)
        return try {
            val text = recognizePhoneAudio(context, file, Locale.forLanguageTag("es-CL"), checkpointStore = null)
            "SPEECH_RESULT:$id:" + android.util.Base64.encodeToString(text.toByteArray(Charsets.UTF_8), android.util.Base64.NO_WRAP)
        } finally { instrumentation.runOnMainSync { activity.finish() } }
    }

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
