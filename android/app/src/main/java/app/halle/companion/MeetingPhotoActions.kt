package app.halle.companion

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import androidx.core.content.FileProvider
import java.io.File
import java.util.UUID
import java.util.concurrent.Executor

/**
 * The intent that opens the phone's own photo picker.
 *
 * Android 13 and newer have the system picker, which hands over the chosen photos and nothing else:
 * no storage permission, and the app never sees the rest of the gallery. Below that the document
 * picker does the same job through the same promise — the user chooses, the app receives only what
 * was chosen — so this app asks for no media permission at all, on any version.
 */
internal fun photoPickerIntent(remaining: Int): Intent =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        Intent(MediaStore.ACTION_PICK_IMAGES).apply {
            type = "image/*"
            val most = minOf(remaining, MediaStore.getPickImagesMaxLimit())
            if (most > 1) putExtra(MediaStore.EXTRA_PICK_IMAGES_MAX, most)
        }
    } else {
        Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "image/*"
            if (remaining > 1) putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        }
    }

/** Every photo an activity result carries, picked one at a time or several at once. */
internal fun pickedPhotos(data: Intent?): List<Uri> {
    val clip = data?.clipData
    if (clip != null) return (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
    return listOfNotNull(data?.data)
}

/**
 * "Añadir fotos" and "Tomar foto" on a meeting: the owner's paper notes, photographed on the phone
 * while the Mac recorded the call, attached to the same meeting.
 *
 * Nothing is uploaded from here. Every photo is re-encoded (which is what drops the place it was
 * taken and the camera that took it), written to the account's own queue and left to the sync job,
 * so a photo taken in a client's office with no signal arrives when the phone is next online.
 *
 * What is in flight survives the activity: the meeting and the capture file are kept in instance
 * state, and the account is found again by its scope rather than held across the result.
 */
internal class MeetingPhotoActions(
    private val activity: Activity,
    private val sessions: AccountSessions,
    private val work: Executor,
    private val message: (String) -> Unit,
    private val changed: () -> Unit,
    private val encoder: () -> MeetingPhotoEncoder = { MeetingPhotoEncoder(activity.contentResolver) },
) {
    private var meeting: String? = null
    private var scope: String? = null
    private var capture: String? = null

    fun restore(state: Bundle?) {
        meeting = state?.getString(MEETING)
        scope = state?.getString(SCOPE)
        capture = state?.getString(CAPTURE)
    }

    fun save(state: Bundle) {
        state.putString(MEETING, meeting)
        state.putString(SCOPE, scope)
        state.putString(CAPTURE, capture)
    }

    /** Opens the system photo picker for up to [remaining] more photos on this meeting. */
    fun choose(cal: AccountCalendar, meetingId: String, remaining: Int) {
        if (remaining <= 0) return
        remember(cal, meetingId)
        start(photoPickerIntent(remaining), PICK) { message("No hay una app para elegir fotos en este teléfono.") }
    }

    /**
     * Opens the camera into a file of this app's own. The manifest declares CAMERA for the pairing
     * scanner, and a declared permission has to be granted before `ACTION_IMAGE_CAPTURE` will run,
     * so it is asked for here — the photo itself is taken by the camera app, not by Imba-Context.
     */
    fun capture(cal: AccountCalendar, meetingId: String) {
        remember(cal, meetingId)
        if (activity.checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            activity.requestPermissions(arrayOf(Manifest.permission.CAMERA), CAMERA)
            return
        }
        openCamera()
    }

    fun permissionResult(code: Int, permissions: Array<out String>, grants: IntArray): Boolean {
        if (code != CAMERA) return false
        if (grants.isNotEmpty() && Manifest.permission.CAMERA in permissions &&
            activity.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            openCamera()
        } else {
            forget()
            // An empty result is a cancelled request, not a refusal.
            if (grants.isNotEmpty()) message("Sin la cámara solo puedes añadir fotos desde la galería.")
        }
        return true
    }

    /** True when this result belonged to a photo, handled or not. */
    fun result(code: Int, result: Int, data: Intent?): Boolean {
        if (code != PICK && code != TAKE) return false
        val meetingId = meeting
        val owner = scopeOf()
        val captured = capture?.let { File(folder(), it) }
        val sources = if (code == TAKE) {
            listOfNotNull(captured?.takeIf { result == Activity.RESULT_OK && it.isFile }?.let(Uri::fromFile))
        } else if (result == Activity.RESULT_OK) pickedPhotos(data) else emptyList()
        forget()
        if (meetingId == null || owner == null || sources.isEmpty()) {
            captured?.delete()
            return true
        }
        queue(owner, meetingId, sources) { captured?.delete() }
        return true
    }

    private fun queue(owner: String, meetingId: String, sources: List<Uri>, done: () -> Unit) {
        message(if (sources.size == 1) "Preparando la foto…" else "Preparando ${sources.size} fotos…")
        work.execute {
            val encode = encoder()
            var added = 0
            var failed = 0
            var overflow = 0
            for (source in sources) {
                val session = sessions.current()
                if (session == null || session.scope != owner) break
                val cal = AccountCalendar(activity, session)
                // The document picker on Android 12 takes as many as the user taps: the limit is
                // kept here, against what the meeting holds right now.
                if (cal.photoRoom(meetingId) <= 0) { overflow++; continue }
                val queued = runCatching { cal.photos.queue(meetingId, encode.encode(source)) }
                if (queued.isSuccess) added++ else failed++
            }
            done()
            activity.runOnUiThread {
                if (added > 0) {
                    AccountSyncJob.kick(activity.applicationContext)
                    message(if (added == 1) "Foto añadida a la reunión." else "$added fotos añadidas a la reunión.")
                }
                if (failed > 0) message(if (added == 0 && failed == 1) "No se pudo preparar esta foto."
                    else "$failed fotos no se pudieron preparar.")
                if (overflow > 0) message("Esta reunión admite $PHOTOS_PER_MEETING fotos: " +
                    (if (overflow == 1) "una quedó fuera." else "$overflow quedaron fuera."))
                changed()
            }
        }
    }

    private fun openCamera() {
        val meetingId = meeting
        if (meetingId == null) { forget(); return }
        val name = UUID.randomUUID().toString() + ".jpg"
        val file = runCatching {
            val folder = folder()
            folder.mkdirs()
            // Only files no longer in play: photographing one page while the last is still being
            // re-encoded is the ordinary way several pages of notes are added.
            val stale = System.currentTimeMillis() - STALE_CAPTURE_MS
            folder.listFiles()?.forEach { if (it.lastModified() < stale) it.delete() }
            File(folder, name).apply { createNewFile() }
        }.getOrNull()
        val target = file?.let {
            runCatching { FileProvider.getUriForFile(activity, "${activity.packageName}.recordings", it) }.getOrNull()
        }
        if (target == null) {
            forget()
            message("No se pudo preparar la cámara.")
            return
        }
        capture = name
        start(Intent(MediaStore.ACTION_IMAGE_CAPTURE).putExtra(MediaStore.EXTRA_OUTPUT, target)
            .addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION), TAKE) {
            file.delete()
            message("No hay una app de cámara en este teléfono.")
        }
    }

    private fun start(intent: Intent, code: Int, missing: () -> Unit) {
        // Never resolveActivity: package visibility hides apps that would have handled this.
        runCatching { activity.startActivityForResult(intent, code) }.onFailure {
            forget()
            missing()
        }
    }

    private fun remember(cal: AccountCalendar, meetingId: String) {
        meeting = meetingId
        scope = cal.session.scope
    }

    private fun forget() {
        meeting = null
        scope = null
        capture = null
    }

    /** The account this was started for, if it is still the one signed in. */
    private fun scopeOf(): String? = scope?.takeIf { it == sessions.current()?.scope }

    private fun folder() = File(activity.cacheDir, "photo-captures")

    private companion object {
        const val PICK = 2501
        const val TAKE = 2502
        const val CAMERA = 23
        const val STALE_CAPTURE_MS = 6L * 60 * 60 * 1000
        const val MEETING = "meetingPhotoMeeting"
        const val SCOPE = "meetingPhotoScope"
        const val CAPTURE = "meetingPhotoCapture"
    }
}
