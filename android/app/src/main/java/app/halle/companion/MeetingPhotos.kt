package app.halle.companion

import android.content.ContentResolver
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.net.Uri
import java.io.ByteArrayOutputStream
import java.io.IOException

/** The longest edge an uploaded photo may have. Paper notes stay readable well below it. */
internal const val PHOTO_LONG_EDGE = 2560

/** What the service accepts for one photo, so the phone never sends what would be refused. */
internal const val PHOTO_MAX_BYTES = 4 * 1024 * 1024

/** How many photos one meeting holds; "Añadir fotos" disappears at the limit. */
internal const val PHOTOS_PER_MEETING = 50

/** Tried in order until the encoded photo fits [PHOTO_MAX_BYTES]. */
internal val PHOTO_QUALITIES = listOf(85, 75, 65)

internal data class PhotoSize(val width: Int, val height: Int)

/**
 * The size a `width` x `height` photo is re-encoded at: the long edge at most [longEdge], the aspect
 * ratio kept, and never enlarged — a photo smaller than the limit is left at its own size.
 */
internal fun photoTargetSize(width: Int, height: Int, longEdge: Int = PHOTO_LONG_EDGE): PhotoSize {
    require(width > 0 && height > 0 && longEdge > 0) { "A photo has a positive size." }
    val longest = maxOf(width, height)
    if (longest <= longEdge) return PhotoSize(width, height)
    val scale = longEdge.toDouble() / longest
    return PhotoSize(maxOf(1, Math.round(width * scale).toInt()), maxOf(1, Math.round(height * scale).toInt()))
}

/**
 * The power-of-two `inSampleSize` that decodes the smallest image still at least [longEdge] on its
 * long edge, so a 48-megapixel photo never arrives in memory whole.
 */
internal fun photoSampleSize(width: Int, height: Int, longEdge: Int = PHOTO_LONG_EDGE): Int {
    require(width > 0 && height > 0 && longEdge > 0)
    var sample = 1
    while (sample < 1 shl 10 && maxOf(width, height) / (sample * 2) >= longEdge) sample *= 2
    return sample
}

/**
 * Decodes a photo for the screen, never larger than [longEdge] on its long side. Null for bytes
 * that are not an image. Orientation is already baked in: every photo this app uploads is upright
 * and carries no Exif at all.
 */
internal fun decodeThumbnail(bytes: ByteArray, longEdge: Int): Bitmap? {
    require(longEdge > 0)
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
    val options = BitmapFactory.Options().apply {
        inSampleSize = photoSampleSize(bounds.outWidth, bounds.outHeight, longEdge)
        inPreferredConfig = Bitmap.Config.RGB_565
    }
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
}

/** The quarter-turn, clockwise, an Exif orientation asks for. Mirrored orientations rotate only. */
internal fun photoRotation(exifOrientation: Int): Int = when (exifOrientation) {
    6, 5 -> 90
    3, 4 -> 180
    8, 7 -> 270
    else -> 0
}

private fun unsigned(jpeg: ByteArray, at: Int) = jpeg[at].toInt() and 0xFF

/** APP1..APP15 (Exif, XMP, IPTC, …) and comments. APP0 is JFIF: density, no personal data. */
private fun isMetadataMarker(marker: Int) = marker in 0xE1..0xEF || marker == 0xFE

/**
 * Walks a JPEG's markers. Returns false, having visited nothing useful, when the bytes are not a
 * JPEG this code understands — callers then leave the data alone rather than corrupting it.
 */
private fun scanJpeg(jpeg: ByteArray, segment: (marker: Int, from: Int, until: Int) -> Unit): Boolean {
    if (jpeg.size < 4 || unsigned(jpeg, 0) != 0xFF || unsigned(jpeg, 1) != 0xD8) return false
    var i = 2
    while (i + 1 < jpeg.size) {
        if (unsigned(jpeg, i) != 0xFF) return false
        // Any number of 0xFF fill bytes may precede a marker.
        var at = i + 1
        while (unsigned(jpeg, at) == 0xFF && at + 1 < jpeg.size) at++
        val marker = unsigned(jpeg, at)
        when {
            // End of image, and start of scan: the entropy-coded data runs to the end.
            marker == 0xD9 -> { segment(marker, i, at + 1); return true }
            marker == 0xDA -> { segment(marker, i, jpeg.size); return true }
            marker in 0xD0..0xD8 || marker == 0x01 -> { segment(marker, i, at + 1); i = at + 1 }
            else -> {
                if (at + 2 >= jpeg.size) return false
                val length = (unsigned(jpeg, at + 1) shl 8) or unsigned(jpeg, at + 2)
                val until = at + 1 + length
                if (length < 2 || until > jpeg.size) return false
                segment(marker, i, until)
                i = until
            }
        }
    }
    return false
}

/** The metadata markers a JPEG still carries. Empty is the only acceptable answer for an upload. */
internal fun jpegMetadataMarkers(jpeg: ByteArray): List<Int> {
    val found = mutableListOf<Int>()
    scanJpeg(jpeg) { marker, _, _ -> if (isMetadataMarker(marker)) found += marker }
    return found
}

/**
 * Removes every metadata segment from a JPEG, keeping the image itself byte for byte.
 *
 * Re-encoding already drops Exif, so this is the second lock on the same door: whatever the encoder
 * on a given phone decides to write, nothing that could name a place, a camera or a person leaves
 * this device with a photo of someone's notebook.
 */
internal fun stripJpegMetadata(jpeg: ByteArray): ByteArray {
    val out = ByteArrayOutputStream(jpeg.size)
    out.write(0xFF)
    out.write(0xD8)
    val understood = scanJpeg(jpeg) { marker, from, until ->
        if (!isMetadataMarker(marker)) out.write(jpeg, from, until - from)
    }
    return if (understood) out.toByteArray() else jpeg
}

/** A photo ready to be queued: JPEG bytes and the size they actually decode at. */
internal class EncodedPhoto(val bytes: ByteArray, val width: Int, val height: Int)

/**
 * Turns whatever the photo picker or the camera handed over into the one thing this app uploads: a
 * JPEG with no metadata, no larger than [PHOTO_LONG_EDGE] on its long edge and [PHOTO_MAX_BYTES] in
 * all.
 *
 * Re-encoding is the privacy step. A photo straight from a camera carries the place it was taken,
 * the device, and often more; these are photographs of a notebook on a table, and none of that
 * belongs in someone's meeting. Dropping Exif also drops the orientation flag, so the pixels are
 * rotated first and the stored width and height are the ones a viewer will see.
 */
internal class MeetingPhotoEncoder(
    private val open: (Uri) -> java.io.InputStream?,
    private val longEdge: Int = PHOTO_LONG_EDGE,
) {
    constructor(resolver: ContentResolver, longEdge: Int = PHOTO_LONG_EDGE) :
        this({ resolver.openInputStream(it) }, longEdge)


    fun encode(source: Uri): EncodedPhoto {
        val rotation = photoRotation(readOrientation(source))
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        read(source) { BitmapFactory.decodeStream(it, null, bounds) }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) throw IOException("Not an image this phone can read")
        // Never below the point where handwriting stops being legible, and never fewer than one
        // pass however small the caller's edge already is.
        val floor = minOf(SMALLEST_EDGE, longEdge)
        var edge = longEdge
        while (edge >= floor) {
            val bitmap = render(source, bounds, rotation, edge)
            try {
                for (quality in PHOTO_QUALITIES) {
                    val bytes = compress(bitmap, quality)
                    if (bytes.size <= PHOTO_MAX_BYTES) return EncodedPhoto(bytes, bitmap.width, bitmap.height)
                }
            } finally { bitmap.recycle() }
            // Still too large at the lowest quality: a close photo of a wall of handwriting holds
            // more detail than the cap allows at this size, so halve the edge and try again.
            edge /= 2
        }
        throw IOException("This photo could not be made small enough to upload")
    }

    private fun render(source: Uri, bounds: BitmapFactory.Options, rotation: Int, edge: Int): Bitmap {
        val options = BitmapFactory.Options().apply {
            inSampleSize = photoSampleSize(bounds.outWidth, bounds.outHeight, edge)
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        val decoded = read(source) { BitmapFactory.decodeStream(it, null, options) }
            ?: throw IOException("Not an image this phone can read")
        // The target is measured on the photo as it will be seen, so a portrait photo stored
        // sideways is bounded by the edge the viewer calls long.
        val upright = if (rotation == 90 || rotation == 270) PhotoSize(decoded.height, decoded.width)
            else PhotoSize(decoded.width, decoded.height)
        val target = photoTargetSize(upright.width, upright.height, edge)
        val matrix = Matrix()
        matrix.postScale(target.width.toFloat() / upright.width, target.height.toFloat() / upright.height)
        if (rotation != 0) matrix.postRotate(rotation.toFloat())
        val out = Bitmap.createBitmap(decoded, 0, 0, decoded.width, decoded.height, matrix, true)
        if (out !== decoded) decoded.recycle()
        return out
    }

    private fun compress(bitmap: Bitmap, quality: Int): ByteArray {
        val out = ByteArrayOutputStream()
        if (!bitmap.compress(Bitmap.CompressFormat.JPEG, quality, out)) throw IOException("This photo could not be re-encoded")
        val stripped = stripJpegMetadata(out.toByteArray())
        // Belt and braces: whatever the platform encoder wrote, nothing identifying goes out.
        if (jpegMetadataMarkers(stripped).isNotEmpty()) throw IOException("This photo kept metadata that must not be uploaded")
        return stripped
    }

    /** The framework reader, not androidx: this adds no dependency, and only one tag is read. */
    @Suppress("DEPRECATION")
    private fun readOrientation(source: Uri): Int = runCatching {
        read(source) {
            android.media.ExifInterface(it).getAttributeInt(android.media.ExifInterface.TAG_ORIENTATION, 1)
        }
    }.getOrDefault(1)

    private fun <T> read(source: Uri, block: (java.io.InputStream) -> T): T =
        (open(source) ?: throw IOException("This photo could not be opened")).use(block)

    private companion object {
        /** Below this the notes stop being legible, so failing is better than sending a blur. */
        const val SMALLEST_EDGE = 640
    }
}
