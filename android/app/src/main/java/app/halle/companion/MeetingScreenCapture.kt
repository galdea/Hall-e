package app.halle.companion

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaRecorder
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Handler
import android.os.SystemClock
import android.view.Display
import android.view.WindowManager
import java.io.File
import java.util.UUID
import kotlin.math.min
import kotlin.math.roundToInt

/** A single user-approved, silent video clip. All operations and callbacks run on the service's main thread. */
internal class MeetingScreenCapture(
    private val context: Context,
    private val meetingId: String,
    private val microphoneStartElapsedMs: Long,
    private val handler: Handler,
    private val onEnd: (MeetingScreenCapture) -> Unit,
) {
    val clipId = UUID.randomUUID().toString()
    private var projection: MediaProjection? = null
    private var display: VirtualDisplay? = null
    private var recorder: MediaRecorder? = null
    private var output: File? = null
    private var videoStartElapsedMs: Long? = null
    private val callback = object : MediaProjection.Callback() {
        override fun onStop() = onEnd(this@MeetingScreenCapture)
    }

    fun start(grant: Intent) {
        check(projection == null && recorder == null)
        val physical = requireNotNull(context.getSystemService(DisplayManager::class.java)?.getDisplay(Display.DEFAULT_DISPLAY))
        val window = context.createWindowContext(physical, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, null)
        val bounds = checkNotNull(window.getSystemService(WindowManager::class.java)).maximumWindowMetrics.bounds
        val (width, height) = screenVideoSize(bounds.width(), bounds.height())
        val manager = checkNotNull(context.getSystemService(MediaProjectionManager::class.java))
        val approved = checkNotNull(manager.getMediaProjection(Activity.RESULT_OK, grant))
        projection = approved
        approved.registerCallback(callback, handler)

        val file = MeetingScreenClips.begin(context, meetingId)
        output = file
        val media = MediaRecorder(context)
        recorder = media
        media.setVideoSource(MediaRecorder.VideoSource.SURFACE)
        media.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
        media.setVideoEncoder(MediaRecorder.VideoEncoder.H264)
        media.setVideoSize(width, height)
        media.setVideoFrameRate(15)
        media.setVideoEncodingBitRate(2_500_000)
        media.setOutputFile(file)
        media.setOnErrorListener { _, _, _ -> handler.post { onEnd(this) } }
        media.setOnInfoListener { _, info, _ ->
            if (info == MediaRecorder.MEDIA_RECORDER_INFO_MAX_FILESIZE_REACHED ||
                info == MediaRecorder.MEDIA_RECORDER_INFO_MAX_DURATION_REACHED) handler.post { onEnd(this) }
        }
        media.prepare()
        display = checkNotNull(approved.createVirtualDisplay(
            "Imba-Context · reunión", width, height, window.resources.configuration.densityDpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, media.surface, null, handler,
        ))
        media.start()
        videoStartElapsedMs = SystemClock.elapsedRealtime()
    }

    fun finish(): Boolean {
        val start = videoStartElapsedMs
        val end = SystemClock.elapsedRealtime()
        val valid = start != null && runCatching { checkNotNull(recorder).stop() }.isSuccess
        videoStartElapsedMs = null
        projection?.let { runCatching { it.unregisterCallback(callback) } }
        runCatching { display?.release() }
        runCatching { recorder?.release() }
        runCatching { projection?.stop() }
        display = null
        projection = null
        recorder = null
        val file = output ?: return false
        output = null
        val timing = start?.let { MeetingScreenClips.Timing((it - microphoneStartElapsedMs).coerceAtLeast(0), (end - it).coerceAtLeast(0)) }
        return MeetingScreenClips.finish(file, valid, timing)
    }
}

internal fun screenVideoSize(width: Int, height: Int): Pair<Int, Int> {
    require(width > 0 && height > 0)
    val scale = min(1.0, 1280.0 / maxOf(width, height))
    fun align(value: Int) = ((value * scale / 16).roundToInt() * 16).coerceIn(16, 1280)
    return align(width) to align(height)
}

/** Keep disk space for the microphone track. Stopping a clip never stops the meeting. */
internal fun hasScreenCaptureSpace(availableBytes: Long, starting: Boolean): Boolean =
    availableBytes >= if (starting) 2_000_000_000L else 1_000_000_000L
