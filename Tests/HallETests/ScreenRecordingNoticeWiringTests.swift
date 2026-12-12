import Testing
import Foundation
@testable import HallE

/// ADR 0011 D6, slice NOTICE WIRING. Slice CORE pins *what the notice says*;
/// these pin *that it is there*, on every exit an AI could read a meeting
/// through, and that a meeting with no video is left exactly as it was.
///
/// Every test runs under its own recordings root and against real clip files,
/// because `ScreenClipStore.rebuild` only returns clips whose file exists — a
/// fixture of metadata alone would pass while the real exits rendered nothing.
///
/// The notice is advisory. Nothing here can make an AI obey it.
@Suite("Screen recording notice wiring")
struct ScreenRecordingNoticeWiringTests {

    // MARK: - transcript.json

    @Test func theNoticeIsTheFirstKeyOfTranscriptJSON() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = try box.sessionWithTwoClips()
        TranscriptStore.save(box.transcript(for: session), to: session, in: box.url)

        let data = try Data(contentsOf: session.transcriptFileURL(in: box.url))
        let text = try #require(String(data: data, encoding: .utf8))
        let opening = "{\"\(ScreenRecordingNotice.transcriptJSONKey)\":"
        #expect(text.hasPrefix(opening))

        // The point of the ordering: an agent that reads only the head of a
        // large file still sees the whole notice. Pin that as a ratio rather
        // than a byte count, so a longer transcript cannot quietly bury it.
        let offset = try #require(text.range(of: ScreenRecordingNotice.headline))
        let bytesBefore = text.distance(from: text.startIndex, to: offset.lowerBound)
        #expect(bytesBefore < 64)
        #expect(bytesBefore * 20 < text.count)
        #expect(text.contains("screen-01-light.mp4"))
        #expect(text.contains("screen-02-hd.mp4"))
    }

    @Test func transcriptJSONStillDecodesBothWays() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = try box.sessionWithTwoClips()
        let original = box.transcript(for: session)
        TranscriptStore.save(original, to: session, in: box.url)

        // Written by this build, read by this build.
        let loaded = try #require(TranscriptStore.load(session, in: box.url))
        #expect(loaded.plainText == original.plainText)
        #expect(loaded.sessionID == original.sessionID)
        #expect(loaded.status == original.status)

        // Written by a build that predates the feature: no notice key at all.
        try JSONEncoder().encode(original).write(to: session.transcriptFileURL(in: box.url))
        let old = try #require(TranscriptStore.load(session, in: box.url))
        #expect(old.plainText == original.plainText)
    }

    @Test func aMeetingWithNoVideoWritesTheSameTranscriptJSONAsBefore() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = try box.sessionWithNoClips()
        let transcript = box.transcript(for: session)
        TranscriptStore.save(transcript, to: session, in: box.url)

        // Nothing was added: the same keys and the same number of bytes as a
        // plain encode. Not the same *bytes* — `JSONEncoder`'s keyed container
        // is dictionary-backed, so two encodes of one value may order their
        // keys differently, which is exactly why the notice is spliced rather
        // than encoded.
        let written = try Data(contentsOf: session.transcriptFileURL(in: box.url))
        let plain = try JSONEncoder().encode(transcript)
        #expect(written.count == plain.count)
        let writtenKeys = try #require(JSONSerialization.jsonObject(with: written) as? [String: Any]).keys
        let plainKeys = try #require(JSONSerialization.jsonObject(with: plain) as? [String: Any]).keys
        #expect(Set(writtenKeys) == Set(plainKeys))
        #expect(!Set(writtenKeys).contains(ScreenRecordingNotice.transcriptJSONKey))

        let loaded = try #require(TranscriptStore.load(session, in: box.url))
        #expect(loaded.plainText == transcript.plainText)
    }

    @Test func reSavingAfterATranscriptionKeepsTheNotice() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = try box.sessionWithTwoClips()
        TranscriptStore.save(box.transcript(for: session), to: session, in: box.url)

        // A re-transcription loads, replaces the segments and saves again —
        // the path that would drop a notice carried as a decoded property.
        var again = try #require(TranscriptStore.load(session, in: box.url))
        again.segments = [.init(start: 0, duration: 3, text: "Otra pasada", track: "mic")]
        TranscriptStore.save(again, to: session, in: box.url)

        let text = try #require(String(data: try Data(contentsOf: session.transcriptFileURL(in: box.url)),
                                        encoding: .utf8))
        #expect(text.hasPrefix("{\"\(ScreenRecordingNotice.transcriptJSONKey)\":"))
        #expect(text.contains("Otra pasada"))
        #expect(text.components(separatedBy: ScreenRecordingNotice.transcriptJSONKey).count == 2)
    }

    // MARK: - The folder sidecar

    @Test func theSidecarIsWrittenUpdatedAndRemovedWithTheClips() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = try box.sessionWithTwoClips()
        let folder = session.folderURL(in: box.url)
        let sidecar = folder.appendingPathComponent(ScreenRecordingNotice.sidecarFileName)

        // A transcript beside the clips, so the deletion is checked against
        // both artifacts the folder holds, not just the sidecar.
        TranscriptStore.save(box.transcript(for: session), to: session, in: box.url)
        ScreenRecordingArtifacts.refreshFolderArtifacts(session: session, in: box.url)
        var text = try String(contentsOf: sidecar, encoding: .utf8)
        #expect(text.contains(ScreenRecordingNotice.headline))
        #expect(text.contains("screen-01-light.mp4"))
        #expect(text.contains("screen-02-hd.mp4"))

        // One clip deleted: neither artifact names it any more.
        try ScreenClipStore.deleteClip(named: "screen-02-hd.mp4", from: &session, in: box.url)
        ScreenRecordingArtifacts.refreshFolderArtifacts(session: session, in: box.url)
        text = try String(contentsOf: sidecar, encoding: .utf8)
        #expect(text.contains("screen-01-light.mp4"))
        #expect(!text.contains("screen-02-hd.mp4"))
        var json = try #require(String(data: try Data(contentsOf: session.transcriptFileURL(in: box.url)),
                                        encoding: .utf8))
        #expect(json.contains("screen-01-light.mp4"))
        #expect(!json.contains("screen-02-hd.mp4"))

        // The last clip deleted: the file that announced it goes too, and the
        // transcript loses the key entirely.
        try ScreenClipStore.deleteClip(named: "screen-01-light.mp4", from: &session, in: box.url)
        ScreenRecordingArtifacts.refreshFolderArtifacts(session: session, in: box.url)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
        json = try #require(String(data: try Data(contentsOf: session.transcriptFileURL(in: box.url)),
                                    encoding: .utf8))
        #expect(!json.contains(ScreenRecordingNotice.transcriptJSONKey))
        #expect(!json.contains("screen-01-light.mp4"))
        #expect(try #require(TranscriptStore.load(session, in: box.url)).plainText.contains("Esto no me gusta"))
    }

    @Test func aMeetingWithNoVideoGetsNoSidecar() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = try box.sessionWithNoClips()
        ScreenRecordingArtifacts.refreshFolderArtifacts(session: session, in: box.url)
        let sidecar = session.folderURL(in: box.url)
            .appendingPathComponent(ScreenRecordingNotice.sidecarFileName)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
    }

    @Test func theSidecarSurvivesTheFolderBeingRenamed() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = try box.sessionWithTwoClips()
        ScreenRecordingArtifacts.refreshFolderArtifacts(session: session, in: box.url)

        // What `RecordingLibrary.fileByContent` does: the whole folder moves.
        let old = session.folderURL(in: box.url)
        session.folderPath = "Sitio web/revision-del-sitio"
        let new = session.folderURL(in: box.url)
        try FileManager.default.createDirectory(at: new.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: old, to: new)

        let text = try String(contentsOf: new.appendingPathComponent(ScreenRecordingNotice.sidecarFileName),
                              encoding: .utf8)
        #expect(text.contains("screen-01-light.mp4"))
        // Bare names only: nothing in it named the old folder, so nothing in it
        // went stale when the folder moved.
        #expect(!text.contains("Unclassified"))
        #expect(!text.contains(box.url.path))
        #expect(!text.contains("/Users/"))
    }

    // MARK: - Copy transcript / Export transcript

    @Test func copyAndExportCarryTheNoticeAboveTheTranscript() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = try box.sessionWithTwoClips()
        let body = box.transcript(for: session).speakerLabeledText
        let shared = ScreenRecordingArtifacts.withNotice(
            body, clips: ScreenRecordingArtifacts.clips(for: session, in: box.url))

        let notice = try #require(shared.range(of: ScreenRecordingNotice.headline))
        let transcript = try #require(shared.range(of: "Esto no me gusta"))
        #expect(notice.lowerBound < transcript.lowerBound)
        #expect(shared.contains(ScreenRecordingNotice.englishInstruction))
        #expect(shared.contains(ScreenRecordingNotice.spanishInstruction))
    }

    @Test func copyAndExportAreUnchangedWithNoVideo() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = try box.sessionWithNoClips()
        let body = box.transcript(for: session).speakerLabeledText
        let shared = ScreenRecordingArtifacts.withNotice(
            body, clips: ScreenRecordingArtifacts.clips(for: session, in: box.url))
        #expect(shared == body)
    }

    // MARK: - Export meeting .md

    @Test func theExportedMeetingFileCarriesTheNoticeAboveMyNotes() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = try box.sessionWithTwoClips()
        let markdown = MeetingNotesStore.export(
            title: "Revisión del sitio", date: session.startedAt, notes: "Lo que escribí",
            transcript: box.transcript(for: session).speakerLabeledText,
            screenClips: ScreenRecordingArtifacts.clips(for: session, in: box.url))

        let notice = try #require(markdown.range(of: ScreenRecordingNotice.headline))
        let notes = try #require(markdown.range(of: "Lo que escribí"))
        let transcript = try #require(markdown.range(of: "Esto no me gusta"))
        #expect(notice.lowerBound < notes.lowerBound)
        #expect(notes.lowerBound < transcript.lowerBound)
    }

    @Test func theExportedMeetingFileIsUnchangedWithNoVideo() {
        let date = Date(timeIntervalSince1970: 1_796_000_000)
        let with = MeetingNotesStore.export(title: "Reunión", date: date, notes: "n",
                                            transcript: "t", screenClips: [])
        let without = MeetingNotesStore.export(title: "Reunión", date: date, notes: "n", transcript: "t")
        #expect(with == without)
        #expect(!with.contains(ScreenRecordingNotice.headline))
    }

    // MARK: - The meeting note

    @Test func theTemplateCarriesTheBlockAboveTheTranscriptAndACountKey() throws {
        for template in [NoteTemplates.meeting, NoteTemplates.call] {
            let block = try #require(template.range(of: ScreenRecordingNotice.startMarker))
            let transcript = try #require(template.range(of: "<!-- hall-e:transcript:start -->"))
            #expect(block.lowerBound < transcript.lowerBound)
            #expect(template.contains(ScreenRecordingNotice.frontMatterCountKey))
            #expect(template.contains("## \(MeetingNoteService.screenRecordingsHeading)"))
        }
    }

    @Test func aFreshNoteRendersTheCountAsZeroAndAnEmptyBlock() {
        let note = MarkdownTemplateEngine.render(NoteTemplates.meeting, ["screen_recordings": "0"])
        #expect(FrontmatterCodec.readValue(note, key: ScreenRecordingNotice.frontMatterCountKey) == "0")
        #expect(!note.contains(ScreenRecordingNotice.headline))
    }

    @Test func mergingTheBlockIntoAFreshNoteIsIdempotentAndStaysAboveTheTranscript() throws {
        let clips = try Library.sampleClips()
        let note = MarkdownTemplateEngine.render(NoteTemplates.meeting, ["screen_recordings": "0"])
        let block = try #require(ScreenRecordingNotice.block(for: clips))

        let first = MarkerBlockMerger.merge(note: note, section: ScreenRecordingNotice.markerSection,
                                            newContent: block,
                                            headingAnchor: MeetingNoteService.screenRecordingsHeading,
                                            mode: .replaceAbove(heading: "Transcript"))
        #expect(first.outcome == .mergedViaMarkers)
        let headline = try #require(first.text.range(of: ScreenRecordingNotice.headline))
        let transcript = try #require(first.text.range(of: "<!-- hall-e:transcript:start -->"))
        #expect(headline.lowerBound < transcript.lowerBound)

        let second = MarkerBlockMerger.merge(note: first.text, section: ScreenRecordingNotice.markerSection,
                                             newContent: block,
                                             headingAnchor: MeetingNoteService.screenRecordingsHeading,
                                             mode: .replaceAbove(heading: "Transcript"))
        #expect(second.outcome == .unchanged)
        #expect(second.text == first.text)
    }

    /// A note written before this feature existed has no section of ours. The
    /// block still has to land *above* the transcript, because that is what the
    /// two transcript strippers and the context truncation require.
    @Test func anExistingNoteGetsTheBlockAboveItsTranscriptWithProseUntouched() throws {
        let clips = try Library.sampleClips()
        let note = """
        ---
        type: meeting
        hall_e_event_id: "local:1"
        ---

        # Revisión

        ## Pre-meeting notes
        - lo que escribí a mano

        ## Transcript
        <!-- hall-e:transcript:start -->
        [00:00:00] Speaker 1: Esto no me gusta
        <!-- hall-e:transcript:end -->
        """
        let block = try #require(ScreenRecordingNotice.block(for: clips))
        let merged = MarkerBlockMerger.merge(note: note, section: ScreenRecordingNotice.markerSection,
                                             newContent: block,
                                             headingAnchor: MeetingNoteService.screenRecordingsHeading,
                                             mode: .replaceAbove(heading: "Transcript"))
        #expect(merged.outcome == .insertedAboveHeading)
        let headline = try #require(merged.text.range(of: ScreenRecordingNotice.headline))
        let transcript = try #require(merged.text.range(of: "## Transcript"))
        #expect(headline.lowerBound < transcript.lowerBound)
        #expect(merged.text.contains("- lo que escribí a mano"))
        // Every original line survives, in order.
        for line in note.components(separatedBy: "\n") where !line.isEmpty {
            #expect(merged.text.contains(line))
        }
    }

    @Test func anExistingNoteWithNoVideoIsLeftByteIdentical() {
        let note = "# Revisión\n\n## Transcript\n<!-- hall-e:transcript:start -->\n<!-- hall-e:transcript:end -->"
        let merged = MarkerBlockMerger.merge(note: note, section: ScreenRecordingNotice.markerSection,
                                             newContent: ScreenRecordingNotice.block(for: []) ?? "",
                                             headingAnchor: MeetingNoteService.screenRecordingsHeading,
                                             mode: .replaceAbove(heading: "Transcript"))
        #expect(merged.outcome == .unchanged)
        #expect(merged.text == note)
    }

    @Test func theFrontMatterCountIsTheBackstopWhenTheBodyIsCut() throws {
        let clips = try Library.sampleClips()
        let note = FrontmatterCodec.updateValue(
            MarkdownTemplateEngine.render(NoteTemplates.meeting, ["screen_recordings": "0"]),
            key: ScreenRecordingNotice.frontMatterCountKey,
            value: String(ScreenRecordingNotice.count(for: clips)))
        #expect(FrontmatterCodec.readValue(note, key: ScreenRecordingNotice.frontMatterCountKey) == "2")
        // Front matter is at the top of the file, so even a brutal prefix keeps it.
        #expect(String(note.prefix(400)).contains(ScreenRecordingNotice.frontMatterCountKey))
    }

    // MARK: - The meeting note, through the real writer

    @Test func theNoteServiceWritesTheBlockAndTheCountAndNeverCreatesAMissingNote() throws {
        let vault = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-screen-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: vault) }
        let config = ObsidianVaultConfig(vaultPath: vault.path, bookmarkData: nil, subfolderName: "Imba-Context")
        let service = MeetingNoteService(config: config, vaultURL: vault)

        // A note written before this feature existed: no section of ours.
        let relative = "Imba-Context/Meetings/Revisión.md"
        let url = vault.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let original = """
        ---
        type: meeting
        hall_e_event_id: "local:1"
        ---

        # Revisión

        ## Pre-meeting notes
        - lo que escribí a mano

        ## Transcript
        <!-- hall-e:transcript:start -->
        [00:12:40] Speaker 1: Esto no me gusta
        <!-- hall-e:transcript:end -->
        """
        try Data(original.utf8).write(to: url)

        try service.updateScreenRecordings(notePath: relative, clips: try Library.sampleClips())
        var content = try String(contentsOf: url, encoding: .utf8)
        let headline = try #require(content.range(of: ScreenRecordingNotice.headline))
        let transcript = try #require(content.range(of: "## Transcript"))
        #expect(headline.lowerBound < transcript.lowerBound)
        #expect(content.contains("- lo que escribí a mano"))
        #expect(FrontmatterCodec.readValue(content, key: ScreenRecordingNotice.frontMatterCountKey) == "2")

        // Every clip deleted: the block empties and the count says so.
        try service.updateScreenRecordings(notePath: relative, clips: [])
        content = try String(contentsOf: url, encoding: .utf8)
        #expect(!content.contains(ScreenRecordingNotice.headline))
        #expect(!content.contains("screen-01-light.mp4"))
        #expect(FrontmatterCodec.readValue(content, key: ScreenRecordingNotice.frontMatterCountKey) == "0")
        #expect(content.contains("- lo que escribí a mano"))

        // A stale `notePath` — the user deleted or moved the note — must not
        // put a stub back in their vault.
        let missing = "Imba-Context/Meetings/Borrada.md"
        try service.updateScreenRecordings(notePath: missing, clips: try Library.sampleClips())
        #expect(!FileManager.default.fileExists(atPath: vault.appendingPathComponent(missing).path))
    }

    // MARK: - The project context builders

    @Test func theContextPackKeepsTheNoticeThroughStrippingAndTruncation() throws {
        let project = Project(id: "p1", name: "Sitio", aliases: [])
        let document = try Library.noteDocument(project: project)
        let markdown = ProjectContextService().markdown(project: project, documents: [document],
                                                        actions: [], includeTranscripts: false)
        #expect(markdown.contains(ScreenRecordingNotice.headline))
        #expect(markdown.contains("screen-01-light.mp4"))
        // The default strips transcripts; the notice is not one.
        #expect(!markdown.contains("Esto no me gusta"))
        #expect(!markdown.contains("/Users/"))
    }

    @Test func theAssistantContextKeepsTheNoticeThroughStrippingAndTruncation() throws {
        let project = Project(id: "p1", name: "Sitio", aliases: [])
        let document = try Library.noteDocument(project: project)
        let context = ProjectKnowledgeContextBuilder().build(
            project: project, vaultDocuments: [document], actions: [], meetings: [],
            sources: [], sourceDocuments: [], includeRawTranscripts: false,
            includeExternalContent: false)
        #expect(context.markdown.contains(ScreenRecordingNotice.headline))
        #expect(context.markdown.contains("screen-02-hd.mp4"))
        #expect(!context.markdown.contains("Esto no me gusta"))
        #expect(!context.markdown.contains("/Users/"))
    }

    @Test func aProjectNoteWithNoVideoIsUnaffectedByTheHoist() {
        let body = "# One\nUser-authored objective.\n<!-- hall-e:transcript:start -->\nx\n<!-- hall-e:transcript:end -->"
        #expect(ScreenRecordingArtifacts.noticeFirst(in: body) == body)
        #expect(!ScreenRecordingArtifacts.containsNotice(body))
    }

    /// Every note made from the template carries an *empty* marker pair. The
    /// hoist must not treat that as a notice — it would move an empty block
    /// above the front matter of every no-video meeting in the vault.
    @Test func anEmptyMarkerPairIsNotANoticeAndIsNeverHoisted() {
        let project = Project(id: "p1", name: "Sitio", aliases: [])
        let body = MarkdownTemplateEngine.render(NoteTemplates.meeting,
                                                  ["screen_recordings": "0", "title": "Revisión"])
        #expect(body.contains(ScreenRecordingNotice.startMarker))
        #expect(!ScreenRecordingArtifacts.containsNotice(body))
        #expect(ScreenRecordingArtifacts.noticeFirst(in: body) == body)

        let document = VaultDocument(path: "Projects/Sitio/Sin video.md", title: "Sin video",
                                     type: "meeting", project: project.name, eventId: "local:2",
                                     contentHash: "h", modifiedAt: Date(timeIntervalSince1970: 1_796_000_000),
                                     body: body)
        let markdown = ProjectContextService().markdown(project: project, documents: [document],
                                                        actions: [], includeTranscripts: false)
        #expect(markdown.contains("## Screen recordings\n<!-- hall-e:screen-recordings:start -->"))
        #expect(!markdown.contains(ScreenRecordingNotice.headline))
    }

    // MARK: - Where the notice must NOT go

    /// ADR 0011 §7's deliberate "no" rows. `plainText` and `speakerLabeledText`
    /// feed the language model, the on-screen reader and the account upload;
    /// adding the notice to them would ship a file name to a server and invite
    /// a summary about a video nobody looked at.
    @Test func theTranscriptTextItselfNeverCarriesTheNotice() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = try box.sessionWithTwoClips()
        TranscriptStore.save(box.transcript(for: session), to: session, in: box.url)
        let loaded = try #require(TranscriptStore.load(session, in: box.url))

        #expect(!loaded.plainText.contains(ScreenRecordingNotice.headline))
        #expect(!loaded.plainText.contains("screen-01-light.mp4"))
        #expect(!loaded.speakerLabeledText.contains(ScreenRecordingNotice.headline))
        #expect(!loaded.speakerLabeledText.contains("screen-01-light.mp4"))

        // The account import copies `speakerLabeledText` verbatim, so the same
        // guarantee has to hold there.
        let uploaded = try AccountTranscriptImportPolicy.copy(plainText: loaded.plainText,
                                                              speakerLabeledText: loaded.speakerLabeledText)
        #expect(!uploaded.contains("screen-01-light.mp4"))
    }

    // MARK: - What must never appear

    @Test func noArtifactCarriesAPathAWindowTitleOrTheOwningApp() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = try box.sessionWithTwoClips()
        TranscriptStore.save(box.transcript(for: session), to: session, in: box.url)
        ScreenRecordingArtifacts.refreshFolderArtifacts(session: session, in: box.url)
        let clips = ScreenRecordingArtifacts.clips(for: session, in: box.url)

        var artifacts: [String] = [
            try String(contentsOf: session.folderURL(in: box.url)
                .appendingPathComponent(ScreenRecordingNotice.sidecarFileName), encoding: .utf8),
            try String(contentsOf: session.transcriptFileURL(in: box.url), encoding: .utf8),
            ScreenRecordingArtifacts.withNotice("cuerpo", clips: clips),
            MeetingNotesStore.export(title: "Revisión", date: session.startedAt, notes: "n",
                                      transcript: "t", screenClips: clips),
        ]
        artifacts.append(try #require(ScreenRecordingNotice.block(for: clips)))

        for artifact in artifacts {
            #expect(!artifact.contains("/Users/"))
            #expect(!artifact.contains(box.url.path))
            // The one field that is OS-supplied free text is stored and never rendered.
            #expect(!artifact.contains("Google Chrome"))
            #expect(!artifact.contains("Cotización final — Cliente"))
        }
    }
}

/// A recordings root of its own, with real clip files: `ScreenClipStore.rebuild`
/// reconciles against the folder, so metadata alone would render nothing.
private struct Library {
    let url: URL
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-screen-wiring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: url) }

    /// The owner's own story: two clips of a client pointing at a website.
    /// `owningAppName` is set deliberately — it must never reach an artifact.
    static func sampleClips() throws -> [ScreenClip] {
        [
            ScreenClip(fileName: "screen-01-light.mp4", quality: .light, startOffsetSeconds: 754,
                       durationSeconds: 95, bytes: 1_024, surfaceKind: .window,
                       owningAppName: "Google Chrome"),
            ScreenClip(fileName: "screen-02-hd.mp4", quality: .highDefinition, startOffsetSeconds: 3_605,
                       durationSeconds: 120, bytes: 2_048, surfaceKind: .display,
                       owningAppName: "Google Chrome"),
        ]
    }

    func sessionWithTwoClips() throws -> RecordingSession {
        var session = makeSession()
        session.screenClips = try Self.sampleClips()
        let folder = session.folderURL(in: url)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for clip in session.screenClips ?? [] {
            try Data(repeating: 0, count: Int(clip.bytes ?? 0))
                .write(to: folder.appendingPathComponent(clip.fileName))
        }
        try session.persist(in: url)
        return session
    }

    func sessionWithNoClips() throws -> RecordingSession {
        let session = makeSession()
        try FileManager.default.createDirectory(at: session.folderURL(in: url),
                                                withIntermediateDirectories: true)
        try session.persist(in: url)
        return session
    }

    func transcript(for session: RecordingSession) -> Transcript {
        Transcript(sessionID: session.id, localeUsed: "es-419",
                   segments: [.init(start: 760, duration: 4, text: "Esto no me gusta", track: "mic", speaker: 0)],
                   status: .completed, source: "deepgram")
    }

    /// A vault note the way the pipeline leaves one: the block above the
    /// transcript, and more than 12,000 characters of user prose between the
    /// two, so both builders' truncation is actually exercised.
    static func noteDocument(project: Project) throws -> VaultDocument {
        let block = try #require(ScreenRecordingNotice.markerBlock(for: sampleClips()))
        let body = """
        ---
        type: meeting
        \(ScreenRecordingNotice.frontMatterCountKey): "2"
        ---

        # Revisión del sitio

        ## Screen recordings
        \(block)

        ## Pre-meeting notes
        \(String(repeating: "Notas largas del cliente. ", count: 900))

        ## Transcript
        <!-- hall-e:transcript:start -->
        [00:12:40] Speaker 1: Esto no me gusta
        <!-- hall-e:transcript:end -->
        """
        #expect(body.count > 12_000)
        return VaultDocument(path: "Projects/Sitio/Revision.md", title: "Revisión del sitio",
                             type: "meeting", project: project.name, eventId: "local:1",
                             contentHash: "h", modifiedAt: Date(timeIntervalSince1970: 1_796_000_000),
                             body: body)
    }

    private func makeSession() -> RecordingSession {
        var session = RecordingSession(event: event(), notePath: nil, sourceKind: .manual, startedAt: start)
        session.folderPath = "Unclassified/screen-wiring"
        session.micStartedAt = start
        session.endedAt = start.addingTimeInterval(1_800)
        session.state = .completed
        session.transcriptStatus = .completed
        return session
    }

    private func event() -> UnifiedEvent {
        UnifiedEvent(dedupKey: "local:screen-wiring", title: "Revisión del sitio", startTs: start,
                     endTs: start.addingTimeInterval(3600), isAllDay: false, status: "confirmed",
                     effectiveResponse: nil, meetingURL: nil, location: nil, descriptionText: nil,
                     htmlLink: nil, organizerEmail: nil, attendeesJSON: nil, iCalUID: nil,
                     winnerAccountEmail: "owner@example.com", projectId: nil,
                     projectConfidence: nil, sourcesJSON: "[]")
    }
}
