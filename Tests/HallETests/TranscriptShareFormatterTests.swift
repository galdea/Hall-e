import Foundation
import Testing
@testable import HallE

/// Every assertion pins the language with `PublicUICopy.$languageOverride`, and
/// the locale and time zone are injected, so none of these depend on the Mac
/// the suite happens to run on.
@Suite struct TranscriptShareFormatterTests {
    private let zone = TimeZone(identifier: "America/Santiago")!
    private let spanish = Locale(identifier: "es_CL")

    private func segment(_ text: String, start: TimeInterval, duration: TimeInterval = 5,
                         speaker: Int? = nil, track: String = "mic") -> TranscriptSegment {
        TranscriptSegment(start: start, duration: duration, text: text, track: track, speaker: speaker)
    }

    private func render(_ document: TranscriptShareDocument) -> String {
        PublicUICopy.$languageOverride.withValue("es") {
            TranscriptShareFormatter.markdown(document, locale: spanish, timeZone: zone)
        }
    }

    @Test func rendersTheHeaderFactsAndTheTranscriptInSpanish() {
        let date = Date(timeIntervalSince1970: 1_784_000_000) // 2026-07-13 in Santiago
        let markdown = render(TranscriptShareDocument(
            title: "Revisión de resultados",
            date: date,
            duration: 45 * 60,
            project: "Accurate",
            participants: ["Sebastián", "ana@example.com"],
            segments: [segment("Partimos con el informe.", start: 0, speaker: 0),
                       segment("De acuerdo.", start: 12, speaker: 1)]))

        #expect(markdown.hasPrefix("# Revisión de resultados\n"))
        #expect(markdown.contains("**Fecha:** "))
        #expect(markdown.contains("**Duración:** 45 min"))
        #expect(markdown.contains("**Proyecto:** Accurate"))
        #expect(markdown.contains("**Participantes:** Sebastián, ana@example.com"))
        #expect(markdown.contains("## Transcripción"))
        #expect(markdown.contains("**Voz 1** [00:00:00]: Partimos con el informe."))
        #expect(markdown.contains("**Voz 2** [00:00:12]: De acuerdo."))
        // The facts are one line, separated by the interpunct the owner asked for.
        #expect(markdown.contains(" · **Duración:**"))
    }

    @Test func omitsEveryFieldWhoseDataIsMissing() {
        let markdown = render(TranscriptShareDocument(title: "Reunión instantánea",
                                                      segments: [segment("Hola.", start: 3)]))
        #expect(markdown.hasPrefix("# Reunión instantánea\n\n## Transcripción\n"))
        for absent in ["**Fecha:**", "**Duración:**", "**Proyecto:**", "**Participantes:**",
                       "## Notas", "## Pantalla compartida"] {
            #expect(!markdown.contains(absent))
        }
        // No diarization: the track names the voice rather than inventing one.
        #expect(markdown.contains("**Micrófono** [00:00:03]: Hola."))
    }

    @Test func mergesConsecutiveSegmentsOfTheSameSpeakerOnly() {
        let lines = PublicUICopy.$languageOverride.withValue("es") {
            TranscriptShareFormatter.lines(from: [
                segment("Primero.", start: 0, speaker: 0),
                segment("Y también esto.", start: 4, speaker: 0),
                segment("Respondo.", start: 9, speaker: 1),
                segment("Vuelvo.", start: 14, speaker: 0),
            ])
        }
        #expect(lines.count == 3)
        #expect(lines[0].text == "Primero. Y también esto.")
        #expect(lines[0].offset == 0)       // the turn starts when the first segment did
        #expect(lines[1].text == "Respondo.")
        #expect(lines[2].text == "Vuelvo.")
    }

    @Test func doesNotMergeTwoUndiarizedTracksIntoOneVoice() {
        // Both segments carry `speaker: nil`. Merging on the raw Int would make
        // the microphone and the Mac's output a single turn.
        let lines = PublicUICopy.$languageOverride.withValue("es") {
            TranscriptShareFormatter.lines(from: [
                segment("Lo que dije yo.", start: 0, track: "mic"),
                segment("Lo que dijo la otra persona.", start: 6, track: "system"),
            ])
        }
        #expect(lines.count == 2)
        #expect(lines[0].speaker == "Micrófono")
        #expect(lines[1].speaker == "Audio")
    }

    @Test func notesAndTheScreenRecordingNoticeSitAboveTheTranscript() {
        let markdown = render(TranscriptShareDocument(
            title: "Demo",
            notes: "Acordamos revisar el lunes.",
            screenRecordingNotice: ScreenRecordingNotice.block(for: [
                ScreenClip(fileName: "screen-0001-light.mp4", quality: .light,
                           startOffsetSeconds: 10, durationSeconds: 120, bytes: 2_000_000,
                           surfaceKind: .display)]),
            segments: [segment("Mostrando la pantalla.", start: 11)]))

        let screen = try! #require(markdown.range(of: "## Pantalla compartida"))
        let notes = try! #require(markdown.range(of: "## Notas"))
        let transcript = try! #require(markdown.range(of: "## Transcripción"))
        #expect(screen.lowerBound < notes.lowerBound)
        #expect(notes.lowerBound < transcript.lowerBound)
        // The notice is the one `ScreenRecordingNotice` renders, not a second
        // wording — and it names a bare file, never a path (ADR 0011 D6).
        #expect(markdown.contains(ScreenRecordingNotice.headline))
        #expect(markdown.contains("screen-0001-light.mp4"))
        #expect(!markdown.contains("/Users/"))
    }

    @Test func aTranscriptThatArrivedAsTextKeepsItsBody() {
        let markdown = render(TranscriptShareDocument(title: "Copia de mi cuenta",
                                                      body: "[00:00:00] Voz 1: texto del servicio"))
        #expect(markdown.contains("## Transcripción\n\n[00:00:00] Voz 1: texto del servicio\n"))
    }

    @Test func dropsTheTranscriptSectionWhenOnlyTheNoticeIsShareable() {
        // A transcription that completed with no segments but a meeting that
        // has video: the notice is the whole point, and an empty
        // `## Transcripción` would be noise.
        let markdown = render(TranscriptShareDocument(
            title: "Sin texto",
            screenRecordingNotice: ScreenRecordingNotice.block(for: [
                ScreenClip(fileName: "screen-0001-hd.mp4", quality: .highDefinition,
                           startOffsetSeconds: 0, durationSeconds: 60, bytes: 1,
                           surfaceKind: .window)])))
        #expect(markdown.contains("## Pantalla compartida"))
        #expect(!markdown.contains("## Transcripción"))
    }

    @Test func survivesACorruptTranscriptWithoutTrapping() {
        let markdown = render(TranscriptShareDocument(
            title: "Corrupta",
            duration: .infinity,
            segments: [segment("Sin tiempo.", start: .nan),
                       segment("Demasiado tarde.", start: 1e300, speaker: 0),
                       segment("   ", start: 5, speaker: 1)]))
        #expect(!markdown.contains("**Duración:**"))
        // No timestamp is stated where the number was not a time, and the empty
        // segment contributes no line at all.
        #expect(markdown.contains("**Micrófono**: Sin tiempo."))
        #expect(markdown.contains("**Voz 1**: Demasiado tarde."))
        #expect(!markdown.contains("**Voz 2**"))
    }

    @Test func titlesCannotBreakTheDocumentInTwo() {
        let markdown = render(TranscriptShareDocument(title: "Reunión\ncon\tsaltos",
                                                      segments: [segment("hola", start: 0)]))
        #expect(markdown.hasPrefix("# Reunión con saltos\n"))
        #expect(!markdown.hasPrefix("# Reunión\n"))
    }

    @Test func emptyTitleStillRendersAHeading() {
        let markdown = render(TranscriptShareDocument(title: "   ", segments: [segment("hola", start: 0)]))
        #expect(markdown.hasPrefix("# Reunión\n"))
    }

    @Test func englishRendersTheSameShapeInEnglish() {
        let markdown = PublicUICopy.$languageOverride.withValue("en") {
            TranscriptShareFormatter.markdown(
                TranscriptShareDocument(title: "Weekly review", project: "Accurate",
                                        segments: [TranscriptSegment(start: 0, duration: 1, text: "Hello",
                                                                     track: "mic", speaker: 2)]),
                locale: Locale(identifier: "en_US"), timeZone: zone)
        }
        #expect(markdown.contains("**Project:** Accurate"))
        #expect(markdown.contains("## Transcript"))
        #expect(markdown.contains("**Speaker 3** [00:00:00]: Hello"))
    }

    // MARK: - The file name

    @Test func fileNameIsTheDateThenTheTitle() {
        let date = Date(timeIntervalSince1970: 1_784_000_000)
        #expect(TranscriptShareFormatter.fileName(title: "Revisión de resultados", date: date, timeZone: zone)
            == "2026-07-13 Revisión de resultados.md")
    }

    @Test func fileNameRefusesPathsNewlinesAndEmptiness() {
        let date = Date(timeIntervalSince1970: 1_784_000_000)
        let slashes = TranscriptShareFormatter.fileName(title: "../../etc: passwd/x", date: date, timeZone: zone)
        #expect(!slashes.contains("/"))
        #expect(!slashes.contains(":"))
        #expect(slashes.hasPrefix("2026-07-13 "))
        #expect(slashes.hasSuffix(".md"))

        let broken = TranscriptShareFormatter.fileName(title: "Dos\nlíneas", date: date, timeZone: zone)
        #expect(broken == "2026-07-13 Dos líneas.md")

        // No title at all still yields a usable, dated, non-hidden name.
        let empty = TranscriptShareFormatter.fileName(title: "   ", date: date, timeZone: zone)
        #expect(empty == "2026-07-13 Untitled.md")
        #expect(!empty.hasPrefix("."))

        // No date: the title alone, still sanitized.
        #expect(TranscriptShareFormatter.fileName(title: "Sin fecha", date: nil) == "Sin fecha.md")
    }

    @Test func fileNameStaysWithinAFileSystemsLimit() {
        let long = String(repeating: "á", count: 400)
        let name = TranscriptShareFormatter.fileName(title: long, date: nil)
        #expect(name.utf8.count <= 153)   // 150 bytes plus ".md"
        #expect(name.hasSuffix(".md"))
    }
}
