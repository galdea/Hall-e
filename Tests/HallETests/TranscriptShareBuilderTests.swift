import Foundation
import Testing
@testable import HallE

/// The wiring behind Copiar transcripción, Descargar .md and Compartir… on a
/// local recording: that the document reaches the formatter with the meeting's
/// own facts, and that it still carries the screen-recording notice the three
/// exits used to carry separately (ADR 0011 D6).
@Suite(.serialized) @MainActor
struct TranscriptShareBuilderTests {
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    private func library() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func session(in root: URL, clips: [ScreenClip] = [],
                         segments: [TranscriptSegment]) throws -> RecordingSession {
        var session = RecordingSession(
            event: UnifiedEvent(dedupKey: "local:share-\(UUID().uuidString)", title: "Revisión del sitio",
                                startTs: start, endTs: start.addingTimeInterval(3600), isAllDay: false,
                                status: "confirmed", effectiveResponse: nil, meetingURL: nil, location: nil,
                                descriptionText: nil, htmlLink: nil, organizerEmail: nil,
                                attendeesJSON: #"[{"name":"Sebastián","email":"s@example.com","isSelf":false,"isOrganizer":true}]"#,
                                iCalUID: nil, winnerAccountEmail: "owner@example.com", projectId: nil,
                                projectConfidence: nil, sourcesJSON: "[]"),
            notePath: nil, sourceKind: .manual, startedAt: start)
        session.folderPath = "Accurate/share-case"
        session.endedAt = start.addingTimeInterval(1_800)
        session.state = .completed
        session.transcriptStatus = .completed
        session.screenClips = clips.isEmpty ? nil : clips
        let folder = session.folderURL(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for clip in clips {
            try Data(repeating: 0, count: Int(clip.bytes ?? 1))
                .write(to: folder.appendingPathComponent(clip.fileName))
        }
        try session.persist(in: root)
        TranscriptStore.save(Transcript(sessionID: session.id, localeUsed: "es-419", segments: segments,
                                        status: .completed, source: "deepgram"),
                             to: session, in: root)
        TranscriptReadCache.removeAll()
        return session
    }

    private let clip = ScreenClip(fileName: "screen-01-light.mp4", quality: .light,
                                  startOffsetSeconds: 754, durationSeconds: 95, bytes: 1_024,
                                  surfaceKind: .window, owningAppName: "Google Chrome")

    @Test func carriesTheMeetingsOwnFactsIntoTheMarkdown() throws {
        let root = try library()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try self.session(in: root, segments: [
            .init(start: 0, duration: 4, text: "Partimos.", track: "mic", speaker: 0)])
        let notes = MeetingNotesStore(directory: root.appendingPathComponent("notes"))
        try notes.save("Acordamos revisar el lunes.", sessionID: session.id)

        let document = try #require(TranscriptShareBuilder.document(for: session, in: root, notes: notes))
        #expect(document.title == "Revisión del sitio")
        #expect(document.date == start)
        #expect(document.duration == 1_800)          // the wall-clock span, not the last segment
        #expect(document.project == "Accurate")      // the folder it is actually filed under
        #expect(document.participants == ["Sebastián"])
        #expect(document.notes == "Acordamos revisar el lunes.")
        #expect(document.segments.count == 1)
        #expect(document.screenRecordingNotice == nil)

        let markdown = PublicUICopy.$languageOverride.withValue("es") {
            TranscriptShareFormatter.markdown(document, locale: Locale(identifier: "es_CL"),
                                              timeZone: TimeZone(identifier: "America/Santiago")!)
        }
        #expect(markdown.contains("**Duración:** 30 min"))
        #expect(markdown.contains("**Proyecto:** Accurate"))
        #expect(markdown.contains("**Participantes:** Sebastián"))
        #expect(markdown.contains("## Notas"))
    }

    /// ADR 0011 D6: what leaves the app carries the notice. The three actions
    /// replaced the old `withNotice` call, so the guarantee is re-pinned here.
    @Test func whatIsCopiedCarriesTheScreenRecordingNotice() throws {
        let root = try library()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try self.session(in: root, clips: [clip], segments: [
            .init(start: 760, duration: 4, text: "Mirando la pantalla.", track: "mic", speaker: 0)])

        let document = try #require(TranscriptShareBuilder.document(for: session, in: root))
        let markdown = PublicUICopy.$languageOverride.withValue("es") {
            TranscriptShareFormatter.markdown(document)
        }
        #expect(markdown.contains(ScreenRecordingNotice.headline))
        #expect(markdown.contains("screen-01-light.mp4"))
        // The notice names bare files; a path must never reach a shared artifact.
        #expect(!markdown.contains(root.path))
        // And it sits above the transcript, where a truncating reader still sees it.
        let notice = try #require(markdown.range(of: ScreenRecordingNotice.headline))
        let transcript = try #require(markdown.range(of: "## Transcripción"))
        #expect(notice.lowerBound < transcript.lowerBound)
        // The app's own reference to the clip never leaks either.
        #expect(!markdown.contains("Google Chrome"))
    }

    /// A transcription that completed with no segments but a meeting that has
    /// video: the notice is the only thing worth sharing, and the three actions
    /// must still have a document to hand over.
    @Test func anEmptyTranscriptWithVideoStillProducesADocument() throws {
        let root = try library()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try self.session(in: root, clips: [clip], segments: [])

        let document = try #require(TranscriptShareBuilder.document(for: session, in: root))
        #expect(document.segments.isEmpty)
        #expect(document.screenRecordingNotice != nil)
        let markdown = PublicUICopy.$languageOverride.withValue("es") {
            TranscriptShareFormatter.markdown(document)
        }
        #expect(markdown.contains("## Pantalla compartida"))
        #expect(!markdown.contains("## Transcripción"))
    }

    @Test func noTranscriptAndNoVideoHandsOverNothing() throws {
        let root = try library()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try self.session(in: root, segments: [])
        #expect(TranscriptShareBuilder.document(for: session, in: root) == nil)
    }
}
