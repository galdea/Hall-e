package app.halle.companion

import com.google.mlkit.genai.common.DownloadStatus
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.common.GenAiException
import com.google.mlkit.genai.speechrecognition.SpeechRecognizerResponse
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.Locale
import java.util.UUID

class PhoneFileSpeechTest {
    @get:Rule val temp = TemporaryFolder()

    private val audio by lazy { temp.newFile("local.m4a").apply { writeBytes(byteArrayOf(1, 2, 3, 4)) } }
    private val finished = SpeechRecognizerResponse.CompletedResponse
    private fun utterance(text: String) = SpeechRecognizerResponse.FinalTextResponse(text, emptyList())

    private class Fake(
        private val statuses: List<Int> = listOf(FeatureStatus.AVAILABLE),
        var results: Flow<SpeechRecognizerResponse> = flowOf(),
        val modelEvents: Flow<DownloadStatus> = flowOf()
    ) : FileSpeech {
        var statusChecks = 0
        var downloads = 0
        var audioRead: File? = null
        var closed = false
        override suspend fun status() = statuses[(statusChecks++).coerceAtMost(statuses.lastIndex)]
        override fun download(): Flow<DownloadStatus> {
            downloads++
            return modelEvents
        }
        override fun recognize(file: File): Flow<SpeechRecognizerResponse> {
            audioRead = file
            return results
        }
        override fun close() { closed = true }
    }

    private fun run(fake: Fake, locale: Locale = Locale.US, progress: (Int?) -> Unit = {}): String = runBlocking {
        recognizePhoneFile(audio, locale, progress) { fake }
    }

    @Test fun longMeetingReturnsAllFinalUtterancesInOrderOnlyAfterCompletion() {
        val original = audio.readBytes()
        val count = 2600
        val fake = Fake(results = flow {
            repeat(count) { i ->
                emit(SpeechRecognizerResponse.PartialTextResponse("provisional"))
                emit(utterance("  Frase número " + i + "  "))
            }
            emit(finished)
        })
        var chosen: Locale? = null
        val text = runBlocking {
            recognizePhoneFile(audio, Locale.forLanguageTag("es-CL"), {}) {
                chosen = it
                fake
            }
        }
        assertEquals(Locale.forLanguageTag("es-ES"), chosen)
        assertEquals((0 until count).map { "Frase número " + it }, text.lines())
        assertArrayEquals(original, audio.readBytes())
        assertSame(audio, fake.audioRead)
        assertEquals(0, fake.downloads)
        assertTrue(fake.closed)
    }

    @Test fun localPreviewStopsAfterFiveFinalUtterancesAndKeepsTheOriginal() {
        val original = audio.readBytes()
        var emitted = 0
        val fake = Fake(results = flow {
            emit(SpeechRecognizerResponse.PartialTextResponse("Provisional"))
            repeat(20) { number ->
                emitted++
                emit(utterance("Frase $number"))
            }
            emit(finished)
        })
        val result = runBlocking { recognizePhoneFile(audio, Locale.forLanguageTag("es"), {}, previewOnly = true) { fake } }
        assertEquals((0 until 5).joinToString(" ") { "Frase $it" }, result)
        assertEquals(5, emitted)
        assertArrayEquals(original, audio.readBytes())
        assertTrue(fake.closed)
    }

    @Test fun silentPreviewReportsNoSpeechAndAnUnfinishedShortPreviewIsDiscarded() {
        fun preview(vararg frames: SpeechRecognizerResponse) = runBlocking {
            recognizePhoneFile(audio, Locale.US, {}, previewOnly = true) { Fake(results = flowOf(*frames)) }
        }
        assertEquals(PhoneRecognitionFailure.NO_SPEECH,
            assertThrows(PhoneRecognitionException::class.java) { preview(finished) }.reason)
        assertEquals(PhoneRecognitionFailure.INCOMPLETE,
            assertThrows(PhoneRecognitionException::class.java) { preview(utterance("Interrumpida")) }.reason)
        assertEquals("Corta", preview(utterance("Corta"), finished))
    }

    @Test fun confirmedModelDownloadReceivesActualByteProgress() {
        val fake = Fake(
            statuses = listOf(FeatureStatus.DOWNLOADABLE, FeatureStatus.AVAILABLE),
            results = flowOf(utterance("Ready"), finished),
            modelEvents = flowOf(DownloadStatus.DownloadStarted(200), DownloadStatus.DownloadProgress(50), DownloadStatus.DownloadCompleted)
        )
        val progress = mutableListOf<Int?>()
        assertEquals("Ready", run(fake, progress = { progress.add(it) }))
        assertEquals(listOf(null, 25, null, null), progress)
        assertEquals(1, fake.downloads)
    }

    @Test fun unavailableModelNeverOpensAudio() {
        val fake = Fake(statuses = listOf(FeatureStatus.UNAVAILABLE))
        val err = assertThrows(PhoneRecognitionException::class.java) { run(fake) }
        assertEquals(PhoneRecognitionFailure.MODEL_UNAVAILABLE, err.reason)
        assertEquals(null, fake.audioRead)
        assertTrue(fake.closed)
    }

    @Test fun downloadMustCompleteAndBeAvailableBeforeAudioIsOpened() {
        for (events in listOf(flowOf<DownloadStatus>(), flowOf<DownloadStatus>(DownloadStatus.DownloadCompleted))) {
            val fake = Fake(statuses = listOf(FeatureStatus.DOWNLOADING), modelEvents = events)
            val err = assertThrows(PhoneRecognitionException::class.java) { run(fake) }
            assertEquals(PhoneRecognitionFailure.MODEL_DOWNLOAD, err.reason)
            assertEquals(null, fake.audioRead)
            assertTrue(fake.closed)
        }
    }

    @Test fun refusesIncompatibleLocaleOrEmptyRecordingBeforeStartingClient() {
        var opened = false
        fun attempt(file: File, locale: Locale) = runBlocking {
            recognizePhoneFile(file, locale, {}) { opened = true; Fake() }
        }
        val lang = assertThrows(PhoneRecognitionException::class.java) { attempt(audio, Locale.GERMAN) }
        val empty = assertThrows(PhoneRecognitionException::class.java) { attempt(temp.newFile("empty.m4a"), Locale.US) }
        assertFalse(opened)
        assertEquals(PhoneRecognitionFailure.UNSUPPORTED_LANGUAGE, lang.reason)
        assertEquals(PhoneRecognitionFailure.AUDIO_UNREADABLE, empty.reason)
    }

    @Test fun rejectsPartialMissingEofSilenceAndLateFailurePreservingInput() {
        val original = audio.readBytes()
        val busy = SpeechRecognizerResponse.ErrorResponse(GenAiException(IllegalStateException("private detail"), GenAiException.ErrorCode.BUSY))
        val invalid = listOf(
            flowOf(utterance("Early prefix")) to PhoneRecognitionFailure.INCOMPLETE,
            flowOf(SpeechRecognizerResponse.PartialTextResponse("partial"), finished) to PhoneRecognitionFailure.NO_SPEECH,
            flowOf(finished, utterance("trailing result")) to PhoneRecognitionFailure.INCOMPLETE,
            flowOf(utterance("Early prefix"), busy) to PhoneRecognitionFailure.BUSY
        )
        for ((results, reason) in invalid) {
            val fake = Fake(results = results)
            val err = assertThrows(PhoneRecognitionException::class.java) { run(fake) }
            assertEquals(reason, err.reason)
            assertFalse(err.message.orEmpty().contains("private detail"))
            assertTrue(fake.closed)
            assertArrayEquals(original, audio.readBytes())
        }
    }

    @Test fun interruptedRecognitionClosesEngineAndDiscardsPrefix() {
        val fake = Fake(results = flow {
            emit(utterance("incomplete"))
            throw CancellationException("cancelled")
        })
        assertThrows(CancellationException::class.java) { run(fake) }
        assertTrue(fake.closed)
    }

    @Test fun cancelledGenAiExceptionMapsToForegroundRequired() {
        val cancelled = SpeechRecognizerResponse.ErrorResponse(
            GenAiException("cancelled", IllegalStateException("bg"), GenAiException.ErrorCode.CANCELLED)
        )
        val fake = Fake(results = flowOf(utterance("early"), cancelled))
        val err = assertThrows(PhoneRecognitionException::class.java) { run(fake) }
        assertEquals(PhoneRecognitionFailure.FOREGROUND_REQUIRED, err.reason)
        assertTrue(fake.closed)
    }

    @Test fun largeFileSplitsIntoChunksRecognizesSequentiallySkipsSilentChunkAndDeletesTempChunks() {
        val original = audio.readBytes()
        val chunk1 = temp.newFile("chunk1.m4a").apply { writeBytes(byteArrayOf(10, 11)) }
        val chunk2 = temp.newFile("chunk2.m4a").apply { writeBytes(byteArrayOf(12, 13)) }
        val chunk3 = temp.newFile("chunk3.m4a").apply { writeBytes(byteArrayOf(14, 15)) }
        val responsesByFile = mapOf(
            chunk1.name to flowOf(utterance("Primera parte"), finished),
            chunk2.name to flowOf(finished),
            chunk3.name to flowOf(utterance("Tercera parte"), finished)
        )
        val seenFiles = mutableListOf<String>()
        val result = runBlocking {
            recognizePhoneFileChunked(
                audio = audio,
                locale = Locale.forLanguageTag("es-CL"),
                onProgress = {},
                maxSingleFileBytes = 2L,
                durationUs = { 0L },
                split = { listOf(chunk1, chunk2, chunk3) },
                open = {
                    object : FileSpeech {
                        override suspend fun status() = FeatureStatus.AVAILABLE
                        override fun download() = flowOf<DownloadStatus>()
                        override fun recognize(file: File): Flow<SpeechRecognizerResponse> {
                            seenFiles.add(file.name)
                            return responsesByFile.getValue(file.name)
                        }
                        override fun close() {}
                    }
                }
            )
        }
        assertEquals("Primera parte\nTercera parte", result)
        assertEquals(listOf("chunk1.m4a", "chunk2.m4a", "chunk3.m4a"), seenFiles)
        assertFalse(chunk1.exists())
        assertFalse(chunk2.exists())
        assertFalse(chunk3.exists())
        assertArrayEquals(original, audio.readBytes())
    }

    @Test fun largeFileWhereAllChunksAreSilentThrowsNoSpeechAndDeletesTempChunks() {
        val chunk1 = temp.newFile("silent1.m4a").apply { writeBytes(byteArrayOf(1)) }
        val chunk2 = temp.newFile("silent2.m4a").apply { writeBytes(byteArrayOf(2)) }
        val err = assertThrows(PhoneRecognitionException::class.java) {
            runBlocking {
                recognizePhoneFileChunked(
                    audio = audio,
                    locale = Locale.US,
                    onProgress = {},
                    maxSingleFileBytes = 2L,
                    durationUs = { 0L },
                    split = { listOf(chunk1, chunk2) },
                    open = {
                        object : FileSpeech {
                            override suspend fun status() = FeatureStatus.AVAILABLE
                            override fun download() = flowOf<DownloadStatus>()
                            override fun recognize(file: File) = flowOf(finished)
                            override fun close() {}
                        }
                    }
                )
            }
        }
        assertEquals(PhoneRecognitionFailure.NO_SPEECH, err.reason)
        assertFalse(chunk1.exists())
        assertFalse(chunk2.exists())
    }

    @Test fun smallFileExceedingMaxDurationTriggersChunking() {
        val chunk1 = temp.newFile("dur1.m4a").apply { writeBytes(byteArrayOf(1)) }
        val chunk2 = temp.newFile("dur2.m4a").apply { writeBytes(byteArrayOf(2)) }
        val result = runBlocking {
            recognizePhoneFileChunked(
                audio = audio,
                locale = Locale.US,
                onProgress = {},
                maxSingleFileBytes = 100L * 1024 * 1024,
                maxSingleDurationUs = 9L * 60 * 1_000_000,
                durationUs = { 16L * 60 * 1_000_000 },
                split = { listOf(chunk1, chunk2) },
                open = {
                    object : FileSpeech {
                        override suspend fun status() = FeatureStatus.AVAILABLE
                        override fun download() = flowOf<DownloadStatus>()
                        override fun recognize(file: File) = flowOf(utterance(file.name.removeSuffix(".m4a")), finished)
                        override fun close() {}
                    }
                }
            )
        }
        assertEquals("dur1\ndur2", result)
        assertFalse(chunk1.exists())
        assertFalse(chunk2.exists())
    }

    @Test fun trailingUnreadableChunkIsSkippedWhenEarlierChunksSucceeded() {
        val chunk1 = temp.newFile("ok1.m4a").apply { writeBytes(byteArrayOf(1)) }
        val chunk2 = temp.newFile("badtail.m4a").apply { writeBytes(byteArrayOf(2)) }
        val tooSmall = SpeechRecognizerResponse.ErrorResponse(
            GenAiException("too small", IllegalStateException("short"), GenAiException.ErrorCode.REQUEST_TOO_SMALL)
        )
        val result = runBlocking {
            recognizePhoneFileChunked(
                audio = audio,
                locale = Locale.US,
                onProgress = {},
                maxSingleFileBytes = 2L,
                durationUs = { 0L },
                split = { listOf(chunk1, chunk2) },
                open = {
                    object : FileSpeech {
                        override suspend fun status() = FeatureStatus.AVAILABLE
                        override fun download() = flowOf<DownloadStatus>()
                        override fun recognize(file: File) =
                            if (file.name == "ok1.m4a") flowOf(utterance("Chunk one ok"), finished)
                            else flowOf(tooSmall)
                        override fun close() {}
                    }
                }
            )
        }
        assertEquals("Chunk one ok", result)
        assertFalse(chunk1.exists())
        assertFalse(chunk2.exists())
    }

    @Test fun chunkedRecognitionSavesIncrementalCheckpointAndResumesWithoutDuplicating() {
        val checkpointDir = temp.newFolder("checkpoints")
        val store = FileChunkCheckpointStore(checkpointDir)
        val key = UUID.randomUUID().toString()
        val seenChunks = mutableListOf<Int>()
        var failOnChunkIndex = 2

        fun makeChunks(): List<File> = listOf(
            temp.newFile("c0-${seenChunks.size}.m4a").apply { writeBytes(byteArrayOf(1)) },
            temp.newFile("c1-${seenChunks.size}.m4a").apply { writeBytes(byteArrayOf(2)) },
            temp.newFile("c2-${seenChunks.size}.m4a").apply { writeBytes(byteArrayOf(3)) },
            temp.newFile("c3-${seenChunks.size}.m4a").apply { writeBytes(byteArrayOf(4)) },
        )

        val backgrounded = SpeechRecognizerResponse.ErrorResponse(
            GenAiException("bg", IllegalStateException("background"), GenAiException.ErrorCode.BACKGROUND_USE_BLOCKED)
        )

        fun runPass(): String = runBlocking {
            val chunks = makeChunks()
            recognizePhoneFileChunked(
                audio = audio,
                locale = Locale.forLanguageTag("es-CL"),
                onProgress = {},
                maxSingleFileBytes = 2L,
                durationUs = { 0L },
                checkpointStore = store,
                checkpointKey = key,
                split = { chunks },
                open = {
                    object : FileSpeech {
                        override suspend fun status() = FeatureStatus.AVAILABLE
                        override fun download() = flowOf<DownloadStatus>()
                        override fun recognize(file: File): Flow<SpeechRecognizerResponse> {
                            val idx = file.name.substringAfter("c").substringBefore("-").toInt()
                            seenChunks += idx
                            return when {
                                idx == failOnChunkIndex -> flowOf(utterance("Parcial descartado"), backgrounded)
                                idx == 1 -> flowOf(finished) // silent chunk
                                else -> flowOf(utterance("Texto chunk $idx"), finished)
                            }
                        }
                        override fun close() {}
                    }
                }
            )
        }

        val err = assertThrows(PhoneRecognitionException::class.java) { runPass() }
        assertEquals(PhoneRecognitionFailure.FOREGROUND_REQUIRED, err.reason)
        assertEquals(listOf(0, 1, 2), seenChunks)

        // Checkpoint persisted chunk 0 text and advanced past silent chunk 1 to nextChunkIndex = 2.
        val saved = requireNotNull(store.load(key))
        assertEquals(2, saved.nextChunkIndex)
        assertEquals(4, saved.chunkCount)
        assertEquals(listOf(ChunkCheckpointEntry(0, "Texto chunk 0")), saved.entries)

        // Resume: chunks 0 and 1 must NOT be reprocessed; output must not duplicate chunk 0.
        failOnChunkIndex = -1
        val completed = runPass()
        assertEquals("Texto chunk 0\nTexto chunk 2\nTexto chunk 3", completed)
        assertEquals(listOf(0, 1, 2, 2, 3), seenChunks)
        assertNull("Checkpoint must be cleared on completion", store.load(key))
    }

    @Test fun chunkedRecognitionClearsAndRestartsWhenAudioFileChanges() {
        val checkpointDir = temp.newFolder("checkpoints-change")
        val store = FileChunkCheckpointStore(checkpointDir)
        val key = UUID.randomUUID().toString()
        val seenChunks = mutableListOf<Int>()
        var failFirstChunk2 = true
        val backgrounded = SpeechRecognizerResponse.ErrorResponse(
            GenAiException("bg", IllegalStateException("background"), GenAiException.ErrorCode.BACKGROUND_USE_BLOCKED)
        )

        fun runPass(): String = runBlocking {
            val chunks = listOf(
                temp.newFile("a0-${seenChunks.size}.m4a").apply { writeBytes(byteArrayOf(1)) },
                temp.newFile("a1-${seenChunks.size}.m4a").apply { writeBytes(byteArrayOf(2)) },
            )
            recognizePhoneFileChunked(
                audio = audio,
                locale = Locale.US,
                onProgress = {},
                maxSingleFileBytes = 2L,
                durationUs = { 0L },
                checkpointStore = store,
                checkpointKey = key,
                split = { chunks },
                open = {
                    object : FileSpeech {
                        override suspend fun status() = FeatureStatus.AVAILABLE
                        override fun download() = flowOf<DownloadStatus>()
                        override fun recognize(file: File): Flow<SpeechRecognizerResponse> {
                            val idx = file.name.substringAfter("a").substringBefore("-").toInt()
                            seenChunks += idx
                            return if (idx == 1 && failFirstChunk2) flowOf(backgrounded)
                            else flowOf(utterance("Part $idx"), finished)
                        }
                        override fun close() {}
                    }
                }
            )
        }

        assertThrows(PhoneRecognitionException::class.java) { runPass() }
        assertNotNull(store.load(key))

        // Replace audio content (keeping identical byte size) -> fingerprint changes -> starts from chunk 0.
        audio.writeBytes(byteArrayOf(9, 8, 7, 6))
        failFirstChunk2 = false
        val result = runPass()
        assertEquals("Part 0\nPart 1", result)
        assertEquals(listOf(0, 1, 0, 1), seenChunks)
        assertNull(store.load(key))
    }
}
