package app.halle.companion

import android.content.Context
import com.google.mlkit.genai.common.DownloadStatus
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.common.GenAiException
import com.google.mlkit.genai.common.audio.AudioSource
import com.google.mlkit.genai.speechrecognition.SpeechRecognition
import com.google.mlkit.genai.speechrecognition.SpeechRecognizer
import com.google.mlkit.genai.speechrecognition.SpeechRecognizerOptions
import com.google.mlkit.genai.speechrecognition.SpeechRecognizerResponse
import com.google.mlkit.genai.speechrecognition.speechRecognizerOptions
import com.google.mlkit.genai.speechrecognition.speechRecognizerRequest
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import java.io.Closeable
import java.io.File
import java.io.IOException
import java.util.Locale

internal enum class PhoneRecognitionFailure(val explanation: String) {
    UNSUPPORTED_LANGUAGE("Elige español o inglés para transcribir la grabación."),
    MODEL_UNAVAILABLE("Este teléfono aún no ofrece reconocimiento local en ese idioma. Actualiza los servicios de voz de Google y vuelve a intentarlo."),
    MODEL_DOWNLOAD("El paquete de idioma aún no está listo. Conéctate a internet y vuelve a intentarlo."),
    STORAGE("Libera espacio en el teléfono para descargar el paquete de idioma y vuelve a intentarlo."),
    UPDATE_REQUIRED("Actualiza Android y los servicios de Google desde Play Store. Después, vuelve a intentarlo."),
    BUSY("El reconocimiento local está ocupado o alcanzó el límite de uso del teléfono. Vuelve a intentarlo más tarde."),
    FOREGROUND_REQUIRED("Abre Hall-e y vuelve a intentar la transcripción con la app en pantalla."),
    AUDIO_UNREADABLE("No se pudo leer la grabación. Comprueba que se puede reproducir en este teléfono."),
    TOO_LARGE("El reconocedor no pudo procesar esta grabación completa por su tamaño. Conservas el audio original."),
    NO_SPEECH("El reconocedor terminó sin encontrar voz. Comprueba el audio y el idioma elegido."),
    INCOMPLETE("La transcripción local no terminó. Conservas la grabación y puedes volver a intentarlo.")
}

internal class PhoneRecognitionException(val reason: PhoneRecognitionFailure) : IOException(reason.explanation)

/** Only call from an interruptible worker after the user has opted in to local transcription. */
internal fun recognizePhoneAudio(
    context: Context, audio: File, locale: Locale, previewOnly: Boolean = false, onProgress: (Int?) -> Unit = {}
): String {
    check(Thread.currentThread() !== context.mainLooper.thread) { "Transcription must run on a background thread" }
    return runBlocking { recognizePhoneFile(audio, locale, onProgress, previewOnly, ::MlKitFileSpeech) }
}

internal interface FileSpeech : Closeable {
    suspend fun status(): Int
    fun download(): Flow<DownloadStatus>
    fun recognize(file: File): Flow<SpeechRecognizerResponse>
}

private class MlKitFileSpeech(locale: Locale) : FileSpeech {
    private val client: SpeechRecognizer = SpeechRecognition.getClient(speechRecognizerOptions {
        this.locale = locale
        preferredMode = SpeechRecognizerOptions.Mode.MODE_BASIC
    })

    override suspend fun status() = client.checkStatus()
    override fun download() = client.download()

    override fun recognize(file: File) = flow {
        AudioSource.fromFile(file).use { input ->
            emitAll(client.startRecognition(speechRecognizerRequest { audioSource = input }))
        }
    }

    override fun close() = client.close()
}

private fun logSpeechWarn(msg: String) {
    runCatching { android.util.Log.w("HallESync", msg) }
}

internal suspend fun recognizePhoneFile(
    audio: File, locale: Locale, onProgress: (Int?) -> Unit, previewOnly: Boolean = false, open: (Locale) -> FileSpeech
): String {
    if (!audio.isFile || !audio.canRead() || audio.length() == 0L) throw PhoneRecognitionException(PhoneRecognitionFailure.AUDIO_UNREADABLE)
    // These are the two supported Basic language packs used by Hall-e.
    val modelLocale = when (locale.language) {
        "en" -> Locale.US
        "es" -> Locale.forLanguageTag("es-ES")
        else -> throw PhoneRecognitionException(PhoneRecognitionFailure.UNSUPPORTED_LANGUAGE)
    }
    try {
        return open(modelLocale).use { engine ->
            onProgress(null)
            withTimeoutOrNull(10 * 60_000L) { preparePhoneSpeech(engine, onProgress) }
                ?: throw PhoneRecognitionException(PhoneRecognitionFailure.MODEL_DOWNLOAD)
            onProgress(null)
            // Allow multi-hour meetings. A timeout never publishes the recognized prefix.
            withTimeoutOrNull(6 * 60 * 60_000L) {
                val responses = engine.recognize(audio)
                if (previewOnly) previewPhoneSpeech(responses, onProgress) else completePhoneSpeech(responses, onProgress)
            }
                ?: throw PhoneRecognitionException(PhoneRecognitionFailure.INCOMPLETE)
        }
    } catch (error: CancellationException) {
        throw error
    } catch (error: PhoneRecognitionException) {
        throw error
    } catch (error: GenAiException) {
        logSpeechWarn("recognizePhoneFile GenAiException code=${error.errorCode} aiCoreCode=${error.aiCoreErrorCode} type=${error.aiCoreErrorType} msg=${error.message}")
        throw error.asRecognitionFailure()
    } catch (error: IOException) {
        logSpeechWarn("recognizePhoneFile IOException: ${error.message}")
        throw PhoneRecognitionException(PhoneRecognitionFailure.AUDIO_UNREADABLE)
    } catch (error: IllegalArgumentException) {
        logSpeechWarn("recognizePhoneFile IllegalArgumentException: ${error.message}")
        throw PhoneRecognitionException(PhoneRecognitionFailure.AUDIO_UNREADABLE)
    } catch (error: SecurityException) {
        logSpeechWarn("recognizePhoneFile SecurityException: ${error.message}")
        throw PhoneRecognitionException(PhoneRecognitionFailure.MODEL_UNAVAILABLE)
    } catch (error: RuntimeException) {
        logSpeechWarn("recognizePhoneFile RuntimeException(${error::class.java.simpleName}): ${error.message}")
        throw PhoneRecognitionException(PhoneRecognitionFailure.INCOMPLETE)
    }
}

private suspend fun preparePhoneSpeech(engine: FileSpeech, onProgress: (Int?) -> Unit) {
    when (engine.status()) {
        FeatureStatus.AVAILABLE -> return
        FeatureStatus.DOWNLOADABLE, FeatureStatus.DOWNLOADING -> Unit
        else -> throw PhoneRecognitionException(PhoneRecognitionFailure.MODEL_UNAVAILABLE)
    }
    var total = 0L
    var completed = false
    engine.download().collect { event ->
        when (event) {
            is DownloadStatus.DownloadStarted -> total = event.bytesToDownload
            is DownloadStatus.DownloadProgress -> if (total > 0) {
                onProgress((100.0 * event.totalBytesDownloaded / total).toInt().coerceIn(0, 100))
            }
            is DownloadStatus.DownloadFailed -> throw event.e.asRecognitionFailure(PhoneRecognitionFailure.MODEL_DOWNLOAD)
            DownloadStatus.DownloadCompleted -> completed = true
        }
    }
    if (!completed || engine.status() != FeatureStatus.AVAILABLE) throw PhoneRecognitionException(PhoneRecognitionFailure.MODEL_DOWNLOAD)
}

/** A preview ends after a few final utterances. Its caller only displays the excerpt in memory. */
private suspend fun previewPhoneSpeech(responses: Flow<SpeechRecognizerResponse>, onProgress: (Int?) -> Unit): String {
    val text = StringBuilder()
    var utterances = 0
    val end = responses.firstOrNull { response ->
        when (response) {
            is SpeechRecognizerResponse.ErrorResponse -> throw response.e.asRecognitionFailure()
            SpeechRecognizerResponse.CompletedResponse -> true
            is SpeechRecognizerResponse.FinalTextResponse -> {
                onProgress(null)
                val part = response.text.trim()
                if (part.isNotEmpty()) {
                    if (text.isNotEmpty()) text.append(' ')
                    text.append(part.take(800 - text.length))
                    utterances++
                }
                text.length >= 800 || utterances >= 5
            }
            else -> false
        }
    }
    if (end == null) throw PhoneRecognitionException(PhoneRecognitionFailure.INCOMPLETE)
    if (text.isEmpty()) throw PhoneRecognitionException(PhoneRecognitionFailure.NO_SPEECH)
    return text.toString()
}

private suspend fun completePhoneSpeech(responses: Flow<SpeechRecognizerResponse>, onProgress: (Int?) -> Unit): String {
    var completed = false
    var byteCount = 0
    val text = StringBuilder()
    responses.collect { response ->
        when (response) {
            is SpeechRecognizerResponse.ErrorResponse -> throw response.e.asRecognitionFailure()
            SpeechRecognizerResponse.CompletedResponse -> completed = true
            is SpeechRecognizerResponse.FinalTextResponse -> {
                if (completed) throw PhoneRecognitionException(PhoneRecognitionFailure.INCOMPLETE)
                onProgress(null)
                val part = response.text.trim()
                if (part.isNotEmpty()) {
                    val separator = if (text.isEmpty()) 0 else 1
                    val partBytes = part.toByteArray(Charsets.UTF_8).size
                    if (partBytes > 8 * 1024 * 1024 - byteCount - separator) throw PhoneRecognitionException(PhoneRecognitionFailure.TOO_LARGE)
                    if (separator == 1) text.append('\n')
                    text.append(part)
                    byteCount += partBytes + separator
                }
            }
            else -> Unit // A provisional hypothesis is never publishable.
        }
    }
    if (!completed) {
        logSpeechWarn("completePhoneSpeech ended without CompletedResponse (chars=${text.length})")
        throw PhoneRecognitionException(PhoneRecognitionFailure.INCOMPLETE)
    }
    if (text.isEmpty()) throw PhoneRecognitionException(PhoneRecognitionFailure.NO_SPEECH)
    return text.toString()
}

private fun GenAiException.asRecognitionFailure(default: PhoneRecognitionFailure = PhoneRecognitionFailure.INCOMPLETE) =
    PhoneRecognitionException(when (errorCode) {
        GenAiException.ErrorCode.BUSY, GenAiException.ErrorCode.PER_APP_BATTERY_USE_QUOTA_EXCEEDED -> PhoneRecognitionFailure.BUSY
        GenAiException.ErrorCode.BACKGROUND_USE_BLOCKED, GenAiException.ErrorCode.CANCELLED -> PhoneRecognitionFailure.FOREGROUND_REQUIRED
        GenAiException.ErrorCode.NOT_ENOUGH_DISK_SPACE -> PhoneRecognitionFailure.STORAGE
        GenAiException.ErrorCode.NEEDS_SYSTEM_UPDATE, GenAiException.ErrorCode.AICORE_INCOMPATIBLE -> PhoneRecognitionFailure.UPDATE_REQUIRED
        GenAiException.ErrorCode.NOT_AVAILABLE, GenAiException.ErrorCode.NOT_SUPPORTED -> PhoneRecognitionFailure.MODEL_UNAVAILABLE
        GenAiException.ErrorCode.REQUEST_TOO_LARGE, GenAiException.ErrorCode.AUDIO_BUFFER_OVERFLOW -> PhoneRecognitionFailure.TOO_LARGE
        GenAiException.ErrorCode.REQUEST_TOO_SMALL -> PhoneRecognitionFailure.AUDIO_UNREADABLE
        else -> default
    })
