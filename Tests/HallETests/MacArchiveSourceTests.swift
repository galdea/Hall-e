import Foundation
import Testing
@testable import HallE

@Suite("Completed transcript archive sources")
struct MacArchiveSourceTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var session = RecordingSession(event: LocalCaptureEvent(adHocTitle: "Archive fixture").unifiedEvent, notePath: nil)
        var folder: URL { session.folderURL(in: root) }

        func write(_ text: String, at path: String, id: UUID? = nil, status: TranscriptStatus = .completed) throws {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let transcript = Transcript(sessionID: id ?? session.id, localeUsed: "en", segments: [
                TranscriptSegment(start: 1, duration: 2, text: text, track: "mic")
            ], status: status, source: "fixture")
            try JSONEncoder().encode(transcript).write(to: file)
        }
    }

    @Test func completedSourceWinsEvenWhenTheManifestIsStale() throws {
        var f = Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.session.transcriptStatus = .failed
        try f.write("Previous", at: "pre-deepgram/transcript.json")
        try f.write("Current", at: "transcript.json")
        let source = try #require(MacArchiveSource.load(for: f.session, in: f.root))
        #expect(!source.recovered && source.transcript.plainText == "Current")
        try f.write(" \n ", at: "transcript.json")
        let previous = try #require(MacArchiveSource.load(for: f.session, in: f.root))
        #expect(previous.recovered && previous.transcript.plainText == "Previous")
    }

    @Test func unrelatedTranscriptsAndUnfinishedWorkStayPrivate() throws {
        let f = Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.write("Unfinished", at: "transcript.json", status: .inProgress)
        try f.write("Another recording", at: "pre-deepgram/transcript.json", id: UUID())
        try f.write("Uncommitted", at: ".staging/transcript.json")
        #expect(MacArchiveSource.load(for: f.session, in: f.root) == nil)
    }

    @Test func aMalformedOffsetOrSpeakerCannotCrashReadingAStoredTranscript() {
        let segment = TranscriptSegment(start: -Double.greatestFiniteMagnitude, duration: 1, text: "Original text", track: "mic", speaker: .max)
        let transcript = Transcript(sessionID: UUID(), localeUsed: "en", segments: [segment], status: .completed, source: "fixture")
        #expect(transcript.speakerLabeledText == "[00:00:00] Microphone: Original text")
    }

    @Test func refusesFileAndDirectorySymlinks() throws {
        let f = Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.write("Other folder", at: "other/transcript.json")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: f.folder.appendingPathComponent("transcript.json"), withDestinationURL: f.folder.appendingPathComponent("other/transcript.json"))
        try fm.createSymbolicLink(at: f.folder.appendingPathComponent("pre-deepgram"), withDestinationURL: f.folder.appendingPathComponent("other"))
        #expect(MacArchiveSource.load(for: f.session, in: f.root) == nil)
    }
}
