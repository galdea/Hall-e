package app.halle.companion

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.time.ZoneId

/**
 * The phone's half of the one shared transcript format. The Mac's formatter is
 * pinned by `TranscriptShareFormatterTests.swift`; these two must stay in step
 * on the header shape, the section order and the file name.
 */
class TranscriptMarkdownTest {
    private val zone = ZoneId.of("America/Santiago")
    private val start = Instant.parse("2026-07-13T13:30:00Z").atZone(zone)

    @Test
    fun `renders the header facts the transcript and the notes in Spanish`() {
        val markdown = TranscriptMarkdown.document(
            title = "Revisión de resultados", startAt = start, durationMinutes = 45L,
            project = "Accurate", participants = listOf("Sebastián", "ana@example.com"),
            notes = "Acordamos revisar el lunes.", body = "[00:00:00] Voz 1: Partimos.")

        assertTrue(markdown.startsWith("# Revisión de resultados\n"))
        assertTrue(markdown.contains("**Fecha:** 13 de julio de 2026, 09:30"))
        assertTrue(markdown.contains(" · **Duración:** 45 min · **Proyecto:** Accurate"))
        assertTrue(markdown.contains("**Participantes:** Sebastián, ana@example.com"))
        // Notes above the transcript, as on the Mac.
        assertTrue(markdown.indexOf("## Notas") < markdown.indexOf("## Transcripción"))
        assertTrue(markdown.contains("[00:00:00] Voz 1: Partimos."))
    }

    @Test
    fun `includes AI summary and action items in Resumen section between Notes and Transcript`() {
        val markdown = TranscriptMarkdown.document(
            title = "Comité semanal",
            startAt = start,
            durationMinutes = 30L,
            project = "Imba-Context",
            participants = listOf("Gabriel", "Camila"),
            notes = "Revisar cronograma de lanzamiento.",
            summary = "Se aprobó el lanzamiento a staging y se asignaron pruebas finales.",
            actionItems = listOf("Publicar APK de pruebas", "Verificar transcripción automática"),
            body = "[0:00:01.000–0:00:05.000 · S0] Partimos con la revisión.",
        )

        val notesIdx = markdown.indexOf("## Notas")
        val summaryIdx = markdown.indexOf("## Resumen")
        val actionsIdx = markdown.indexOf("### Acciones")
        val transcriptIdx = markdown.indexOf("## Transcripción")
        assertTrue(notesIdx in 0 until summaryIdx)
        assertTrue(summaryIdx < actionsIdx)
        assertTrue(actionsIdx < transcriptIdx)
        assertTrue(markdown.contains("- [ ] Publicar APK de pruebas"))
        assertTrue(markdown.contains("- [ ] Verificar transcripción automática"))
        assertTrue(markdown.contains("[0:00:01.000–0:00:05.000 · S0] Partimos con la revisión."))
    }

    @Test
    fun `omits every field whose data is missing`() {
        val markdown = TranscriptMarkdown.document(title = "Reunión instantánea", body = "hola")
        assertEquals("# Reunión instantánea\n\n## Transcripción\n\nhola\n", markdown)
        // A meeting under a minute says nothing rather than "0 min".
        assertFalse(TranscriptMarkdown.document(title = "T", durationMinutes = 0L, body = "x")
            .contains("**Duración:**"))
    }

    @Test
    fun `a title can neither break the document nor escape the file name`() {
        assertTrue(TranscriptMarkdown.document(title = "Dos\nlíneas", body = "x")
            .startsWith("# Dos líneas\n"))
        val name = TranscriptMarkdown.fileName("../../etc: passwd/x", start)
        assertFalse(name.contains("/"))
        assertFalse(name.contains(":"))
        assertFalse(name.startsWith("."))
        assertTrue(name.startsWith("2026-07-13 "))
        assertTrue(name.endsWith(".md"))
    }

    @Test
    fun `the file name is the date then the title and stays bounded`() {
        assertEquals("2026-07-13 Revisión de resultados.md",
            TranscriptMarkdown.fileName("Revisión de resultados", start))
        assertEquals("Sin fecha.md", TranscriptMarkdown.fileName("Sin fecha"))
        assertEquals("2026-07-13 Transcripcion.md", TranscriptMarkdown.fileName("   ", start))
        assertTrue(TranscriptMarkdown.fileName("á".repeat(400)).toByteArray(Charsets.UTF_8).size <= 153)
    }

    @Test
    fun `the share subject names the meeting and nothing else`() {
        assertEquals("Transcripción · Revisión", TranscriptMarkdown.subject("Revisión"))
        assertEquals("Transcripción · Reunión", TranscriptMarkdown.subject("   "))
    }
}
