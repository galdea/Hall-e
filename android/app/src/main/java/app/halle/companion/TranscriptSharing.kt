package app.halle.companion

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import androidx.core.content.FileProvider
import java.io.File
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.Locale

/**
 * The one renderer behind every way a transcript leaves Imba-Context on this phone:
 * Copiar transcripción, Descargar .md and Compartir…. One formatter, so the three
 * can never disagree, and so a cloud share link added later has a body to send.
 *
 * Pure: no Android types, no files, no clipboard. The same inputs always render
 * the same bytes. Nothing here renders a file path.
 *
 * The phone holds a transcript as one block of text, not as segments, so it has
 * no speaker turns to merge: the body is written under `## Transcripción` as it
 * arrived. The Mac, which decodes `transcript.json`, does the merging there.
 */
internal object TranscriptMarkdown {
    /** `13 de julio de 2026, 09:30` — the phone's copy is Spanish throughout. */
    private val STAMP: DateTimeFormatter =
        DateTimeFormatter.ofPattern("d 'de' MMMM 'de' yyyy, HH:mm", Locale.forLanguageTag("es-CL"))

    /** Every field is optional and a missing one drops out, line and all. */
    fun document(
        title: String,
        startAt: ZonedDateTime? = null,
        durationMinutes: Long? = null,
        project: String? = null,
        participants: List<String> = emptyList(),
        notes: String? = null,
        summary: String? = null,
        actionItems: List<String> = emptyList(),
        body: String,
    ): String {
        val blocks = mutableListOf("# " + heading(title))

        val facts = mutableListOf<String>()
        if (startAt != null) facts += "**Fecha:** " + STAMP.format(startAt)
        // A meeting shorter than a minute would read "0 min", which says less
        // than saying nothing: the field drops out instead.
        if (durationMinutes != null && durationMinutes > 0) facts += "**Duración:** $durationMinutes min"
        trimmed(project)?.let { facts += "**Proyecto:** " + oneLine(it) }
        val people = participants.mapNotNull { trimmed(it) }.map { oneLine(it) }
        val header = mutableListOf<String>()
        if (facts.isNotEmpty()) header += facts.joinToString(" · ")
        if (people.isNotEmpty()) header += "**Participantes:** " + people.joinToString(", ")
        if (header.isNotEmpty()) blocks += header.joinToString("\n")

        trimmed(notes)?.let { blocks += "## Notas\n\n$it" }
        val cleanSummary = trimmed(summary)
        val cleanActions = actionItems.mapNotNull { trimmed(it) }.map { oneLine(it) }
        if (cleanSummary != null || cleanActions.isNotEmpty()) {
            val summaryParts = mutableListOf("## Resumen")
            if (cleanSummary != null) summaryParts += cleanSummary
            if (cleanActions.isNotEmpty()) {
                val bullets = cleanActions.joinToString("\n") { "- [ ] $it" }
                summaryParts += if (cleanSummary != null) "### Acciones\n\n$bullets" else bullets
            }
            blocks += summaryParts.joinToString("\n\n")
        }
        trimmed(body)?.let { blocks += "## Transcripción\n\n$it" }
        return blocks.joinToString("\n\n") + "\n"
    }

    /**
     * `YYYY-MM-DD Título.md`. The date is rendered by integer arithmetic rather
     * than by a formatter, so a locale can never put a `/` in a file name.
     */
    fun fileName(title: String, startAt: ZonedDateTime? = null): String {
        val stem = sanitize(title, 120)
        val dated = if (startAt == null) stem
        else String.format(Locale.ROOT, "%04d-%02d-%02d ", startAt.year, startAt.monthValue, startAt.dayOfMonth) + stem
        return sanitize(dated, 150) + ".md"
    }

    /** A subject line for the share sheet; the title alone, never a path. */
    fun subject(title: String): String = "Transcripción · " + heading(title)

    private fun heading(title: String): String = oneLine(title).ifBlank { "Reunión" }

    /** No newline and no control character reaches a heading or a header field. */
    private fun oneLine(value: String): String =
        value.map { if (it == '\n' || it == '\r' || it.isISOControl()) ' ' else it }
            .joinToString("").trim()

    /**
     * Illegal and invisible characters out, leading dots off (they make a hidden
     * file), bounded by UTF-8 bytes without splitting a character.
     */
    private fun sanitize(raw: String, maxBytes: Int): String {
        var value = raw
            .map { if (it in "/\\:*?\"<>|" || it.isISOControl() || it in BIDI) ' ' else it }
            .joinToString("")
            .split(' ', '\t', '\n')
            .filter(String::isNotEmpty)
            .joinToString(" ")
            .trimStart('.', ' ')
            .trim()
        if (value.isEmpty()) value = "Transcripcion"
        if (value.toByteArray(Charsets.UTF_8).size <= maxBytes) return value
        val out = StringBuilder()
        var used = 0
        for (ch in value) {
            val size = ch.toString().toByteArray(Charsets.UTF_8).size
            if (used + size > maxBytes) break
            out.append(ch)
            used += size
        }
        return out.toString().trim().ifEmpty { "Transcripcion" }
    }

    /** Bidirectional controls: invisible, so they let a name read as another one. */
    private const val BIDI = "\u061C\u200E\u200F\u202A\u202B\u202C\u202D\u202E\u2066\u2067\u2068\u2069"

    private fun trimmed(value: String?): String? = value?.trim()?.ifEmpty { null }
}

/** Extracts a clean list of non-blank strings from a JSON array (strings or objects with `name`/`email`/`text`). */
internal fun extractStringList(source: org.json.JSONObject?, key: String): List<String> {
    val array = source?.optJSONArray(key) ?: return emptyList()
    return buildList {
        for (index in 0 until array.length()) {
            val item = array.opt(index)
            val value = when (item) {
                is String -> item.trim()
                is org.json.JSONObject -> item.optString("name").trim()
                    .ifEmpty { item.optString("email").trim() }
                    .ifEmpty { item.optString("text").trim() }
                else -> ""
            }
            if (value.isNotEmpty()) add(value)
        }
    }
}

/**
 * Copiar, Descargar .md and Compartir… for one transcript.
 *
 * Large private text never crosses a Binder transaction — not in an intent extra
 * and not in a saved-instance Bundle. A transcript over [SHARE_TEXT_LIMIT] is
 * staged into this app's cache and handed over as a `content://` stream instead,
 * and the document picker only ever receives the name of the staged file.
 *
 * Staged files live under `cache/transcript-exports/`, which the app's existing
 * FileProvider exposes (`res/xml/recording_file_paths.xml`).
 */
internal class TranscriptMarkdownActions(
    private val activity: Activity,
    private val message: (String) -> Unit,
) {
    private var pending: String? = null

    fun restore(state: Bundle?) { pending = state?.getString(PENDING) }

    fun save(state: Bundle) { state.putString(PENDING, pending) }

    fun copy(markdown: String) {
        val clipboard = activity.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val copied = clipboard != null && runCatching {
            clipboard.setPrimaryClip(ClipData.newPlainText("Transcripción", markdown))
        }.isSuccess
        when {
            // The clipboard crosses a Binder transaction too, so a very long
            // transcript can be refused. Name the two exits that still work.
            !copied -> message("No se pudo copiar la transcripción. Usa Descargar .md o Compartir…")
            // Android 13 and newer show their own copy confirmation; a second
            // one would just repeat it.
            Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU -> message("Copiada")
        }
    }

    /**
     * A public share link. Short enough that the clipboard can never refuse it, so it is never
     * staged to a file, and it is the URL alone: the page behind it carries the transcript.
     */
    fun copyLink(url: String) {
        val clipboard = activity.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val copied = clipboard != null && runCatching {
            clipboard.setPrimaryClip(ClipData.newPlainText("Enlace de Imba-Context", url))
        }.isSuccess
        when {
            !copied -> message("No se pudo copiar el enlace. Usa «Compartir enlace…».")
            Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU -> message("Enlace copiado")
        }
    }

    fun shareLink(url: String, subject: String) {
        val intent = Intent(Intent.ACTION_SEND).setType("text/plain")
            .putExtra(Intent.EXTRA_SUBJECT, subject).putExtra(Intent.EXTRA_TEXT, url)
        runCatching { activity.startActivity(Intent.createChooser(intent, "Compartir enlace")) }
            .onFailure { message("Android no pudo abrir el menú para compartir.") }
    }

    /**
     * Stages the Markdown into `cache/transcript-exports/<fileName>` and builds an `ACTION_SEND` intent
     * carrying the `.md` file attachment via `EXTRA_STREAM` (FileProvider URI), NEVER plain `EXTRA_TEXT`.
     */
    internal fun buildShareIntent(markdown: String, fileName: String, subject: String): Intent? {
        val staged = stage(markdown, fileName) ?: return null
        val uri = runCatching {
            FileProvider.getUriForFile(activity, "${activity.packageName}.recordings", staged)
        }.getOrNull() ?: return null
        return Intent(Intent.ACTION_SEND)
            .setType(MIME)
            .putExtra(Intent.EXTRA_SUBJECT, subject)
            .putExtra(Intent.EXTRA_STREAM, uri)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            .apply { clipData = ClipData.newUri(activity.contentResolver, fileName, uri) }
    }

    fun share(markdown: String, fileName: String, subject: String) {
        val intent = buildShareIntent(markdown, fileName, subject)
        if (intent == null) { message("No se pudo preparar el archivo .md para compartir."); return }
        runCatching { activity.startActivity(Intent.createChooser(intent, "Compartir archivo .md")) }
            .onFailure { message("Android no pudo abrir el menú para compartir.") }
    }

    fun download(markdown: String, fileName: String) {
        val staged = stage(markdown, fileName)
        if (staged == null) { message("No se pudo preparar el archivo."); return }
        pending = staged.name
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
            .setType(MIME).putExtra(Intent.EXTRA_TITLE, fileName)
        runCatching { activity.startActivityForResult(intent, REQUEST) }
            .onFailure {
                pending = null
                staged.delete()
                message("Android no pudo abrir el selector de archivos.")
            }
    }

    /** True when this result belonged to the download, handled or not. */
    fun result(code: Int, result: Int, data: Intent?): Boolean {
        if (code != REQUEST) return false
        val staged = pending?.let { File(folder(), it) }
        pending = null
        val uri = data?.data
        if (staged == null || !staged.isFile) {
            // The staged copy is gone — the process was killed before the picker
            // returned. Say so rather than failing silently.
            if (result == Activity.RESULT_OK) message("La transcripción ya no estaba preparada. Vuelve a intentarlo.")
            return true
        }
        if (result != Activity.RESULT_OK || uri?.scheme != "content") { staged.delete(); return true }
        val saved = runCatching {
            activity.contentResolver.openOutputStream(uri, "wt")?.use { out ->
                staged.inputStream().use { it.copyTo(out) }
            } ?: error("no stream")
        }.isSuccess
        staged.delete()
        message(if (saved) "Transcripción guardada." else "No se pudo guardar el archivo.")
        return true
    }

    private fun folder(): File = File(activity.cacheDir, "transcript-exports")

    /**
     * One staged copy per file name, replaced each time. Older ones are swept
     * first, so a cancelled share never leaves a transcript in the cache.
     */
    private fun stage(markdown: String, fileName: String): File? = runCatching {
        val folder = folder()
        folder.mkdirs()
        folder.listFiles()?.forEach { if (it.name != fileName) it.delete() }
        val file = File(folder, fileName)
        file.writeText(markdown, Charsets.UTF_8)
        file
    }.getOrNull()

    private companion object {
        const val REQUEST = 28942
        const val PENDING = "transcriptMarkdownPending"
        const val MIME = "text/markdown"
    }
}
