package app.halle.companion

import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayOutputStream

/** The size arithmetic and the metadata stripping behind every photo this phone uploads. */
class MeetingPhotosTest {
    @Test fun aPhotoIsBoundedByItsLongEdgeAndKeepsItsShape() {
        assertEquals(PhotoSize(2560, 1920), photoTargetSize(4032, 3024))
        assertEquals(PhotoSize(1920, 2560), photoTargetSize(3024, 4032))
        assertEquals(PhotoSize(2560, 2560), photoTargetSize(5000, 5000))
        // A panorama is bounded on the long edge, however thin the other one becomes.
        assertEquals(PhotoSize(2560, 240), photoTargetSize(10240, 960))
        // Never enlarged: a small photo is left exactly as it is.
        assertEquals(PhotoSize(800, 600), photoTargetSize(800, 600))
        assertEquals(PhotoSize(2560, 1440), photoTargetSize(2560, 1440))
        // Rounding never produces a zero edge.
        assertEquals(PhotoSize(2560, 1), photoTargetSize(100000, 1))
        for (bad in listOf(0 to 10, 10 to 0, -1 to 10)) {
            assertThrows(IllegalArgumentException::class.java) { photoTargetSize(bad.first, bad.second) }
        }
    }

    @Test fun theSampleSizeNeverDecodesBelowTheTarget() {
        // Halving stops while the result is still at least the target: 10240 → 2560 exactly.
        assertEquals(4, photoSampleSize(10240, 7680))
        assertEquals(1, photoSampleSize(4032, 3024))
        assertEquals(2, photoSampleSize(8000, 6000))
        assertEquals(1, photoSampleSize(800, 600))
        for (longEdge in listOf(640, 1280, 2560)) {
            for (width in listOf(640, 999, 4032, 8000, 12000, 48000)) {
                val sample = photoSampleSize(width, width / 2, longEdge)
                assertTrue("$width/$longEdge", width / sample >= minOf(width, longEdge))
            }
        }
    }

    @Test fun anOrientationFlagBecomesAQuarterTurn() {
        assertEquals(0, photoRotation(1))
        assertEquals(0, photoRotation(0))
        assertEquals(90, photoRotation(6))
        assertEquals(180, photoRotation(3))
        assertEquals(270, photoRotation(8))
        // Mirrored orientations are rare and rotating them is better than leaving them sideways.
        assertEquals(90, photoRotation(5))
        assertEquals(270, photoRotation(7))
    }

    /** `FF D8`, APP0 JFIF, APP1 Exif with a GPS-looking payload, a comment, then the scan. */
    private fun jpegWithExif(): ByteArray {
        val out = ByteArrayOutputStream()
        fun marker(code: Int) { out.write(0xFF); out.write(code) }
        fun segment(code: Int, payload: ByteArray) {
            marker(code)
            out.write((payload.size + 2) shr 8)
            out.write((payload.size + 2) and 0xFF)
            out.write(payload)
        }
        marker(0xD8)
        segment(0xE0, "JFIF\u0000".toByteArray(Charsets.ISO_8859_1) + byteArrayOf(1, 1, 0, 0, 1, 0, 1, 0, 0))
        segment(0xE1, "Exif\u0000\u0000".toByteArray(Charsets.ISO_8859_1) +
            "GPSLatitude=-33.45 GPSLongitude=-70.66 Model=Pixel".toByteArray(Charsets.ISO_8859_1))
        segment(0xE2, "ICC_PROFILE\u0000".toByteArray(Charsets.ISO_8859_1) + ByteArray(8))
        segment(0xFE, "Taken at home".toByteArray(Charsets.ISO_8859_1))
        segment(0xDB, ByteArray(65))
        segment(0xC0, byteArrayOf(8, 0, 16, 0, 16, 1, 0x11, 0))
        marker(0xDA)
        out.write(0x00); out.write(0x08)
        out.write(byteArrayOf(1, 0, 0, 63, 0))
        out.write(byteArrayOf(0x12, 0x34, 0x56, 0x78))
        marker(0xD9)
        return out.toByteArray()
    }

    @Test fun strippingRemovesEveryMetadataSegmentAndKeepsTheImage() {
        val original = jpegWithExif()
        assertEquals(listOf(0xE1, 0xE2, 0xFE), jpegMetadataMarkers(original))
        assertTrue(String(original, Charsets.ISO_8859_1).contains("GPSLatitude"))

        val stripped = stripJpegMetadata(original)
        assertEquals(emptyList<Int>(), jpegMetadataMarkers(stripped))
        val text = String(stripped, Charsets.ISO_8859_1)
        assertFalse(text, "GPSLatitude" in text || "Pixel" in text || "Taken at home" in text || "ICC_PROFILE" in text)
        // The image itself is untouched: JFIF, the quantization table, the frame and the scan.
        assertTrue("JFIF" in text)
        assertTrue(stripped.size < original.size)
        assertEquals(0xFF, stripped[0].toInt() and 0xFF)
        assertEquals(0xD8, stripped[1].toInt() and 0xFF)
        assertEquals(0xD9, stripped[stripped.size - 1].toInt() and 0xFF)
        assertTrue(byteArrayOf(0x12, 0x34, 0x56, 0x78).toList().let { scan ->
            stripped.toList().windowed(scan.size).any { it == scan }
        })
        // Stripping is idempotent, and it is the metadata that goes, not a second pass of the image.
        assertArrayEquals(stripped, stripJpegMetadata(stripped))
    }

    @Test fun bytesThatAreNotAJpegAreLeftExactlyAsTheyAre() {
        for (bad in listOf(ByteArray(0), byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47),
                byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0x00, 0x01))) {
            assertArrayEquals(bad, stripJpegMetadata(bad))
            assertEquals(emptyList<Int>(), jpegMetadataMarkers(bad))
        }
        // A truncated Exif segment claims more than it has: nothing is understood, nothing changes.
        val truncated = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE1.toByte(), 0x7F, 0x00, 0x01)
        assertArrayEquals(truncated, stripJpegMetadata(truncated))
    }
}
