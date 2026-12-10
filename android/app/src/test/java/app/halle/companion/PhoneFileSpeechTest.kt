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
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.Locale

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
}
