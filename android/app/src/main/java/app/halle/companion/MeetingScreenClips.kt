package app.halle.companion

import android.content.Context
import android.util.AtomicFile
import org.json.JSONObject
import java.util.Locale
import java.io.File
import java.util.UUID

/** Videos never enter the audio export provider, the transcription queue or cloud backups. */
internal object MeetingScreenClips {
    private val openFiles = mutableSetOf<File>()
    private val recoveredRoots = mutableSetOf<File>()

    private fun validId(id: String) = runCatching { UUID.fromString(id).toString() == id }.getOrDefault(false)
    private fun root(context: Context) = File(context.noBackupFilesDir, "meeting-screen-clips")

    @Synchronized
    fun recover(context: Context) {
        val root = root(context)
        if (!recoveredRoots.add(root)) return
        root.listFiles()?.filter { it.isDirectory && validId(it.name) }?.forEach { directory ->
            directory.listFiles()?.filter { it.name.endsWith(".mp4.partial") && it !in openFiles }?.forEach { it.delete() }
        }
    }

    @Synchronized
    fun begin(context: Context, id: String): File {
        require(validId(id))
        recover(context)
        val directory = File(root(context), id)
        check(directory.isDirectory || directory.mkdirs())
        val file = File(directory, "${UUID.randomUUID()}.mp4.partial")
        check(file.createNewFile())
        openFiles.add(file)
        return file
    }

    @Synchronized
    fun finish(file: File, playable: Boolean): Boolean {
        if (!openFiles.remove(file)) return false
        val target = File(file.parentFile, file.name.removeSuffix(".partial"))
        if (playable && file.length() > 0 && !target.exists() && file.renameTo(target)) return true
        file.delete()
        return false
    }

    @Synchronized
    fun list(context: Context, id: String): List<File> {
        if (!validId(id)) return emptyList()
        recover(context)
        return File(root(context), id).listFiles()?.filter {
            it.isFile && it.name.endsWith(".mp4") && validId(it.nameWithoutExtension) && it.length() > 0
        }?.sortedBy { it.lastModified() }.orEmpty()
    }

    data class Timing(val offsetMs: Long, val durationMs: Long) {
        fun label(): String {
            fun clock(ms: Long): String {
                val seconds = ms / 1000
                return String.format(Locale.ROOT, "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            }
            return "Inicio ${clock(offsetMs)} · duración ${clock(durationMs)}"
        }
    }

    private fun metadata(clip: File) = AtomicFile(File(clip.parentFile, "${clip.nameWithoutExtension}.json"))

    fun timing(clip: File): Timing? = runCatching {
        val json = JSONObject(metadata(clip).readFully().toString(Charsets.UTF_8))
        Timing(json.getLong("offsetMs"), json.getLong("durationMs")).also { require(it.offsetMs >= 0 && it.durationMs >= 0) }
    }.getOrNull()

    @Synchronized
    fun finish(file: File, playable: Boolean, timing: Timing?): Boolean {
        if (!finish(file, playable)) return false
        if (timing != null) {
            // The video survives a metadata write failure. Never invent an offset for an older clip.
            runCatching {
                val meta = metadata(File(file.parentFile, file.name.removeSuffix(".partial")))
                val output = meta.startWrite()
                try {
                    output.write(JSONObject().put("offsetMs", timing.offsetMs).put("durationMs", timing.durationMs)
                        .toString().toByteArray(Charsets.UTF_8))
                    meta.finishWrite(output)
                } catch (e: Exception) {
                    meta.failWrite(output)
                    throw e
                }
            }
        }
        return true
    }

    @Synchronized
    fun deleteClip(context: Context, meetingId: String, clip: File): Boolean {
        if (clip !in list(context, meetingId) || !clip.delete()) return false
        metadata(clip).delete()
        return true
    }

    @Synchronized
    fun delete(context: Context, id: String): Boolean {
        if (!validId(id)) return true
        val directory = File(root(context), id)
        if (openFiles.any { it.parentFile == directory }) return false
        return !directory.exists() || directory.deleteRecursively()
    }
}
