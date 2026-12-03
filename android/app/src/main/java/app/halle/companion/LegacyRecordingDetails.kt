package app.halle.companion

import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

/** These values can be reviewed without claiming a recording or processing the audio. */
internal fun legacyRecordingDetails(row: MobileMeeting, bytes: Long): String {
    val start = row.recordingStartedAtMs ?: row.createdAtMs
    val date = Instant.ofEpochMilli(start).atZone(ZoneId.systemDefault())
        .format(DateTimeFormatter.ofPattern("dd/MM/yyyy HH:mm:ss", AgendaCopy.locale))
    val duration = row.durationMs.coerceAtLeast(0)
    val seconds = duration / 1000
    val elapsed = String.format(Locale.ROOT, "%d:%02d:%02d.%03d", seconds / 3600, seconds / 60 % 60,
        seconds % 60, duration % 1000)
    return "$date · $elapsed · $bytes bytes"
}
