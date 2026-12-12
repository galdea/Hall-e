package app.halle.companion

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.os.Bundle
import java.util.Locale
import java.util.concurrent.Executor

/** Choices follow the signed-in service's most recently advertised capabilities. */
internal fun AccountFeatures.transcriptionProviders(includePrivateAudio: Boolean): List<String> = buildList {
    if (audioStorage) {
        fun permitted(id: String) = recordingProviders?.contains(id) ?: true
        if (permitted("elevenlabs")) add("elevenlabs")
        if (permitted("deepgram")) add("deepgram")
        if (permitted("speechmatics:eu1")) add("speechmatics")
        if (includePrivateAudio) add(PRIVATE_AUDIO)
    }
    if (transcriptArchive) add(ON_DEVICE_TRANSCRIPTION)
}

internal fun AccountFeatures.meetingProvider(chosen: String?, answered: Boolean): String? {
    val options = transcriptionProviders(false)
    if (answered) return chosen?.takeIf { it in options }
    // A processor being available does not authorize a new account to use it.
    if (recordingProviders == null && DEFAULT_CLOUD_TRANSCRIPTION_PROVIDER in options)
        return DEFAULT_CLOUD_TRANSCRIPTION_PROVIDER
    return ON_DEVICE_TRANSCRIPTION.takeIf { it in options }
}

internal fun speechLanguageName(locale: Locale): String = when (locale.language) {
    "es" -> "español"
    "en" -> "inglés"
    else -> locale.getDisplayLanguage(Locale.forLanguageTag("es"))
}

internal fun localTranscriptConsent(automatic: Boolean, account: AccountSession, locale: Locale): String {
    val which = if (automatic) "las próximas grabaciones de esta cuenta" else "esta grabación"
    val who = account.email ?: "tu cuenta de Imba-Context"
    return "El teléfono transcribirá $which en ${speechLanguageName(locale)}; el reconocimiento local usa un idioma a la vez. Puedes cambiarlo en Ajustes avanzados. Mantén Imba-Context abierto durante la transcripción. Para el primer uso puede necesitar una descarga del modelo de voz. " +
        "El reconocimiento usa el audio en este dispositivo y sincroniza el texto con $who. " +
        "Confirma que las personas grabadas autorizan la transcripción y su sincronización."
}

/** The document picker receives only a file name. Large private text never crosses a Binder intent. */
internal class PhoneTranscriptExport(
    private val activity: Activity,
    private val sessions: AccountSessions,
    private val executor: Executor,
    private val message: (String) -> Unit,
) {
    private var recording: String? = null
    private var owner: String? = null
    private var stamp: String? = null

    fun restore(state: Bundle?) {
        recording = state?.getString("exportTextRecording")
        owner = state?.getString("exportTextOwner")
        stamp = state?.getString("exportTextStamp")
    }

    fun save(state: Bundle) {
        state.putString("exportTextRecording", recording)
        state.putString("exportTextOwner", owner)
        state.putString("exportTextStamp", stamp)
    }

    fun choose(cal: AccountCalendar, id: String) {
        if (sessions.current() != cal.session) return
        val generation = sessions.activeStamp() ?: return
        recording = id
        owner = cal.session.scope
        stamp = generation
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
            .setType("text/plain").putExtra(Intent.EXTRA_TITLE, "transcripcion.txt")
        try { activity.startActivityForResult(intent, REQUEST) }
        catch (_: android.content.ActivityNotFoundException) { message("Android no pudo abrir el selector de archivos.") }
    }

    fun result(code: Int, result: Int, data: Intent?): Boolean {
        if (code != REQUEST) return false
        val id = recording
        val expected = owner
        val generation = stamp
        recording = null; owner = null; stamp = null
        val uri = data?.data
        val session = sessions.current()
        if (id == null || result != Activity.RESULT_OK || uri?.scheme != "content" || session == null ||
            generation == null || sessions.activeStamp() != generation || session.scope != expected) return true
        executor.execute {
            val saved = runCatching {
                val text = AccountCalendar(activity, session).phoneTranscripts.localText(id) ?: error("missing")
                check(sessions.activeStamp() == generation && sessions.current() == session)
                requireNotNull(activity.contentResolver.openOutputStream(uri, "wt")).bufferedWriter(Charsets.UTF_8).use { it.write(text) }
            }.isSuccess
            activity.runOnUiThread {
                if (!activity.isFinishing && !activity.isDestroyed && sessions.activeStamp() == generation)
                    message(if (saved) "Transcripción exportada." else "No se pudo guardar el archivo. El texto sigue en el teléfono.")
            }
        }
        return true
    }

    private companion object { const val REQUEST = 28941 }
}
