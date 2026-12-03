import Foundation
import GRDB
import Testing
@testable import HallE

@Suite("Existing Mac library adoption")
struct LegacyLibraryAdoptionTests {
    private struct Fixture {
        let folder: URL
        let root: URL
        let database: AppDatabase
        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            root = folder.appendingPathComponent("Recordings")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            database = try AppDatabase(path: folder.appendingPathComponent("db.sqlite").path)
        }
        func capture(_ owner: String? = nil) throws -> LocalCaptureEvent {
            var event = LocalCaptureEvent(adHocTitle: "Library fixture")
            event.ownerPartition = owner
            try database.dbQueue.write { db in try event.insert(db) }
            return event
        }
        func recording(_ meeting: LocalCaptureEvent, owner: String? = nil) throws -> RecordingSession {
            var event = meeting.unifiedEvent
            event.projectId = "example-project"
            var session = RecordingSession(event: event, notePath: "Examples/Review.md")
            session.captureOwnerPartition = owner
            session.localCaptureEventID = meeting.id
            session.state = .completed
            session.transcriptStatus = .completed
            try FileManager.default.createDirectory(at: session.folderURL(in: root), withIntermediateDirectories: true)
            try session.persist(in: root)
            try Data([0, 1, 2, 3]).write(to: session.micURL(in: root))
            let transcript = Transcript(sessionID: session.id, localeUsed: "en", segments: [
                TranscriptSegment(start: 0, duration: 1, text: "Preserve the original.", track: "mic")
            ], status: .completed, source: "fixture")
            try JSONEncoder().encode(transcript).write(to: session.transcriptFileURL(in: root))
            return session
        }
    }

    @Test func confirmedAdoptionRetainsEveryByteAndProjectThroughRestartAndRetry() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let old = try f.capture()
        let session = try f.recording(old)
        let privateEvent = try f.capture("other")
        let other = try f.recording(privateEvent, owner: "other")
        let files = [session.folderURL(in: f.root).appendingPathComponent("session.json"), session.micURL(in: f.root),
                     session.transcriptFileURL(in: f.root)]
        let originals = try files.map { try Data(contentsOf: $0) }
        func visible(_ owner: String, in db: AppDatabase, recovery: Bool = false) throws -> [UUID] {
            try RecordingStore.accountSessions(in: f.root, partition: owner, database: db, forTranscription: recovery).map(\.id)
        }
        #expect(try visible("chosen", in: f.database).isEmpty)
        let selection = try LegacyLibraryAdoption.preview(root: f.root, database: f.database, partition: "chosen")
        #expect(selection.recordings == [session.id] && selection.meetings == [old.id])
        #expect(throws: AccountAgendaError.self) { try LegacyLibraryAdoption.adopt(selection, root: f.root, database: f.database, partition: "other") }
        try LegacyLibraryAdoption.adopt(selection, root: f.root, database: f.database, partition: "chosen")
        let reopened = try AppDatabase(path: f.folder.appendingPathComponent("db.sqlite").path)
        try LegacyLibraryAdoption.adopt(selection, root: f.root, database: reopened, partition: "chosen")
        #expect(try visible("chosen", in: reopened) == [session.id])
        #expect(try visible("other", in: reopened) == [other.id])
        #expect(try visible("chosen", in: reopened, recovery: true).isEmpty)
        #expect(try LegacyLibraryAdoption.preview(root: f.root, database: reopened, partition: "other").isEmpty)
        #expect(try files.map { try Data(contentsOf: $0) } == originals)
        #expect(TranscriptStore.load(session, in: f.root)?.plainText == "Preserve the original.")
        #expect(try reopened.dbQueue.read { try LocalCaptureEvent.fetchOne($0, key: old.id)?.ownerPartition } == "chosen")
        try LegacyLibraryAdoption.allowTranscription(session, database: reopened, partition: "chosen")
        #expect(try visible("chosen", in: reopened, recovery: true) == [session.id])
    }

    @Test func competingClaimsAreAtomicAndNewItemsRequireAnotherReview() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let meeting = try f.capture()
        let selected = try f.recording(meeting)
        let first = try LegacyLibraryAdoption.preview(root: f.root, database: f.database, partition: "first")
        let stale = try LegacyLibraryAdoption.preview(root: f.root, database: f.database, partition: "second")
        let later = try f.recording(f.capture())
        let laterSibling = try f.recording(meeting)
        try LegacyLibraryAdoption.adopt(first, root: f.root, database: f.database, partition: "first")
        #expect(throws: LegacyLibraryError.self) { try LegacyLibraryAdoption.adopt(stale, root: f.root, database: f.database, partition: "second") }
        let next = try LegacyLibraryAdoption.preview(root: f.root, database: f.database, partition: "second")
        #expect(next.recordings == [later.id])
        #expect(try RecordingStore.accountSessions(in: f.root, partition: "first", database: f.database).map(\.id) == [selected.id])
        let firstReview = try LegacyLibraryAdoption.preview(root: f.root, database: f.database, partition: "first")
        #expect(firstReview.recordings.contains(laterSibling.id))
    }

    @Test func ambiguousAndForeignCaptureLinksAreExcludedFromReview() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let mixed = try f.capture()
        _ = try f.recording(mixed, owner: "other")
        _ = try f.recording(mixed)
        let ambiguous = try f.capture()
        let duplicate = try f.recording(ambiguous)
        try FileManager.default.copyItem(at: duplicate.folderURL(in: f.root), to: f.root.appendingPathComponent("Duplicate"))
        let selection = try LegacyLibraryAdoption.preview(root: f.root, database: f.database, partition: "chosen")
        #expect(selection.isEmpty)
    }

    @Test func matchingAudioFromAnotherAccountCannotClaimAnUnownedOrAdoptedFile() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let capture = try f.capture()
        var original = try f.recording(capture)
        let digest = String(repeating: "e", count: 64)
        original.importedAudio = ImportedAudioSource(originalFileName: "clip.m4a", sha256: digest, importedAt: .now)
        try original.persist(in: f.root)
        let library = AccountTranscriptLibrary(root: f.root, database: { f.database })
        let meeting = AccountMeeting.draft(title: "Separate account")
        let recording = AccountRecording(id: UUID().uuidString, status: "completed", audioSha256: digest)
        for partition in ["unrelated", "another"] {
            try await library.receive("Synthetic account transcript", meeting: meeting, recording: recording, partition: partition,
                                      projectName: nil, projectSlug: nil, occurrence: nil)
            let manifest = try #require(RecordingStore.sessions(in: f.root).first(where: { $0.id == original.id }))
            #expect(manifest.accountImport == nil)
            let selection = try LegacyLibraryAdoption.preview(root: f.root, database: f.database, partition: "chosen")
            try LegacyLibraryAdoption.adopt(selection, root: f.root, database: f.database, partition: "chosen")
        }
        let mine = try RecordingStore.accountSessions(in: f.root, partition: "chosen", database: f.database)
        #expect(mine.map(\.id) == [original.id])
        #expect(TranscriptStore.load(original, in: f.root)?.plainText == "Preserve the original.")
    }
}
