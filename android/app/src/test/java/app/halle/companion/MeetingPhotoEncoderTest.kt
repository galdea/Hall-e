package app.halle.companion

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.net.Uri
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException

/**
 * The whole re-encode, end to end: a real JPEG in, a bounded JPEG with no metadata out.
 *
 * The photos this uploads are of someone's paper notes, taken wherever they were sitting. A camera
 * writes the place, the device and the time into the file; none of that belongs in a meeting, so
 * the test that matters is that none of it survives.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class MeetingPhotoEncoderTest {
    private val source = Uri.parse("content://test/photo")

    private fun photo(width: Int, height: Int): ByteArray {
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        canvas.drawColor(Color.WHITE)
        // Something to compress: a flat colour would hide a size cap that is never reached.
        val ink = Paint().apply { color = Color.BLACK }
        for (y in 0 until height step 7) canvas.drawRect(0f, y.toFloat(), width.toFloat(), y + 3f, ink)
        val out = ByteArrayOutputStream()
        assertTrue(bitmap.compress(Bitmap.CompressFormat.JPEG, 95, out))
        bitmap.recycle()
        return out.toByteArray()
    }

    /** Splices an APP1 Exif segment straight after SOI, the way a camera writes one. */
    private fun withExif(jpeg: ByteArray): ByteArray {
        val payload = "Exif\u0000\u0000".toByteArray(Charsets.ISO_8859_1) +
            "GPSLatitude=-33.4489 GPSLongitude=-70.6693 Make=ACME Model=Phone12".toByteArray(Charsets.ISO_8859_1)
        val out = ByteArrayOutputStream()
        out.write(jpeg, 0, 2)
        out.write(0xFF); out.write(0xE1)
        out.write((payload.size + 2) shr 8); out.write((payload.size + 2) and 0xFF)
        out.write(payload)
        out.write(jpeg, 2, jpeg.size - 2)
        return out.toByteArray()
    }

    private fun encoder(bytes: ByteArray, longEdge: Int) =
        MeetingPhotoEncoder({ ByteArrayInputStream(bytes) }, longEdge)

    @Test fun aPhotoWithGpsAndACameraNameUploadsWithNeither() {
        val original = withExif(photo(1000, 750))
        assertEquals(listOf(0xE1), jpegMetadataMarkers(original))
        assertTrue("GPSLatitude" in String(original, Charsets.ISO_8859_1))

        val encoded = encoder(original, 256).encode(source)
        assertEquals(emptyList<Int>(), jpegMetadataMarkers(encoded.bytes))
        val text = String(encoded.bytes, Charsets.ISO_8859_1)
        assertFalse(text, "GPSLatitude" in text || "GPSLongitude" in text || "Phone12" in text || "ACME" in text)
        assertEquals(0xFF, encoded.bytes[0].toInt() and 0xFF)
        assertEquals(0xD8, encoded.bytes[1].toInt() and 0xFF)
    }

    @Test fun theLongEdgeIsTheCapAndTheShapeIsKept() {
        val landscape = encoder(photo(1000, 750), 256).encode(source)
        assertEquals(256, landscape.width)
        assertEquals(192, landscape.height)
        val portrait = encoder(photo(750, 1000), 256).encode(source)
        assertEquals(192, portrait.width)
        assertEquals(256, portrait.height)
        // The reported size is the size of the bytes, which is what X-Halle-Width/Height say.
        val decoded = android.graphics.BitmapFactory.decodeByteArray(landscape.bytes, 0, landscape.bytes.size)
        assertEquals(landscape.width, decoded.width)
        assertEquals(landscape.height, decoded.height)
    }

    @Test fun aPhotoSmallerThanTheCapIsNotEnlarged() {
        val encoded = encoder(photo(200, 120), 256).encode(source)
        assertEquals(200, encoded.width)
        assertEquals(120, encoded.height)
        assertTrue(encoded.bytes.size <= PHOTO_MAX_BYTES)
    }

    @Test fun aPhotoIsShownAtTheSizeOfTheScreenAndNeverOfTheSensor() {
        val big = photo(2048, 1536)
        val thumb = decodeThumbnail(big, 256)!!
        assertEquals(256, thumb.width)
        assertEquals(192, thumb.height)
        // Sampling halves, so the decode stops at the first size that still covers the target.
        assertEquals(512, decodeThumbnail(big, 400)!!.width)
        // Never enlarged, and never decoded twice as a side effect.
        assertEquals(200, decodeThumbnail(photo(200, 150), 1024)!!.width)
        assertThrows(IllegalArgumentException::class.java) { decodeThumbnail(big, 0) }
    }

    @Test fun aPhotoThatCannotBeOpenedIsRefusedRatherThanUploaded() {
        assertThrows(IOException::class.java) { MeetingPhotoEncoder({ null }, 256).encode(source) }
        // Bytes that are not an image at all take the same exit (outWidth stays unset), but that
        // branch cannot be asserted here: Robolectric's BitmapFactory invents a 100x100 bitmap for
        // anything it cannot measure, where the real one returns null. Device check.
    }
}
