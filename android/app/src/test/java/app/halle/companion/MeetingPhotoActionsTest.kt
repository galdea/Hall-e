package app.halle.companion

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.provider.MediaStore
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.util.UUID

/** Every photo an Android picker can hand back, however many the user chose. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PickedPhotosTest {
    @Test fun onePhotoArrivesAsTheIntentsOwnData() {
        val one = Uri.parse("content://media/1")
        assertEquals(listOf(one), pickedPhotos(Intent().setData(one)))
        assertEquals(emptyList<Uri>(), pickedPhotos(Intent()))
        assertEquals(emptyList<Uri>(), pickedPhotos(null))
    }

    @Test fun severalArriveAsAClipAndTheClipWins() {
        val clip = ClipData.newRawUri("photos", Uri.parse("content://media/1"))
        clip.addItem(ClipData.Item(Uri.parse("content://media/2")))
        val data = Intent().setData(Uri.parse("content://media/ignored")).apply { clipData = clip }
        assertEquals(listOf("content://media/1", "content://media/2"), pickedPhotos(data).map { it.toString() })
    }
}

internal class FixturePhotoActivity : Activity()

/**
 * Choosing or taking a photo for a meeting, from the tap to the queued bytes.
 *
 * The photos are of the owner's paper notes, so the two things worth holding down are that what the
 * user chose really does end up queued, and that the meeting's limit is applied here rather than
 * discovered later as a refusal from the service.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class MeetingPhotoActionsTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private val meeting = UUID.randomUUID().toString()
    private val messages = mutableListOf<String>()
    private var changes = 0
    private val controller by lazy { Robolectric.buildActivity(FixturePhotoActivity::class.java).setup() }
    private val activity by lazy { controller.get() }
    private val sessions by lazy { FixtureSignedInMainActivity.testSessions(app) }
    private val session by lazy { FixtureSignedInMainActivity.seed(app) }
    private val cal by lazy { AccountCalendar(activity, session) }
    private val actions by lazy {
        MeetingPhotoActions(activity, sessions, { it.run() }, { messages += it }, { changes++ },
            { MeetingPhotoEncoder({ ByteArrayInputStream(jpeg) }, 256) })
    }
    private val jpeg by lazy {
        val bitmap = android.graphics.Bitmap.createBitmap(400, 300, android.graphics.Bitmap.Config.ARGB_8888)
        val out = java.io.ByteArrayOutputStream()
        bitmap.compress(android.graphics.Bitmap.CompressFormat.JPEG, 90, out)
        out.toByteArray()
    }

    private fun snapshot(photos: Int) {
        val rows = JSONArray().put(JSONObject().put("id", meeting).put("title", "Reunión")
            .put("photos", JSONArray().apply { repeat(photos) { put(JSONObject().put("id", UUID.randomUUID().toString())) } }))
        assertTrue(app.getSharedPreferences("private-calendar-" + session.scope, android.content.Context.MODE_PRIVATE)
            .edit().putString("snapshot", rows.toString()).commit())
    }

    private fun picked(vararg uris: String): Intent {
        val clip = ClipData.newRawUri("photos", Uri.parse(uris.first()))
        uris.drop(1).forEach { clip.addItem(ClipData.Item(Uri.parse(it))) }
        return Intent().apply { clipData = clip }
    }

    /**
     * Everything this helper asked Android to open since the last call, in order. Robolectric
     * records a runtime-permission request as one of these too, so they are told apart by action.
     */
    private fun opened(): List<org.robolectric.shadows.ShadowActivity.IntentForResult> {
        val out = mutableListOf<org.robolectric.shadows.ShadowActivity.IntentForResult>()
        while (true) out += shadowOf(activity).nextStartedActivityForResult ?: return out
    }
    private fun chosen(): List<org.robolectric.shadows.ShadowActivity.IntentForResult> =
        opened().filter { it.intent.action != "android.content.pm.action.REQUEST_PERMISSIONS" }
    /** The request code the helper actually used, so the test never guesses one. */
    private fun code(): Int = shadowOf(activity).peekNextStartedActivityForResult().requestCode

    @Test fun whatTheUserChoseIsQueuedForTheMeeting() {
        snapshot(0)
        actions.choose(cal, meeting, cal.photoRoom(meeting))
        val request = code()
        val intent = chosen().single().intent
        assertEquals(MediaStore.ACTION_PICK_IMAGES, intent.action)
        assertEquals(PHOTOS_PER_MEETING, intent.getIntExtra(MediaStore.EXTRA_PICK_IMAGES_MAX, 0)
            .coerceAtMost(PHOTOS_PER_MEETING))
        assertTrue(actions.result(request, Activity.RESULT_OK, picked("content://media/1", "content://media/2")))
        assertEquals(2, cal.photos.pendingCount(meeting))
        assertTrue(messages.toString(), messages.any { "2 fotos añadidas" in it })
        assertEquals(1, changes)
        // The re-encode really ran: the bytes queued are a JPEG bounded by the long edge given.
        val queued = cal.photos.pending(meeting).first()
        assertEquals(256, queued.getInt("width"))
        assertEquals(0xFF, cal.photos.bytes(queued.getString("photo"))!![0].toInt() and 0xFF)
    }

    @Test fun aMeetingAtItsLimitTakesNoMoreHoweverManyArrive() {
        snapshot(PHOTOS_PER_MEETING - 1)
        assertEquals(1, cal.photoRoom(meeting))
        actions.choose(cal, meeting, cal.photoRoom(meeting))
        val request = code()
        assertEquals(1, chosen().size)
        // The document picker on Android 12 ignores a maximum, so the limit is kept when queueing.
        assertTrue(actions.result(request, Activity.RESULT_OK, picked("content://media/1", "content://media/2")))
        assertEquals(1, cal.photos.pendingCount(meeting))
        assertEquals(0, cal.photoRoom(meeting))
        assertTrue(messages.toString(), messages.any { "quedó fuera" in it })
        // And nothing more is offered once it is full.
        actions.choose(cal, meeting, cal.photoRoom(meeting))
        assertTrue(chosen().isEmpty())
    }

    @Test fun aCancelledPickQueuesNothing() {
        snapshot(0)
        actions.choose(cal, meeting, 50)
        val request = code()
        assertEquals(1, chosen().size)
        assertTrue(actions.result(request, Activity.RESULT_CANCELED, picked("content://media/1")))
        assertEquals(0, cal.photos.pendingCount(meeting))
        assertEquals(0, changes)
    }

    @Test fun aResultThatBelongsToAnotherScreenIsLeftAlone() {
        snapshot(0)
        actions.choose(cal, meeting, 50)
        val request = code()
        assertFalse(actions.result(request + 500, Activity.RESULT_OK, picked("content://media/1")))
        assertEquals(0, cal.photos.pendingCount(meeting))
    }

    @Test fun aPhotoChosenForAnAccountThatSignedOutIsNotQueued() {
        snapshot(0)
        actions.choose(cal, meeting, 50)
        val request = code()
        sessions.logout(session, false)
        assertTrue(actions.result(request, Activity.RESULT_OK, picked("content://media/1")))
        assertEquals(0, cal.photos.pendingCount(meeting))
    }

    /**
     * One capture, start to finish. Both halves live in one test on purpose: `FileProvider` caches
     * its roots per authority for the life of the class loader, and Robolectric hands each test a
     * different cache directory, so a second capture in the same class would be refused by the cache
     * rather than by anything this code does.
     */
    @Test fun theCameraWritesIntoThisAppsOwnFileAndLeavesNothingWhenItWritesNothing() {
        snapshot(0)
        shadowOf(app).grantPermissions(android.Manifest.permission.CAMERA)
        actions.capture(cal, meeting)
        val request = code()
        val intent = chosen().single().intent
        assertEquals(MediaStore.ACTION_IMAGE_CAPTURE, intent.action)
        val target = intent.getParcelableExtra<Uri>(MediaStore.EXTRA_OUTPUT)!!
        assertEquals("content", target.scheme)
        assertEquals(app.packageName + ".recordings", target.authority)
        // Granted through the provider, never as a path the camera app could wander out of.
        assertNotEquals("file", target.scheme)
        assertEquals(Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            intent.flags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        // The file is this app's own cache, created before the camera is asked to fill it.
        val captures = java.io.File(app.cacheDir, "photo-captures").listFiles()!!
        assertEquals(1, captures.size)
        assertTrue(captures[0].name.endsWith(".jpg"))

        // A camera the user backed out of leaves no empty photo on the meeting and no file behind.
        assertTrue(actions.result(request, Activity.RESULT_CANCELED, null))
        assertEquals(0, cal.photos.pendingCount(meeting))
        assertEquals(0, java.io.File(app.cacheDir, "photo-captures").listFiles()!!.size)
    }

    @Test fun withoutTheCameraPermissionNothingIsOpened() {
        snapshot(0)
        shadowOf(app).denyPermissions(android.Manifest.permission.CAMERA)
        actions.capture(cal, meeting)
        // The camera is asked for first; nothing is opened until it is given.
        assertTrue(chosen().isEmpty())
        assertEquals(listOf(android.Manifest.permission.CAMERA),
            shadowOf(activity).lastRequestedPermission.requestedPermissions.toList())
        val request = shadowOf(activity).lastRequestedPermission.requestCode
        assertTrue(actions.permissionResult(request, arrayOf(android.Manifest.permission.CAMERA), intArrayOf(-1)))
        assertTrue(chosen().isEmpty())
        assertTrue(messages.toString(), messages.any { "galería" in it })
    }
}
