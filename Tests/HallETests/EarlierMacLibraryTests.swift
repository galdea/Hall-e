import Foundation
import GRDB
import Testing
@testable import HallE

@Suite("Earlier standalone and sandbox Mac libraries")
struct EarlierMacLibraryTests {
    private struct Fixture {
        let base: URL
        let old: URL
        let live: URL
        let sourceDB: AppDatabase
        let destinationDB: AppDatabase
        var importer: EarlierMacLibrary { .init(source: old, destination: live, database: destinationDB) }
        init() throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
            old = base.appendingPathComponent("Earlier")
            live = base.appendingPathComponent("Active")
            for url in [old, live] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            sourceDB = try AppDatabase(path: old.appendingPathComponent("halle.sqlite").path)
            destinationDB = try AppDatabase(path: live.appendingPathComponent("halle.sqlite").path)
        }
        func add(_ owner: String? = nil) throws -> RecordingSession {
            var event = LocalCaptureEvent(adHocTitle: "Original capture").unifiedEvent
            event.projectId = "historical-project"
            var session = RecordingSession(event: event, notePath: "Team/Fixture.md")
            session.captureOwnerPartition = owner
            session.sharedSessionID = UUID().uuidString
            let root = old.appendingPathComponent("Recordings")
            try session.persist(in: root)
            try Data([1, 3, 4, 6]).write(to: session.micURL(in: root))
            try Data("Historical transcript fixture".utf8).write(to: session.transcriptFileURL(in: root))
            try MeetingNotesStore(directory: old.appendingPathComponent("Meeting Notes")).save("A local note", sessionID: session.id)
            return session
        }
    }

    @Test func onlyReviewedRecordingsAndNotesAppearWithOriginalBytesAndProject() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let original = try f.add()
        _ = try f.add("other")
        let accepted = try f.importer.review(partition: "mine")
        #expect(accepted.items.map(\.id) == [original.id])
        _ = try f.add()
        #expect(throws: AccountAgendaError.self) { try f.importer.copy(accepted, partition: "other") }
        try f.importer.copy(accepted, partition: "mine")
        try f.importer.copy(accepted, partition: "mine")
        let root = f.live.appendingPathComponent("Recordings")
        let copies = try RecordingStore.accountSessions(in: root, partition: "mine", database: f.destinationDB)
        let copy = try #require(copies.first)
        #expect(copies.count == 1 && copy.id == original.id && copy.folderPath == original.folderPath)
        #expect(copy.eventSnapshot?.projectId == "historical-project" && copy.sharedSessionID == original.sharedSessionID)
        let source = original.folderURL(in: f.old.appendingPathComponent("Recordings"))
        for name in ["session.json", original.micFileName, "transcript.json"] {
            #expect(try Data(contentsOf: source.appendingPathComponent(name)) == Data(contentsOf: copy.folderURL(in: root).appendingPathComponent(name)))
        }
        #expect(try MeetingNotesStore(directory: f.live.appendingPathComponent("Meeting Notes")).load(sessionID: copy.id) == "A local note")
        #expect(try RecordingStore.accountSessions(in: root, partition: "other", database: f.destinationDB).isEmpty)
        #expect(try RecordingStore.accountSessions(in: root, partition: "mine", database: f.destinationDB, forTranscription: true).isEmpty)
    }

    @Test func changedSourceAndConflictingTargetAreNeverOverwritten() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let original = try f.add()
        let review = try f.importer.review(partition: "mine")
        try Data("changed".utf8).write(to: original.micURL(in: f.old.appendingPathComponent("Recordings")))
        #expect(throws: LegacyLibraryError.self) { try f.importer.copy(review, partition: "mine") }
        let root = f.live.appendingPathComponent("Recordings")
        try original.persist(in: root)
        let bytes = Data("separate copy".utf8)
        try bytes.write(to: original.micURL(in: root))
        let blocked = try f.importer.review(partition: "mine")
        #expect(blocked.conflicts == 1 && blocked.items.isEmpty)
        #expect(try Data(contentsOf: original.micURL(in: root)) == bytes)
    }

    @Test func retryFinishesAPublishedVerifiedFolderAndKeepsItReservedForItsOwner() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let original = try f.add()
        let selection = try f.importer.review(partition: "mine")
        try f.importer.copy(selection, partition: "mine")
        // A process can stop after atomic publication but before recording its receipt.
        try f.destinationDB.dbQueue.write { db in
            try db.execute(sql: "UPDATE earlier_mac_recording SET complete = 0 WHERE sessionID = ?", arguments: [original.id.uuidString])
        }
        let reopened = try AppDatabase(path: f.live.appendingPathComponent("halle.sqlite").path)
        let restored = EarlierMacLibrary(source: f.old, destination: f.live, database: reopened)
        #expect(try restored.review(partition: "other").items.isEmpty)
        try restored.copy(restored.review(partition: "mine"), partition: "mine")
        #expect(try restored.review(partition: "mine").items.isEmpty)
        #expect(RecordingStore.sessions(in: f.live.appendingPathComponent("Recordings")).count == 1)
    }
}
