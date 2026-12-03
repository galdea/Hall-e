package app.halle.companion

import android.app.Activity
import android.content.ContextWrapper
import android.content.Intent
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class MeetingScreenClipsTest {
    @get:Rule val folder = TemporaryFolder()
    private fun context() = object : ContextWrapper(RuntimeEnvironment.getApplication()) {
        override fun getNoBackupFilesDir(): File = folder.root
    }

    @Test fun onlyFinalizedVideosBelongToTheMeetingAndCanBeDeletedWithIt() {
        val app = context()
        val a = UUID.randomUUID().toString()
        val b = UUID.randomUUID().toString()
        val interrupted = MeetingScreenClips.begin(app, a)
        assertTrue(interrupted.canonicalPath.startsWith(folder.root.canonicalPath + File.separator))
        interrupted.writeText("partial-test-data")
        assertFalse(MeetingScreenClips.delete(app, a))
        assertTrue(MeetingScreenClips.list(app, a).isEmpty())
        assertFalse(MeetingScreenClips.finish(interrupted, false))
        assertFalse(interrupted.exists())

        for (id in listOf(a, a, b)) {
            val clip = MeetingScreenClips.begin(app, id)
            clip.writeText("test-video")
            assertTrue(MeetingScreenClips.finish(clip, true))
        }
        assertEquals(2, MeetingScreenClips.list(app, a).size)
        assertTrue(MeetingScreenClips.delete(app, a))
        assertTrue(MeetingScreenClips.list(app, a).isEmpty())
        assertEquals(1, MeetingScreenClips.list(app, b).size)
        assertTrue(MeetingScreenClips.list(app, "../").isEmpty())
    }

    @Test fun clipTimingIsRelativeToItsMeetingAndOneClipCanBeRemoved() {
        val app = context()
        val meeting = UUID.randomUUID().toString()
        val another = UUID.randomUUID().toString()
        val file = MeetingScreenClips.begin(app, meeting).apply { writeText("fixture") }
        val timing = MeetingScreenClips.Timing(65_200, 9_900)
        assertTrue(MeetingScreenClips.finish(file, true, timing))
        val saved = MeetingScreenClips.list(app, meeting).single()
        assertEquals(timing, MeetingScreenClips.timing(saved))
        assertEquals("Inicio 0:01:05 · duración 0:00:09", timing.label())
        assertFalse(MeetingScreenClips.deleteClip(app, another, saved))
        assertTrue(saved.exists())
        assertTrue(MeetingScreenClips.deleteClip(app, meeting, saved))
        assertTrue(MeetingScreenClips.list(app, meeting).isEmpty())
        assertNull(MeetingScreenClips.timing(saved))
    }

    @Test fun abandonedPartialsAreDiscardedAfterProcessLossButCompletedVideosSurvive() {
        val app = context()
        val id = UUID.randomUUID().toString()
        val directory = File(folder.root, "meeting-screen-clips/$id").apply { mkdirs() }
        val committed = File(directory, "${UUID.randomUUID()}.mp4").apply { writeText("complete") }
        val interrupted = File(directory, "${UUID.randomUUID()}.mp4.partial").apply { writeText("unfinalized") }
        assertEquals(listOf(committed), MeetingScreenClips.list(app, id))
        assertFalse(interrupted.exists())
    }

    @Test fun aClipLeavesRoomForTheAudioTrack() {
        assertFalse(hasScreenCaptureSpace(1_999_999_999L, starting = true))
        assertTrue(hasScreenCaptureSpace(2_000_000_000L, starting = true))
        assertTrue(hasScreenCaptureSpace(1_000_000_000L, starting = false))
        assertFalse(hasScreenCaptureSpace(999_999_999L, starting = false))
    }

    @Test fun aChooserResultWithoutALiveMeetingCannotStartCapture() {
        val app = context()
        val id = UUID.randomUUID().toString()
        assertFalse(MeetingRecordingService.startScreen(app, id, Activity.RESULT_CANCELED, Intent()))
        assertFalse(MeetingRecordingService.startScreen(app, id, Activity.RESULT_OK, Intent()))
        assertTrue(MeetingScreenClips.list(app, id).isEmpty())
        assertEquals(576 to 1280, screenVideoSize(1080, 2400))
        assertEquals(1280 to 576, screenVideoSize(2400, 1080))
    }
}
