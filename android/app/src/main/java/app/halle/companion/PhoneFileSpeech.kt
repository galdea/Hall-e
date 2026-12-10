package app.halle.companion

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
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
import org.json.JSONArray
import org.json.JSONObject
import java.io.Closeable
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID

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

internal const val MAX_MLKIT_AUDIO_FILE_BYTES = 40L * 1024 * 1024
internal const val MAX_MLKIT_AUDIO_DURATION_US = 9L * 60 * 1_000_000
private const val CHUNK_MAX_BYTES = 32L * 1024 * 1024
private const val CHUNK_MAX_DURATION_US = 8L * 60 * 1_000_000

/** Only call from an interruptible worker after the user has opted in to local transcription. */
internal fun recognizePhoneAudio(
    context: Context,
    audio: File,
    locale: Locale,
    previewOnly: Boolean = false,
    checkpointStore: ChunkCheckpointStore? = FileChunkCheckpointStore(File(context.noBackupFilesDir, "speech-checkpoints")),
    checkpointKey: String = audio.absolutePath,
    onProgress: (Int?) -> Unit = {}
): String {
    check(Thread.currentThread() !== context.mainLooper.thread) { "Transcription must run on a background thread" }
    return runBlocking {
        recognizePhoneFileChunked(
            audio = audio,
            locale = locale,
            onProgress = onProgress,
            previewOnly = previewOnly,
            checkpointStore = checkpointStore,
            checkpointKey = checkpointKey,
            split = { splitAudioForRecognition(it, context.cacheDir) },
            open = ::MlKitFileSpeech
        )
    }
}

internal data class ChunkCheckpointEntry(val index: Int, val text: String)

internal data class ChunkTranscriptionCheckpoint(
    val fingerprint: String,
    val chunkCount: Int,
    val nextChunkIndex: Int,
    val entries: List<ChunkCheckpointEntry>
) {
    fun json(): JSONObject = JSONObject()
        .put("fingerprint", fingerprint)
        .put("chunkCount", chunkCount)
        .put("nextChunkIndex", nextChunkIndex)
        .put("entries", JSONArray().apply {
            for (entry in entries) {
                put(JSONObject().put("index", entry.index).put("text", entry.text))
            }
        })

    companion object {
        fun fromJson(json: JSONObject): ChunkTranscriptionCheckpoint? = runCatching {
            val fingerprint = json.getString("fingerprint")
            val chunkCount = json.getInt("chunkCount")
            val nextChunkIndex = json.getInt("nextChunkIndex")
            val array = json.optJSONArray("entries") ?: JSONArray()
            val entries = (0 until array.length()).mapNotNull { i ->
                val obj = array.optJSONObject(i) ?: return@mapNotNull null
                val index = obj.getInt("index")
                val text = obj.getString("text").trim()
                if (text.isEmpty()) null else ChunkCheckpointEntry(index, text)
            }
            if (fingerprint.isEmpty() || chunkCount <= 0 || nextChunkIndex !in 0..chunkCount) null
            else ChunkTranscriptionCheckpoint(fingerprint, chunkCount, nextChunkIndex, entries)
        }.getOrNull()
    }
}

internal interface ChunkCheckpointStore {
    fun load(key: String): ChunkTranscriptionCheckpoint?
    fun save(key: String, checkpoint: ChunkTranscriptionCheckpoint)
    fun clear(key: String)
    fun clearAll() {}
}

internal class FileChunkCheckpointStore(private val directory: File) : ChunkCheckpointStore {
    private fun fileFor(key: String): File {
        val safeName = if (key.matches(Regex("[A-Za-z0-9_-]{1,128}"))) key
        else MessageDigest.getInstance("SHA-256").digest(key.toByteArray(Charsets.UTF_8)).hex()
        return File(directory, "$safeName.json")
    }

    override fun load(key: String): ChunkTranscriptionCheckpoint? = synchronized(lock) {
        val file = fileFor(key)
        if (!file.isFile) return@synchronized null
        runCatching { ChunkTranscriptionCheckpoint.fromJson(JSONObject(file.readText(Charsets.UTF_8))) }.getOrNull()
    }

    override fun save(key: String, checkpoint: ChunkTranscriptionCheckpoint) {
        synchronized(lock) {
            if (!directory.isDirectory && !directory.mkdirs()) return@synchronized
            val target = fileFor(key)
            val partial = File(directory, "${target.name}.partial")
            runCatching {
                partial.writeText(checkpoint.json().toString(), Charsets.UTF_8)
                if (!partial.renameTo(target)) {
                    target.delete()
                    if (!partial.renameTo(target)) partial.delete()
                }
            }.onFailure { partial.delete() }
        }
    }

    override fun clear(key: String) {
        synchronized(lock) {
            val target = fileFor(key)
            File(directory, "${target.name}.partial").delete()
            target.delete()
        }
    }

    override fun clearAll() {
        synchronized(lock) {
            if (directory.exists()) directory.deleteRecursively()
        }
    }

    private companion object { val lock = Any() }
}

internal fun audioFileFingerprint(file: File, locale: Locale): String {
    val digest = MessageDigest.getInstance("SHA-256")
    val buf = ByteArray(64 * 1024)
    file.inputStream().buffered().use { input ->
        while (true) {
            val n = input.read(buf)
            if (n < 0) break
            digest.update(buf, 0, n)
        }
    }
    return "${digest.digest().hex()}:${file.length()}:${locale.language.lowercase(Locale.ROOT)}"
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

private fun logSpeechInfo(msg: String) {
    runCatching { android.util.Log.i("HallESync", msg) }
}

internal fun splitAudioForRecognition(
    source: File,
    cacheDir: File,
    maxChunkBytes: Long = CHUNK_MAX_BYTES,
    maxChunkDurationUs: Long = CHUNK_MAX_DURATION_US
): List<File> {
    if (!source.isFile || !source.canRead() || source.length() == 0L) {
        throw PhoneRecognitionException(PhoneRecognitionFailure.AUDIO_UNREADABLE)
    }
    if (!cacheDir.exists()) cacheDir.mkdirs()
    val chunks = mutableListOf<File>()
    val batchId = UUID.randomUUID().toString()
    val extractor = MediaExtractor()
    var muxer: MediaMuxer? = null
    var muxerStarted = false
    try {
        extractor.setDataSource(source.absolutePath)
        val trackIndex = (0 until extractor.trackCount).firstOrNull { i ->
            extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
        } ?: throw PhoneRecognitionException(PhoneRecognitionFailure.AUDIO_UNREADABLE)
        val format = extractor.getTrackFormat(trackIndex)
        extractor.selectTrack(trackIndex)

        val buffer = ByteBuffer.allocate(256 * 1024)
        val info = MediaCodec.BufferInfo()
        var muxerTrack = -1
        var chunkBytes = 0L
        var chunkStartUs = 0L
        var hasSampleInChunk = false

        fun openNextChunk(startUs: Long) {
            if (muxer != null) {
                if (muxerStarted) muxer?.stop()
                muxer?.release()
                muxer = null
                muxerStarted = false
            }
            val file = File(cacheDir, "halle-speech-chunk-$batchId-${chunks.size}.m4a")
            chunks.add(file)
            val nextMuxer = MediaMuxer(file.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            muxerTrack = nextMuxer.addTrack(format)
            nextMuxer.start()
            muxer = nextMuxer
            muxerStarted = true
            chunkStartUs = startUs
            chunkBytes = 0L
            hasSampleInChunk = false
        }

        while (true) {
            buffer.clear()
            val size = extractor.readSampleData(buffer, 0)
            if (size < 0) break
            val sampleTime = extractor.sampleTime.coerceAtLeast(0L)
            if (muxer == null) {
                openNextChunk(sampleTime)
            } else if (hasSampleInChunk &&
                (chunkBytes >= maxChunkBytes || (sampleTime - chunkStartUs) >= maxChunkDurationUs)
            ) {
                openNextChunk(sampleTime)
            }
            info.offset = 0
            info.size = size
            info.presentationTimeUs = (sampleTime - chunkStartUs).coerceAtLeast(0L)
            info.flags = extractor.sampleFlags
            muxer!!.writeSampleData(muxerTrack, buffer, info)
            chunkBytes += size
            hasSampleInChunk = true
            extractor.advance()
        }
        if (chunks.isEmpty() || !hasSampleInChunk) {
            throw PhoneRecognitionException(PhoneRecognitionFailure.AUDIO_UNREADABLE)
        }
        if (muxer != null) {
            if (muxerStarted) muxer?.stop()
            muxer?.release()
            muxer = null
            muxerStarted = false
        }
        logSpeechInfo("splitAudioForRecognition: split ${source.length()} bytes into ${chunks.size} chunks")
        return chunks
    } catch (error: Throwable) {
        runCatching { if (muxerStarted) muxer?.stop() }
        runCatching { muxer?.release() }
        chunks.forEach { runCatching { it.delete() } }
        if (error is PhoneRecognitionException) throw error
        logSpeechWarn("splitAudioForRecognition failed(${error::class.java.simpleName}): ${error.message}")
        throw PhoneRecognitionException(PhoneRecognitionFailure.AUDIO_UNREADABLE)
    } finally {
        runCatching { extractor.release() }
    }
}

private fun audioDurationUs(file: File): Long {
    val retriever = MediaMetadataRetriever()
    return try {
        retriever.setDataSource(file.absolutePath)
        val ms = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
        ms * 1000L
    } catch (_: Throwable) {
        0L
    } finally {
        runCatching { retriever.release() }
    }
}

internal suspend fun recognizePhoneFileChunked(
    audio: File,
    locale: Locale,
    onProgress: (Int?) -> Unit,
    previewOnly: Boolean = false,
    maxSingleFileBytes: Long = MAX_MLKIT_AUDIO_FILE_BYTES,
    maxSingleDurationUs: Long = MAX_MLKIT_AUDIO_DURATION_US,
    checkpointStore: ChunkCheckpointStore? = null,
    checkpointKey: String = audio.absolutePath,
    durationUs: (File) -> Long = ::audioDurationUs,
    split: (File) -> List<File>,
    open: (Locale) -> FileSpeech
): String {
    if (!audio.isFile || !audio.canRead() || audio.length() == 0L) {
        throw PhoneRecognitionException(PhoneRecognitionFailure.AUDIO_UNREADABLE)
    }
    if (previewOnly || (audio.length() <= maxSingleFileBytes && durationUs(audio) <= maxSingleDurationUs)) {
        return recognizePhoneFile(audio, locale, onProgress, previewOnly, open).also {
            if (!previewOnly) checkpointStore?.clear(checkpointKey)
        }
    }
    val fingerprint = if (checkpointStore != null) audioFileFingerprint(audio, locale) else ""
    val chunks = split(audio)
    try {
        val saved = checkpointStore?.load(checkpointKey)?.takeIf {
            it.fingerprint == fingerprint &&
                it.chunkCount == chunks.size &&
                it.entries.all { entry -> entry.index in 0 until it.nextChunkIndex }
        }
        if (checkpointStore != null && saved == null) {
            checkpointStore.clear(checkpointKey)
        }
        val entries = saved?.entries
            ?.distinctBy { it.index }
            ?.sortedBy { it.index }
            ?.toMutableList()
            ?: mutableListOf()
        val parts = entries.map { it.text }.toMutableList()
        var totalBytes = 0
        for ((i, text) in parts.withIndex()) {
            val sep = if (i == 0) 0 else 1
            val bytes = text.toByteArray(Charsets.UTF_8).size
            if (bytes > MAX_TRANSCRIPT_BYTES - totalBytes - sep) {
                checkpointStore?.clear(checkpointKey)
                throw PhoneRecognitionException(PhoneRecognitionFailure.TOO_LARGE)
            }
            totalBytes += bytes + sep
        }
        val startIdx = saved?.nextChunkIndex ?: 0
        for (idx in startIdx until chunks.size) {
            val chunk = chunks[idx]
            logSpeechInfo("recognizePhoneFileChunked: chunk ${idx + 1}/${chunks.size} (${chunk.length()} bytes)")
            val part = try {
                recognizePhoneFile(chunk, locale, onProgress, previewOnly = false, open = open)
            } catch (error: PhoneRecognitionException) {
                if (error.reason == PhoneRecognitionFailure.NO_SPEECH) {
                    logSpeechInfo("recognizePhoneFileChunked: chunk ${idx + 1}/${chunks.size} no speech")
                    checkpointStore?.save(checkpointKey, ChunkTranscriptionCheckpoint(fingerprint, chunks.size, idx + 1, entries))
                    continue
                }
                if (error.reason == PhoneRecognitionFailure.AUDIO_UNREADABLE && chunks.size > 1 &&
                    (parts.isNotEmpty() || idx == chunks.lastIndex)
                ) {
                    logSpeechWarn("recognizePhoneFileChunked: skipping unreadable chunk ${idx + 1}/${chunks.size}")
                    checkpointStore?.save(checkpointKey, ChunkTranscriptionCheckpoint(fingerprint, chunks.size, idx + 1, entries))
                    continue
                }
                throw error
            }
            val trimmed = part.trim()
            logSpeechInfo("recognizePhoneFileChunked: chunk ${idx + 1}/${chunks.size} ok (${trimmed.length} chars)")
            if (trimmed.isNotEmpty()) {
                val sep = if (parts.isEmpty()) 0 else 1
                val bytes = trimmed.toByteArray(Charsets.UTF_8).size
                if (bytes > MAX_TRANSCRIPT_BYTES - totalBytes - sep) {
                    checkpointStore?.clear(checkpointKey)
                    throw PhoneRecognitionException(PhoneRecognitionFailure.TOO_LARGE)
                }
                entries.add(ChunkCheckpointEntry(idx, trimmed))
                parts.add(trimmed)
                totalBytes += bytes + sep
            }
            checkpointStore?.save(checkpointKey, ChunkTranscriptionCheckpoint(fingerprint, chunks.size, idx + 1, entries))
        }
        checkpointStore?.clear(checkpointKey)
        if (parts.isEmpty()) throw PhoneRecognitionException(PhoneRecognitionFailure.NO_SPEECH)
        return parts.joinToString("\n")
    } finally {
        chunks.forEach { runCatching { it.delete() } }
    }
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
            is SpeechRecognizerResponse.ErrorResponse -> {
                logSpeechWarn("previewPhoneSpeech ErrorResponse code=${response.e.errorCode} aiCoreCode=${response.e.aiCoreErrorCode} msg=${response.e.message}")
                throw response.e.asRecognitionFailure()
            }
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
            is SpeechRecognizerResponse.ErrorResponse -> {
                logSpeechWarn("completePhoneSpeech ErrorResponse code=${response.e.errorCode} aiCoreCode=${response.e.aiCoreErrorCode} msg=${response.e.message}")
                throw response.e.asRecognitionFailure()
            }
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
