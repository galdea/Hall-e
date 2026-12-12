import Foundation
import AVFoundation
import Testing
import GRDB
@testable import HallE

/// Every test works in its own temporary directory: a synthetic source folder
/// and a separate recordings root. Nothing here reads or writes Application
/// Support, the Keychain or the network, and no real provider is called.
@Suite("Audio file import")
struct AudioImportTests {
    final class Sandbox {
        let base: URL
        let sources: URL
        let library: URL

        init() throws {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("halle-import-tests-\(UUID().uuidString)", isDirectory: true)
            sources = base.appendingPathComponent("Phone export", isDirectory: true)
            library = base.appendingPathComponent("Recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        /// A mono sine tone. WAV/CAF are 16-bit PCM; M4A is AAC.
        @discardableResult
        func tone(_ name: String, seconds: Double = 1.5, frequency: Double = 440) throws -> URL {
            let url = sources.appendingPathComponent(name)
            let rate = 16_000.0
            let settings: [String: Any]
            switch url.pathExtension.lowercased() {
            case "m4a":
                settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1]
            default:
                settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
            }
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let frames = AVAudioFrameCount(seconds * rate)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            let samples = buffer.floatChannelData![0]
            for i in 0..<Int(frames) { samples[i] = Float(0.3 * sin(2 * .pi * frequency * Double(i) / rate)) }
            do {
                let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                           interleaved: false)
                try file.write(from: buffer)
            }
            return url
        }

        func write(_ text: String, to name: String) throws -> URL {
            let url = sources.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }

        /// A symbolic link inside `sources`. `target` is used verbatim, so a
        /// relative path stays relative.
        func link(_ name: String, to target: String) throws -> URL {
            let url = sources.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
            return url
        }

        func mode(of url: URL) throws -> UInt16 {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        }

        func isSymbolicLink(_ url: URL) -> Bool {
            AudioImporter.fileType(at: url) == .typeSymbolicLink
        }

        /// A library folder as a crashed import leaves it: audio, this
        /// importer's marker, and no `session.json`.
        @discardableResult
        func orphan(project: String, folder: String, marked: Bool = true,
                    markerAge: TimeInterval = 0, session: Bool = false) throws -> URL {
            let url = library.appendingPathComponent(project, isDirectory: true)
                .appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: url.appendingPathComponent("audio.wav"))
            if session { try Data("{}".utf8).write(to: url.appendingPathComponent("session.json")) }
            if marked {
                let marker = url.appendingPathComponent(AudioImporter.markerName)
                try Data().write(to: marker)
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-markerAge)],
                                                      ofItemAtPath: marker.path)
            }
            return url
        }

        /// Converts a file already in `sources` with a command-line tool.
        /// Returns nil when the tool is missing or failed, so the caller can
        /// skip rather than report a false failure.
        func convert(_ name: String, with tool: String, arguments: [String]) -> URL? {
            guard FileManager.default.isExecutableFile(atPath: tool) else { return nil }
            let output = sources.appendingPathComponent(name)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments + [output.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  FileManager.default.fileExists(atPath: output.path) else { return nil }
            return output
        }

        func importer(projects: [Project] = []) -> AudioImporter {
            AudioImporter(recordingsRoot: library, projects: projects,
                          existingSessions: RecordingStore.sessions(in: library),
                          accountEmail: "owner@example.com",
                          now: { Date(timeIntervalSince1970: 1_800_000_000) })
        }

        func sessions() -> [RecordingSession] { RecordingStore.sessions(in: library) }
    }

    private static let accurate = Project(id: "accurate", name: "Accurate", aliases: [])
    private static let vina = Project(id: "vina-cousino-macul", name: "Viña Cousiño Macul",
                                      aliases: [ProjectAlias("VCM", .projectName, .strong)])

    // MARK: - Session creation

    @Test func createsALibrarySessionFromASyntheticFile() async throws {
        let box = try Sandbox()
        let source = try box.tone("Team sync.wav", seconds: 2)
        let created = Date(timeIntervalSince1970: 1_790_000_000)
        try FileManager.default.setAttributes([.creationDate: created, .modificationDate: created],
                                              ofItemAtPath: source.path)
        let sourceBytes = try Data(contentsOf: source)

        var importer = box.importer()
        let report = await importer.importFiles([source])

        #expect(report.imported.count == 1)
        #expect(report.duplicates.isEmpty && report.unsupported.isEmpty && report.failed.isEmpty)
        let sessions = box.sessions()
        try #require(sessions.count == 1)
        let session = sessions[0]
        let digest = try AudioImporter.sha256(of: source)

        #expect(session.id == report.imported[0].sessionID)
        #expect(session.eventTitle == "Team sync")
        #expect(session.eventDedupKey == "import:\(digest)")
        #expect(session.sourceKind == .manual)
        #expect(session.state == .completed)
        #expect(session.isFinished)
        #expect(session.startedAt == created)
        #expect(abs((session.endedAt ?? created).timeIntervalSince(created) - 2) < 0.05)
        #expect(session.micFileName == "audio.wav")
        #expect(session.systemAudioFileName == nil && session.playbackFileName == nil)
        #expect(session.notePath == nil)
        #expect(session.folderPath?.hasPrefix("\(RecordingFolderName.unclassifiedProject)/") == true)
        #expect(session.slug.hasPrefix(HalleDate.day(created)))
        #expect(session.transcriptionJob?.status == .queued)
        #expect(session.transcriptionJob?.allowTranscriptTextAI == nil)
        #expect(session.transcriptStatus == .pending)
        #expect(session.eventSnapshot?.dedupKey == session.eventDedupKey)
        #expect(session.eventSnapshot?.projectId == nil)
        #expect(session.importedAudio == ImportedAudioSource(
            originalFileName: "Team sync.wav", sha256: digest, importedAt: Date(timeIntervalSince1970: 1_800_000_000),
            libraryOriginalFileName: nil, requestedProject: nil, usedSidecar: nil))

        // A copy, never a move: the source is still there, byte for byte.
        let libraryAudio = session.folderURL(in: box.library).appendingPathComponent(session.micFileName)
        #expect(try Data(contentsOf: libraryAudio) == sourceBytes)
        #expect(try Data(contentsOf: source) == sourceBytes)
        let contents = try FileManager.default.contentsOfDirectory(atPath: session.folderURL(in: box.library).path)
        #expect(Set(contents) == ["audio.wav", "session.json"])
    }

    @Test func convertsFormatsTheChunkerCannotRepackageAndKeepsTheOriginal() async throws {
        let box = try Sandbox()
        let source = try box.tone("Voice memo.caf", seconds: 1)
        var importer = box.importer()
        let report = await importer.importFiles([source])
        #expect(report.imported.count == 1)

        let session = try #require(box.sessions().first)
        let folder = session.folderURL(in: box.library)
        #expect(session.micFileName == "audio.m4a")
        #expect(session.importedAudio?.libraryOriginalFileName == "original.caf")
        #expect(try AudioImporter.sha256(of: folder.appendingPathComponent("original.caf"))
                == AudioImporter.sha256(of: source))
        let converted = await AudioImporter.probe(folder.appendingPathComponent("audio.m4a"))
        #expect(converted.hasAudio && !converted.hasVideo && converted.duration > 0.5)
    }

    @Test func importsAnM4AWithoutConverting() async throws {
        let box = try Sandbox()
        let source = try box.tone("Llamada.m4a", seconds: 1)
        var importer = box.importer()
        _ = await importer.importFiles([source])
        let session = try #require(box.sessions().first)
        #expect(session.micFileName == "audio.m4a")
        #expect(session.importedAudio?.libraryOriginalFileName == nil)
    }

    // MARK: - Sidecar

    @Test func parsesSidecarFields() throws {
        let sidecar = try AudioImportSidecar.parse(Data("""
            {"title": "  Revisión de resultados ", "startedAt": "2026-11-20T14:05:00-03:00", "project": "Accurate"}
            """.utf8))
        #expect(sidecar.title == "Revisión de resultados")
        #expect(sidecar.project == "Accurate")
        #expect(sidecar.startedAt == Date(timeIntervalSince1970: 1_795_194_300))

        let fractional = try AudioImportSidecar.parse(Data(#"{"startedAt": "2026-11-20T17:05:00.250Z"}"#.utf8))
        #expect(fractional.startedAt == Date(timeIntervalSince1970: 1_795_194_300.25))
        #expect(fractional.title == nil && fractional.project == nil)

        let empty = try AudioImportSidecar.parse(Data(#"{"title": "", "project": null}"#.utf8))
        #expect(empty == AudioImportSidecar(title: nil, startedAt: nil, project: nil))

        #expect(throws: AudioImportSidecar.ParseError.invalidDate("yesterday")) {
            try AudioImportSidecar.parse(Data(#"{"startedAt": "yesterday"}"#.utf8))
        }
        #expect(throws: AudioImportSidecar.ParseError.wrongType("title")) {
            try AudioImportSidecar.parse(Data(#"{"title": 42}"#.utf8))
        }
        #expect(throws: AudioImportSidecar.ParseError.notAnObject) {
            try AudioImportSidecar.parse(Data("[1, 2]".utf8))
        }
    }

    @Test func findsTheSidecarUnderEitherName() throws {
        let box = try Sandbox()
        let audio = box.sources.appendingPathComponent("meeting.m4a")
        #expect(AudioImportSidecar.candidates(for: audio).map(\.lastPathComponent)
                == ["meeting.m4a.halle.json", "meeting.halle.json"])
        #expect(try AudioImportSidecar.load(for: audio) == nil)

        _ = try box.write(#"{"title": "Stem"}"#, to: "meeting.halle.json")
        #expect(try AudioImportSidecar.load(for: audio)?.sidecar.title == "Stem")
        _ = try box.write(#"{"title": "Full"}"#, to: "meeting.m4a.halle.json")
        #expect(try AudioImportSidecar.load(for: audio)?.sidecar.title == "Full")
    }

    @Test func matchesProjectsIgnoringCaseAndDiacritics() {
        let archived = Project(id: "old", name: "Old Client", aliases: [], isArchived: true)
        let twin = Project(id: "accurate-2", name: "ACCURATE", aliases: [])
        let projects = [Self.accurate, Self.vina, archived]

        #expect(AudioImportProjectMatcher.match("vina cousino MACUL", in: projects)
                == .matched(id: "vina-cousino-macul", name: "Viña Cousiño Macul"))
        #expect(AudioImportProjectMatcher.match("vcm", in: projects)
                == .matched(id: "vina-cousino-macul", name: "Viña Cousiño Macul"))
        #expect(AudioImportProjectMatcher.match(" accurate ", in: projects) == .matched(id: "accurate", name: "Accurate"))
        #expect(AudioImportProjectMatcher.match("Nonexistent", in: projects) == .notFound)
        #expect(AudioImportProjectMatcher.match("old client", in: projects) == .archived("Old Client"))
        #expect(AudioImportProjectMatcher.match("Accurate", in: projects + [twin]) == .ambiguous(["ACCURATE", "Accurate"]))
        #expect(AudioImportProjectMatcher.match("   ", in: projects) == .notFound)
    }

    @Test func appliesTheSidecarAndFilesUnderTheMatchedProject() async throws {
        let box = try Sandbox()
        let source = try box.tone("REC_0001.wav")
        _ = try box.write("""
            {"title": "Revisión trimestral", "startedAt": "2026-11-20T17:05:00Z", "project": "viña cousiño macul"}
            """, to: "REC_0001.wav.halle.json")
        var importer = box.importer(projects: [Self.accurate, Self.vina])
        let report = await importer.importFiles([source])

        let item = try #require(report.imported.first)
        #expect(item.title == "Revisión trimestral")
        #expect(item.projectID == "vina-cousino-macul")
        #expect(item.projectName == "Viña Cousiño Macul")
        #expect(item.projectProblem == nil)
        let session = try #require(box.sessions().first)
        #expect(session.eventTitle == "Revisión trimestral")
        #expect(session.startedAt == Date(timeIntervalSince1970: 1_795_194_300))
        #expect(session.eventSnapshot?.projectId == "Viña Cousiño Macul")
        #expect(session.folderPath?.hasPrefix("\(RecordingFolderName.projectFolder("Viña Cousiño Macul"))/") == true)
        #expect(session.importedAudio?.usedSidecar == true)
        #expect(session.importedAudio?.requestedProject == "viña cousiño macul")
        #expect(RecordingProjectResolver.project(for: session, knownProjects: ["Viña Cousiño Macul"]) == "Viña Cousiño Macul")
    }

    @Test func aSidecarSelectedWithItsAudioIsUsedAndNotCounted() async throws {
        let box = try Sandbox()
        let source = try box.tone("memo.wav")
        let sidecar = try box.write(#"{"title": "Desde el teléfono"}"#, to: "memo.wav.halle.json")
        var importer = box.importer()
        let report = await importer.importFiles([sidecar, source])
        #expect(report.imported.map(\.title) == ["Desde el teléfono"])
        #expect(report.unsupported.isEmpty && report.failed.isEmpty && report.duplicates.isEmpty)
    }

    @Test func leavesAnUnknownProjectUnassignedAndSaysSo() async throws {
        let box = try Sandbox()
        let source = try box.tone("call.wav")
        _ = try box.write(#"{"project": "Proyecto Fantasma"}"#, to: "call.halle.json")
        var importer = box.importer(projects: [Self.accurate])
        let report = await importer.importFiles([source])

        let item = try #require(report.imported.first)
        #expect(item.projectID == nil && item.projectName == nil)
        #expect(item.projectProblem?.contains("Proyecto Fantasma") == true)
        let session = try #require(box.sessions().first)
        #expect(session.eventSnapshot?.projectId == nil)
        #expect(session.folderPath?.hasPrefix("\(RecordingFolderName.unclassifiedProject)/") == true)
        #expect(session.importedAudio?.requestedProject == "Proyecto Fantasma")
    }

    @MainActor
    @Test func assignsTheMatchedProjectThroughTheAssignmentStore() async throws {
        let box = try Sandbox()
        let source = try box.tone("standup.wav")
        _ = try box.write(#"{"project": "ACCURATE"}"#, to: "standup.wav.halle.json")
        var importer = box.importer(projects: [Self.accurate])
        var report = await importer.importFiles([source])

        let database = try AppDatabase(inMemory: true)
        let aliases = AliasStore(fileURL: box.base.appendingPathComponent("aliases.json"), seed: [Self.accurate])
        var refreshes = 0
        let store = ProjectAssignmentStore(database: database, aliasStore: aliases, didAssign: { refreshes += 1 })
        await AudioImportCenter.assignProjects(&report, sessions: importer.existingSessions, store: store)

        let session = try #require(box.sessions().first)
        let row = try await database.dbQueue.read { try EventProjectAssignment.fetchOne($0, key: session.eventDedupKey) }
        #expect(row?.projectId == "accurate")
        #expect(report.imported.first?.projectProblem == nil)
        #expect(refreshes == 1)
        let decisions = try await database.dbQueue.read { try LocalProjectDecisions.read($0) }
        let projection = WorkspaceProjectMeetings(agenda: [], recordings: [session.eventDedupKey: session],
                                                  decisions: decisions, projects: [Self.accurate])
        #expect(projection.recordingProjectNames[session.id] == "Accurate")
        #expect(projection.archived["accurate"]?.map(\.id) == [session.id])
    }

    @MainActor
    @Test func reportsAProjectThatDisappearedBeforeAssignment() async throws {
        let box = try Sandbox()
        let source = try box.tone("gone.wav")
        _ = try box.write(#"{"project": "Accurate"}"#, to: "gone.halle.json")
        var importer = box.importer(projects: [Self.accurate])
        var report = await importer.importFiles([source])

        let database = try AppDatabase(inMemory: true)
        let aliases = AliasStore(fileURL: box.base.appendingPathComponent("aliases.json"), seed: [])
        let store = ProjectAssignmentStore(database: database, aliasStore: aliases, didAssign: {})
        await AudioImportCenter.assignProjects(&report, sessions: importer.existingSessions, store: store)
        #expect(report.imported.first?.projectID == nil)
        #expect(report.imported.first?.projectProblem != nil)
        #expect(try await database.dbQueue.read { try EventProjectAssignment.fetchCount($0) } == 0)
    }

    // MARK: - Duplicates

    @Test func importingTheSameAudioTwiceDoesNotDuplicate() async throws {
        let box = try Sandbox()
        let source = try box.tone("same.wav")
        let renamedCopy = box.sources.appendingPathComponent("same (copy).wav")
        try FileManager.default.copyItem(at: source, to: renamedCopy)

        var first = box.importer()
        let report = await first.importFiles([source, renamedCopy, source])
        #expect(report.imported.count == 1)
        #expect(report.duplicates.count == 2)
        #expect(report.duplicates.allSatisfy { $0.reason.contains("same") })

        var second = box.importer()
        let again = await second.importFiles([source])
        #expect(again.imported.isEmpty)
        #expect(again.duplicates.map(\.fileName) == ["same.wav"])
        #expect(box.sessions().count == 1)
    }

    @Test func recognisesADuplicateEvenIfAnOlderBuildDroppedTheImportField() async throws {
        let box = try Sandbox()
        let source = try box.tone("resaved.wav")
        var importer = box.importer()
        _ = await importer.importFiles([source])
        var session = try #require(box.sessions().first)
        session.importedAudio = nil       // what re-saving with a pre-import build does
        try session.persist(in: box.library)

        var again = box.importer()
        let report = await again.importFiles([source])
        #expect(report.imported.isEmpty && report.duplicates.count == 1)
    }

    // MARK: - Unsupported and failed

    @Test func reportsUnsupportedFilesAndWritesNothingForThem() async throws {
        let box = try Sandbox()
        let text = try box.write("not audio", to: "notes.txt")
        let fake = try box.write("definitely not AAC", to: "broken.m4a")
        let sidecar = try box.write(#"{"title": "x"}"#, to: "orphan.halle.json")
        let folder = box.sources.appendingPathComponent("Folder.m4a", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var importer = box.importer()
        let report = await importer.importFiles([text, fake, sidecar, folder])
        #expect(report.imported.isEmpty)
        #expect(Set(report.unsupported.map(\.fileName)) == ["notes.txt", "broken.m4a", "Folder.m4a"])
        #expect(report.failed.isEmpty && report.duplicates.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.library.path).isEmpty)
    }

    @Test func aMalformedSidecarFailsTheFileSoItCanBeFixedAndRetried() async throws {
        let box = try Sandbox()
        let source = try box.tone("dated.wav")
        let sidecar = try box.write(#"{"startedAt": "20/11/2026"}"#, to: "dated.halle.json")
        var importer = box.importer()
        let report = await importer.importFiles([source])
        #expect(report.failed.map(\.fileName) == ["dated.wav"])
        #expect(box.sessions().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.library.path).isEmpty)

        try Data(#"{"startedAt": "2026-11-20T17:05:00Z"}"#.utf8).write(to: sidecar)
        var retry = box.importer()
        let fixed = await retry.importFiles([source])
        #expect(fixed.imported.count == 1)
        #expect(box.sessions().first?.startedAt == Date(timeIntervalSince1970: 1_795_194_300))
    }

    @Test func aMissingFileFails() async throws {
        let box = try Sandbox()
        var importer = box.importer()
        let report = await importer.importFiles([box.sources.appendingPathComponent("gone.wav")])
        #expect(report.failed.map(\.fileName) == ["gone.wav"])
    }

    // MARK: - session.json compatibility

    /// Shape written by builds before imports existed: no `importedAudio`, and
    /// none of the later optional keys either. It must still decode.
    private static let legacySessionJSON = """
        {"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","eventDedupKey":"manual:0C1D","eventTitle":"Old recording",
         "micFileName":"mic.m4a","startedAt":780000000,"endedAt":780000600,"state":{"completed":{}},
         "transcriptStatus":"completed","sourceKind":"manual","stopReason":"manual",
         "slug":"2025-09-19-0640-Old recording-6F9619FF-8B86-D011-B42D-00C04FC964FF"}
        """

    @Test func decodesAnOldSessionFixture() throws {
        let session = try JSONDecoder().decode(RecordingSession.self, from: Data(Self.legacySessionJSON.utf8))
        #expect(session.eventTitle == "Old recording")
        #expect(session.importedAudio == nil)
        #expect(session.folderPath == nil)
        #expect(session.state == .completed)
        #expect(session.sourceKind == .manual)
        #expect(session.transcriptionJob == nil)
    }

    /// The fields a pre-import build requires, with its enums. Decoding a new
    /// session with it proves an older build still reads imported sessions.
    private struct PreImportSessionShape: Decodable {
        var id: UUID
        var eventDedupKey: String
        var eventTitle: String
        var micFileName: String
        var startedAt: Date
        var endedAt: Date?
        var state: RecordingState
        var transcriptStatus: TranscriptStatus
        var sourceKind: RecordingSourceKind?
        var transcriptionJob: TranscriptionJob?
        var folderPath: String?
        var slug: String
    }

    @Test func importedSessionsStayReadableByOlderBuilds() async throws {
        let box = try Sandbox()
        let source = try box.tone("compat.wav")
        var importer = box.importer()
        _ = await importer.importFiles([source])
        let session = try #require(box.sessions().first)
        let data = try Data(contentsOf: session.folderURL(in: box.library).appendingPathComponent("session.json"))

        let old = try JSONDecoder().decode(PreImportSessionShape.self, from: data)
        #expect(old.id == session.id)
        #expect(old.sourceKind == .manual)
        #expect(old.micFileName == "audio.wav")
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let imported = try #require(object["importedAudio"] as? [String: Any])
        #expect(imported["sha256"] as? String == session.importedAudio?.sha256)
        #expect(object["sourceKind"] as? String == "manual")
    }

    // MARK: - Transcription hand-off with a fake provider

    private struct FakeProvider: TranscriptionProvider {
        enum Failure: Error, LocalizedError {
            case unavailable
            var errorDescription: String? { "Fake provider is unavailable." }
        }
        let fails: Bool

        func transcribe(fileURL: URL, sessionID: UUID, track: String) async throws -> Transcript {
            if fails { throw Failure.unavailable }
            let asset = AVURLAsset(url: fileURL)
            let duration = try await asset.load(.duration).seconds
            return Transcript(sessionID: sessionID, localeUsed: "es-CL",
                              segments: [TranscriptSegment(start: 0, duration: duration,
                                                           text: "texto de \(fileURL.lastPathComponent)", track: track)],
                              status: .completed, source: "fake")
        }
    }

    /// Mirrors the coordinator's contract for one queued session: the session is
    /// due, the job begins an attempt, the provider reads the library copy, and
    /// the outcome is recorded with the real `TranscriptionJob` transitions.
    /// `RecordingCoordinator` itself is not driven here: it is bound to the
    /// app's library, Keychain and preferences.
    private func runQueuedJob(_ session: RecordingSession, root: URL,
                              provider: FakeProvider) async throws -> RecordingSession {
        var session = session
        var job = try #require(session.transcriptionJob)
        #expect(job.isDueForAutomaticRetry())
        job.beginAttempt()
        session.transcriptionJob = job
        session.transcriptStatus = .inProgress
        try session.persist(in: root)

        let audio = session.folderURL(in: root).appendingPathComponent(session.micFileName)
        do {
            let transcript = try await provider.transcribe(fileURL: audio, sessionID: session.id, track: "mic")
            try JSONEncoder().encode(transcript)
                .write(to: session.folderURL(in: root).appendingPathComponent("transcript.json"))
            session.transcriptionJob?.status = .completed
            session.transcriptionJob?.completedAt = Date()
            session.transcriptStatus = .completed
            session.localeUsed = transcript.localeUsed
        } catch {
            session.transcriptionJob?.recordUnexpectedFailure(error.localizedDescription)
            session.transcriptStatus = .failed
        }
        try session.persist(in: root)
        return try #require(RecordingStore.sessions(in: root).first { $0.id == session.id })
    }

    @Test func aFakeProviderTranscribesTheImportedCopy() async throws {
        let box = try Sandbox()
        let source = try box.tone("Entrevista.wav", seconds: 2)
        var importer = box.importer()
        _ = await importer.importFiles([source])
        let imported = try #require(box.sessions().first)

        let done = try await runQueuedJob(imported, root: box.library, provider: FakeProvider(fails: false))
        #expect(done.transcriptStatus == .completed)
        #expect(done.transcriptionJob?.status == .completed)
        #expect(done.transcriptionJob?.attemptCount == 1)
        let data = try Data(contentsOf: done.folderURL(in: box.library).appendingPathComponent("transcript.json"))
        let transcript = try JSONDecoder().decode(Transcript.self, from: data)
        #expect(transcript.sessionID == imported.id)
        #expect(transcript.plainText.contains("audio.wav"))
        #expect(abs((transcript.segments.first?.duration ?? 0) - 2) < 0.05)
        #expect(MeetingTranscriptionAction.evaluate(isFinished: done.isFinished, hasAudio: true,
                                                    job: try #require(done.transcriptionJob),
                                                    isProcessing: false) == .retranscribe)
    }

    @Test func aFailedTranscriptionKeepsTheImportAndOffersRetry() async throws {
        let box = try Sandbox()
        let source = try box.tone("fallo.wav")
        var importer = box.importer()
        _ = await importer.importFiles([source])
        let imported = try #require(box.sessions().first)

        let failed = try await runQueuedJob(imported, root: box.library, provider: FakeProvider(fails: true))
        let folder = failed.folderURL(in: box.library)
        #expect(failed.transcriptStatus == .failed)
        #expect(failed.transcriptionJob?.status == .retryableFailed)
        #expect(failed.transcriptionJob?.lastError == "Fake provider is unavailable.")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("audio.wav").path))
        #expect(failed.importedAudio == imported.importedAudio)
        #expect(failed.folderPath == imported.folderPath)
        let action = MeetingTranscriptionAction.evaluate(isFinished: failed.isFinished, hasAudio: true,
                                                         job: try #require(failed.transcriptionJob), isProcessing: false)
        #expect(action == .transcribe)

        var retry = try #require(failed.transcriptionJob)
        retry.queueForRetry()
        #expect(retry.status == .queued)
        var queued = failed
        queued.transcriptionJob = retry
        queued.transcriptStatus = .pending
        let recovered = try await runQueuedJob(queued, root: box.library, provider: FakeProvider(fails: false))
        #expect(recovered.transcriptStatus == .completed)
        #expect(recovered.transcriptionJob?.attemptCount == 2)
    }

    @Test func withoutCloudConsentAnImportRoutesToTheLocalEngine() {
        // The import adds no provider call: the coordinator resolves the engine
        // for the queued job exactly as for a recording. With keys present but
        // no consent, nothing is uploaded.
        let availability = CloudFallbackPolicy.Availability(deepgramConfigured: true, deepgramConsented: false,
                                                             speechmaticsConfigured: true, speechmaticsConsented: false)
        let resolved = TranscriptionEngineResolver.resolve(preference: .auto, language: .spanish,
                                                           availability: availability,
                                                           checkpoint: TranscriptionJob().cloud)
        if case .sfSpeech = resolved {} else { Issue.record("expected the local engine, got \(resolved)") }
    }

    // MARK: - Symbolic links

    /// A link must be followed, not copied: copying the link itself would make
    /// the library depend on a file Imba-Context does not own, and the permission fix
    /// applied afterwards would change that file's own mode.
    @Test func importsWhatASymlinkPointsAtAsARegularCopy() async throws {
        let box = try Sandbox()
        let real = try box.tone("real.wav", seconds: 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: real.path)
        let bytes = try Data(contentsOf: real)
        let link = try box.link("Shortcut.wav", to: real.path)

        var importer = box.importer()
        let report = await importer.importFiles([link])
        #expect(report.imported.count == 1)
        #expect(report.failed.isEmpty && report.unsupported.isEmpty)

        let session = try #require(box.sessions().first)
        let audio = session.folderURL(in: box.library).appendingPathComponent(session.micFileName)
        #expect(!box.isSymbolicLink(audio))
        #expect(AudioImporter.isRegularFile(at: audio))
        #expect(try Data(contentsOf: audio) == bytes)
        #expect(try box.mode(of: audio) == 0o600)
        // The original keeps its own mode and its bytes.
        #expect(try box.mode(of: real) == 0o644)
        #expect(try Data(contentsOf: real) == bytes)

        // Deleting what the link pointed at must not empty the library copy.
        try FileManager.default.removeItem(at: real)
        try FileManager.default.removeItem(at: link)
        #expect(try Data(contentsOf: audio) == bytes)
    }

    @Test func importsThroughARelativeSymlink() async throws {
        let box = try Sandbox()
        let real = try box.tone("origen.wav", seconds: 1)
        let bytes = try Data(contentsOf: real)
        let link = try box.link("relativo.wav", to: "origen.wav")

        var importer = box.importer()
        #expect(await importer.importFiles([link]).imported.count == 1)
        let session = try #require(box.sessions().first)
        let audio = session.folderURL(in: box.library).appendingPathComponent(session.micFileName)
        #expect(!box.isSymbolicLink(audio))
        #expect(try Data(contentsOf: audio) == bytes)
        #expect(session.eventTitle == "relativo")
    }

    @Test func aDanglingSymlinkFailsAndWritesNothing() async throws {
        let box = try Sandbox()
        let link = try box.link("roto.wav", to: box.sources.appendingPathComponent("nunca.wav").path)
        var importer = box.importer()
        let report = await importer.importFiles([link])
        #expect(report.failed.map(\.fileName) == ["roto.wav"])
        #expect(report.imported.isEmpty)
        #expect(box.sessions().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.library.path).isEmpty)
        // The broken link itself is left exactly as it was.
        #expect(box.isSymbolicLink(link))
    }

    @Test func aSymlinkToAFolderIsNotImported() async throws {
        let box = try Sandbox()
        let folder = box.sources.appendingPathComponent("Carpeta", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = try box.link("carpeta.wav", to: folder.path)
        var importer = box.importer()
        let report = await importer.importFiles([link])
        #expect(report.unsupported.map(\.fileName) == ["carpeta.wav"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.library.path).isEmpty)
    }

    // MARK: - Sidecar notices

    @Test func aSandboxedBuildSaysWhenNoSidecarWasFound() async throws {
        let box = try Sandbox()
        let source = try box.tone("sin-sidecar.wav")
        var sandboxed = box.importer()
        sandboxed.isSandboxed = true
        let report = await sandboxed.importFiles([source])
        let note = try #require(report.imported.first?.sidecarNote)
        #expect(note.contains(".halle.json"))

        // The same file on the direct build says nothing: it never had one.
        let other = try Sandbox()
        let second = try other.tone("sin-sidecar.wav")
        var direct = other.importer()
        direct.isSandboxed = false
        #expect(await direct.importFiles([second]).imported.first?.sidecarNote == nil)
    }

    @Test func aSidecarThatIsFoundLeavesNoNoteEvenWhenSandboxed() async throws {
        let box = try Sandbox()
        let source = try box.tone("con-sidecar.wav")
        _ = try box.write(#"{"title": "Con datos"}"#, to: "con-sidecar.wav.halle.json")
        var importer = box.importer()
        importer.isSandboxed = true
        let item = try #require(await importer.importFiles([source]).imported.first)
        #expect(item.title == "Con datos")
        #expect(item.sidecarNote == nil)
    }

    @Test func anUnreadableSidecarIsReportedAndTheAudioStillImports() async throws {
        let box = try Sandbox()
        let source = try box.tone("ilegible.wav")
        let sidecar = try box.write(#"{"title": "No se puede leer"}"#, to: "ilegible.wav.halle.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sidecar.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecar.path) }

        var importer = box.importer()
        let item = try #require(await importer.importFiles([source]).imported.first)
        #expect(item.title == "ilegible")
        #expect(item.sidecarNote?.contains(".halle.json") == true)
        #expect(box.sessions().first?.importedAudio?.usedSidecar == nil)
    }

    @Test func aDuplicateSaysItsSidecarWasNotApplied() async throws {
        let box = try Sandbox()
        let source = try box.tone("otra vez.wav")
        var first = box.importer()
        #expect(await first.importFiles([source]).imported.count == 1)

        // The sidecar arrives after the first import; a second one cannot
        // apply it, so the summary has to say what to do instead.
        _ = try box.write(#"{"title": "Título corregido"}"#, to: "otra vez.wav.halle.json")
        var second = box.importer()
        let report = await second.importFiles([source])
        let duplicate = try #require(report.duplicates.first)
        #expect(duplicate.reason.contains(".halle.json"))
        #expect(box.sessions().count == 1)
        #expect(box.sessions().first?.eventTitle == "otra vez")
    }

    // MARK: - Failure cleanup and leftovers

    @Test func aFailureAfterTheFolderExistsRemovesItAndTheProjectFolderItCreated() async throws {
        let box = try Sandbox()
        let source = try box.tone("no se guarda.wav")
        _ = try box.write(#"{"project": "Accurate"}"#, to: "no se guarda.wav.halle.json")
        let bytes = try Data(contentsOf: source)

        struct WriteFailed: Error, LocalizedError { var errorDescription: String? { "disk is full" } }
        var importer = box.importer(projects: [Self.accurate])
        importer.persist = { _, _ in throw WriteFailed() }
        let report = await importer.importFiles([source])

        #expect(report.failed.map(\.fileName) == ["no se guarda.wav"])
        #expect(report.failed.first?.reason.contains("disk is full") == true)
        #expect(report.imported.isEmpty)
        // Neither the recording folder nor the project folder this import made.
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.library.path).isEmpty)
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test func aFailedConversionLeavesNothingBehind() async throws {
        let box = try Sandbox()
        let source = try box.tone("voz.caf", seconds: 1)
        struct ConversionFailed: Error, LocalizedError { var errorDescription: String? { "no encoder" } }
        var importer = box.importer()
        importer.convert = { _, _ in throw ConversionFailed() }
        let report = await importer.importFiles([source])
        #expect(report.failed.map(\.fileName) == ["voz.caf"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.library.path).isEmpty)
        #expect(box.sessions().isEmpty)
    }

    /// An existing project folder must survive a failed import into it.
    @Test func aFailedImportKeepsAProjectFolderItDidNotCreate() async throws {
        let box = try Sandbox()
        let existing = box.library.appendingPathComponent(RecordingFolderName.projectFolder("Accurate"),
                                                          isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let source = try box.tone("falla.wav")
        _ = try box.write(#"{"project": "Accurate"}"#, to: "falla.wav.halle.json")

        struct WriteFailed: Error {}
        var importer = box.importer(projects: [Self.accurate])
        importer.persist = { _, _ in throw WriteFailed() }
        _ = await importer.importFiles([source])
        #expect(FileManager.default.fileExists(atPath: existing.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: existing.path).isEmpty)
    }

    @Test func theSweepRemovesOnlyUnfinishedImportFolders() throws {
        let box = try Sandbox()
        let stale = try box.orphan(project: "Unclassified", folder: "2026-11-01-0900-stale-A", markerAge: 7200)
        let fresh = try box.orphan(project: "Unclassified", folder: "2026-11-01-0901-fresh-B", markerAge: 0)
        let unmarked = try box.orphan(project: "Unclassified", folder: "2026-11-01-0902-unmarked-C",
                                      marked: false, markerAge: 7200)
        let finished = try box.orphan(project: "Accurate", folder: "2026-11-01-0903-finished-D",
                                      markerAge: 7200, session: true)
        // A symbolic link to a marked orphan outside the library: following it
        // would delete something the library does not own.
        let outside = box.base.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data().write(to: outside.appendingPathComponent(AudioImporter.markerName))
        let linked = box.library.appendingPathComponent("Unclassified", isDirectory: true)
            .appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: linked.path, withDestinationPath: outside.path)

        let removed = AudioImporter.sweepOrphanImportFolders(in: box.library)
        #expect(removed == ["2026-11-01-0900-stale-A"])
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(FileManager.default.fileExists(atPath: unmarked.path))
        #expect(FileManager.default.fileExists(atPath: finished.path))
        #expect(FileManager.default.fileExists(atPath: outside.path))
        #expect(AudioImporter.fileType(at: linked) == .typeSymbolicLink)
    }

    @Test func anImportSweepsLeftoversAndLeavesItsOwnFolderClean() async throws {
        let box = try Sandbox()
        let stale = try box.orphan(project: "Unclassified", folder: "2026-11-01-0900-stale-A", markerAge: 7200)
        let source = try box.tone("nuevo.wav")
        var importer = box.importer()
        #expect(await importer.importFiles([source]).imported.count == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        let session = try #require(box.sessions().first)
        let contents = try FileManager.default.contentsOfDirectory(atPath: session.folderURL(in: box.library).path)
        #expect(!contents.contains(AudioImporter.markerName))
    }

    // MARK: - Hostile names

    @Test func sanitisesHostileTitlesAndFileNames() async throws {
        let box = try Sandbox()
        // The file name carries a right-to-left override; the sidecar title
        // adds path traversal and a NUL.
        let source = try box.tone("re\u{202E}cord.wav")
        _ = try box.write(#"{"title": "../../etc/passwd ‮gnp.exe\u0000 fin"}"#,
                          to: "re\u{202E}cord.wav.halle.json")

        var importer = box.importer()
        let report = await importer.importFiles([source])
        #expect(report.imported.count == 1)
        let session = try #require(box.sessions().first)

        for part in [session.slug, session.folderPath ?? ""] {
            #expect(!part.contains(".."))
            #expect(!part.contains("\u{202E}"))
            #expect(!part.contains("\0"))
        }
        #expect(session.folderPath?.split(separator: "/").count == 2)
        let folder = session.folderURL(in: box.library).standardizedFileURL
        #expect(folder.path.hasPrefix(box.library.standardizedFileURL.path + "/"))
        #expect(folder.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
                == box.library.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("audio.wav").path))

        #expect(FilenameSanitizer.sanitize("a\u{202E}b\u{200F}c") == "abc")
        #expect(FilenameSanitizer.sanitize("../etc/passwd") == "etc passwd")
        #expect(FilenameSanitizer.sanitize("\u{202E}") == "Untitled")
        // Zero-width joiners are ordinary text, not bidirectional controls.
        #expect(FilenameSanitizer.sanitize("a\u{200D}b") == "a\u{200D}b")
    }

    // MARK: - Other source formats

    private static let afconvert = "/usr/bin/afconvert"
    private static let ffmpeg: String? = ["/usr/local/bin/ffmpeg", "/opt/homebrew/bin/ffmpeg"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    /// Raw AAC is repackaged: the cloud providers would otherwise be told it is
    /// `audio/mp4`, and the chunker cannot pass it through.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: AudioImportTests.afconvert),
                   "afconvert is not available, so the AAC case is not exercised"))
    func convertsARawAACFileAndKeepsTheOriginal() async throws {
        let box = try Sandbox()
        let wav = try box.tone("fuente.wav", seconds: 1)
        let source = try #require(box.convert("memo.aac", with: Self.afconvert,
                                              arguments: ["-f", "adts", "-d", "aac", wav.path]))
        var importer = box.importer()
        let report = await importer.importFiles([source])
        #expect(report.imported.count == 1)

        let session = try #require(box.sessions().first)
        let folder = session.folderURL(in: box.library)
        #expect(session.micFileName == "audio.m4a")
        #expect(session.importedAudio?.libraryOriginalFileName == "original.aac")
        #expect(try AudioImporter.sha256(of: folder.appendingPathComponent("original.aac"))
                == AudioImporter.sha256(of: source))
        let converted = await AudioImporter.probe(folder.appendingPathComponent("audio.m4a"))
        #expect(converted.hasAudio && !converted.hasVideo && converted.duration > 0.5)
    }

    @Test(.enabled(if: AudioImportTests.ffmpeg != nil,
                   "ffmpeg is not installed, so the MP3 case is not exercised"))
    func convertsAnMP3FileAndKeepsTheOriginal() async throws {
        let box = try Sandbox()
        let wav = try box.tone("fuente.wav", seconds: 1)
        let ffmpeg = try #require(Self.ffmpeg)
        let source = try #require(box.convert("Podcast.mp3", with: ffmpeg,
                                              arguments: ["-y", "-loglevel", "error", "-i", wav.path,
                                                          "-codec:a", "libmp3lame"]))
        var importer = box.importer()
        let report = await importer.importFiles([source])
        #expect(report.imported.count == 1)

        let session = try #require(box.sessions().first)
        let folder = session.folderURL(in: box.library)
        #expect(session.eventTitle == "Podcast")
        #expect(session.micFileName == "audio.m4a")
        #expect(session.importedAudio?.libraryOriginalFileName == "original.mp3")
        #expect(try AudioImporter.sha256(of: folder.appendingPathComponent("original.mp3"))
                == AudioImporter.sha256(of: source))
        let converted = await AudioImporter.probe(folder.appendingPathComponent("audio.m4a"))
        #expect(converted.hasAudio && !converted.hasVideo && converted.duration > 0.5)
    }

    /// A screen recording or a phone video: only its audio is transcribed, and
    /// the video stays in the library untouched as the original.
    @Test(.enabled(if: AudioImportTests.ffmpeg != nil,
                   "ffmpeg is not installed, so the video MP4 case is not exercised"))
    func convertsAVideoMP4ToAudioOnly() async throws {
        let box = try Sandbox()
        let wav = try box.tone("fuente.wav", seconds: 1)
        let ffmpeg = try #require(Self.ffmpeg)
        let source = try #require(box.convert("Reunión.mp4", with: ffmpeg,
                                              arguments: ["-y", "-loglevel", "error",
                                                          "-f", "lavfi", "-i", "color=c=blue:s=160x120:d=1",
                                                          "-i", wav.path, "-shortest",
                                                          "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"]))
        let probe = await AudioImporter.probe(source)
        #expect(probe.hasVideo && probe.hasAudio)

        var importer = box.importer()
        #expect(await importer.importFiles([source]).imported.count == 1)
        let session = try #require(box.sessions().first)
        let folder = session.folderURL(in: box.library)
        #expect(session.micFileName == "audio.m4a")
        #expect(session.importedAudio?.libraryOriginalFileName == "original.mp4")
        let converted = await AudioImporter.probe(folder.appendingPathComponent("audio.m4a"))
        #expect(converted.hasAudio && !converted.hasVideo && converted.duration > 0.5)
        #expect(try AudioImporter.sha256(of: folder.appendingPathComponent("original.mp4"))
                == AudioImporter.sha256(of: source))
    }

    // MARK: - The import centre: queue and cloud confirmation

    /// Counts what the centre asked the app to do. Nothing here touches the
    /// real library, preferences, Keychain or a provider.
    @MainActor
    private final class CentreProbe {
        var batches = 0
        var active = 0
        var concurrent = 0
        var wakes = 0
        var queued: [UUID] = []
        var finished = 0
        /// Runs inside a batch, so a test can drop more files mid-import.
        var duringBatch: (() -> Void)?
    }

    @MainActor
    private func centre(root: URL, engine: SolvedTranscriptionEngine,
                        probe: CentreProbe) -> AudioImportCenter {
        var dependencies = AudioImportCenter.Dependencies()
        dependencies.recordingsRoot = { root }
        dependencies.projects = { [] }
        dependencies.existingSessions = { RecordingStore.sessions(in: $0) }
        dependencies.accountEmail = { "owner@example.com" }
        dependencies.resolveEngine = { engine }
        dependencies.assignProjects = { report, _ in
            probe.batches += 1
            probe.active += 1
            probe.concurrent = max(probe.concurrent, probe.active)
            if let during = probe.duringBatch {
                probe.duringBatch = nil
                during()
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
            probe.active -= 1
            return report
        }
        dependencies.wakeQueue = { probe.wakes += 1 }
        dependencies.requestTranscription = { probe.queued.append($0) }
        dependencies.didFinish = { probe.finished += 1 }
        return AudioImportCenter(dependencies: dependencies)
    }

    /// Lets a detached `Task` the centre started run to completion.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    @MainActor
    @Test func theCentreProcessesDroppedBatchesOneAtATime() async throws {
        let box = try Sandbox()
        let first = try box.tone("uno.wav")
        let second = try box.tone("dos.wav", frequency: 880)   // different bytes: not a duplicate
        let probe = CentreProbe()
        let centre = centre(root: box.library, engine: .sfSpeech(language: "es"), probe: probe)

        centre.importFiles([first])
        #expect(centre.isImporting)
        centre.importFiles([second])        // a drop while the first batch runs
        await centre.waitForImports()

        #expect(probe.batches == 2)
        #expect(probe.concurrent == 1)
        #expect(probe.finished == 1)
        #expect(!centre.isImporting)
        #expect(centre.presentation?.report.imported.count == 2)
        #expect(Set(box.sessions().map(\.eventTitle)) == ["uno", "dos"])
    }

    /// The same file dropped again while its own import is running: the second
    /// batch waits, and the duplicate check sees the session the first one
    /// wrote rather than importing it twice.
    @MainActor
    @Test func theSameFileDroppedTwiceMidImportIsImportedOnce() async throws {
        let box = try Sandbox()
        let source = try box.tone("repetido.wav")
        let probe = CentreProbe()
        let centre = centre(root: box.library, engine: .sfSpeech(language: "es"), probe: probe)
        probe.duringBatch = { centre.importFiles([source]) }

        centre.importFiles([source])
        await centre.waitForImports()

        #expect(probe.batches == 2)
        #expect(probe.concurrent == 1)
        let report = try #require(centre.presentation?.report)
        #expect(report.imported.count == 1)
        #expect(report.duplicates.map(\.fileName) == ["repetido.wav"])
        #expect(box.sessions().count == 1)
    }

    /// A second cloud import while the estimate is still up must not leave the
    /// first one held with no question: both are folded into one sheet.
    @MainActor
    @Test func aSecondCloudImportJoinsTheQuestionAlreadyOnScreen() async throws {
        let box = try Sandbox()
        let first = try box.tone("primero.wav", seconds: 1)
        let second = try box.tone("segundo.wav", seconds: 1, frequency: 660)
        let probe = CentreProbe()
        let centre = centre(root: box.library, engine: .deepgram, probe: probe)

        centre.importFiles([first])
        await centre.waitForImports()
        await settle()
        #expect(centre.presentation?.report.imported.count == 1)

        centre.importFiles([second])
        await centre.waitForImports()
        await settle()

        guard case .confirmCloud(let estimate, let report) = centre.presentation else {
            Issue.record("expected one cost confirmation for both imports, got \(String(describing: centre.presentation))")
            return
        }
        #expect(estimate.fileCount == 2)
        #expect(report.imported.map(\.fileName) == ["primero.wav", "segundo.wav"])
        #expect(probe.queued.isEmpty && probe.wakes == 0)
        #expect(box.sessions().allSatisfy { $0.transcriptionJob?.status == .cancelled })

        centre.confirmCloudTranscription()
        #expect(Set(probe.queued) == Set(box.sessions().map(\.id)))
    }

    /// The hold uses an existing job status, and the ordinary retry path — the
    /// one the recording's own Transcribe button takes — queues it again.
    @Test func aHeldJobQueuesAgainThroughTheOrdinaryRetryPath() {
        var job = TranscriptionJob(status: .cancelled)
        #expect(!job.isDueForAutomaticRetry())
        job.queueForRetry()
        #expect(job.status == .queued)
        #expect(job.isDueForAutomaticRetry())
    }

    /// A link whose name says one format and whose bytes are another: the
    /// conversion rule has to follow the bytes.
    @Test func aSymlinkWithAMisleadingExtensionIsConvertedByItsRealFormat() async throws {
        let box = try Sandbox()
        let real = try box.tone("voz.caf", seconds: 1)
        let link = try box.link("voz.wav", to: real.path)
        var importer = box.importer()
        #expect(await importer.importFiles([link]).imported.count == 1)

        let session = try #require(box.sessions().first)
        #expect(session.micFileName == "audio.m4a")
        #expect(session.importedAudio?.libraryOriginalFileName == "original.caf")
        let converted = await AudioImporter.probe(session.folderURL(in: box.library)
            .appendingPathComponent("audio.m4a"))
        #expect(converted.hasAudio && converted.duration > 0.5)
    }

    @MainActor
    @Test func anOnDeviceEngineQueuesTheImportsWithoutAsking() async throws {
        let box = try Sandbox()
        let source = try box.tone("local.wav")
        let probe = CentreProbe()
        let centre = centre(root: box.library, engine: .sfSpeech(language: "es"), probe: probe)

        centre.importFiles([source])
        await centre.waitForImports()
        await settle()

        guard case .summary(let report, let held) = centre.presentation else {
            Issue.record("expected the summary, got \(String(describing: centre.presentation))")
            return
        }
        #expect(!held)
        #expect(report.imported.count == 1)
        #expect(probe.wakes == 1)
        #expect(probe.queued.isEmpty)
        #expect(box.sessions().first?.transcriptionJob?.status == .queued)
    }

    @MainActor
    @Test func aCloudEngineAsksBeforeAnythingIsQueued() async throws {
        let box = try Sandbox()
        let source = try box.tone("nube.wav", seconds: 2)
        let probe = CentreProbe()
        let centre = centre(root: box.library, engine: .deepgram, probe: probe)

        centre.importFiles([source])
        await centre.waitForImports()
        await settle()

        guard case .confirmCloud(let estimate, let report) = centre.presentation else {
            Issue.record("expected the cost confirmation, got \(String(describing: centre.presentation))")
            return
        }
        #expect(estimate.engine == .deepgram)
        #expect(estimate.fileCount == 1)
        #expect(abs(estimate.totalDuration - 2) < 0.1)
        #expect(abs(estimate.estimatedUSD - DeepgramConfiguration.estimatedCostUSD(duration: estimate.totalDuration))
                < 0.000001)
        #expect(estimate.costText.hasPrefix("US$"))
        // Nothing is queued or woken while the sheet is up.
        #expect(probe.wakes == 0 && probe.queued.isEmpty)
        let session = try #require(box.sessions().first)
        let job = try #require(session.transcriptionJob)
        #expect(job.status == .cancelled)
        #expect(!job.isDueForAutomaticRetry())
        #expect(MeetingTranscriptionAction.evaluate(isFinished: true, hasAudio: true, job: job,
                                                     isProcessing: false) == .transcribe)

        centre.confirmCloudTranscription()
        #expect(probe.queued == [session.id])
        #expect(centre.presentation == .summary(report, held: false))
    }

    @MainActor
    @Test func decliningTheCloudEstimateLeavesTheImportsUnqueued() async throws {
        let box = try Sandbox()
        let source = try box.tone("ahora no.wav")
        let probe = CentreProbe()
        let centre = centre(root: box.library, engine: .speechmatics, probe: probe)

        centre.importFiles([source])
        await centre.waitForImports()
        await settle()
        guard case .confirmCloud(let estimate, _) = centre.presentation else {
            Issue.record("expected the cost confirmation, got \(String(describing: centre.presentation))")
            return
        }
        #expect(abs(estimate.estimatedUSD
                    - SpeechmaticsConfiguration.estimatedCostUSD(duration: estimate.totalDuration)) < 0.000001)

        centre.declineCloudTranscription()
        guard case .summary(_, let held) = centre.presentation else {
            Issue.record("expected the summary after declining")
            return
        }
        #expect(held)
        #expect(probe.queued.isEmpty && probe.wakes == 0)
        // The recording is in the library, complete, and out of the queue.
        let session = try #require(box.sessions().first)
        #expect(session.state == .completed)
        #expect(session.transcriptionJob?.status == .cancelled)
        #expect(RecordingStore.sessions(in: box.library).first?.micFileName == "audio.wav")
    }

    @Test func noCostEstimateIsMadeForTheOnDeviceEngine() throws {
        let file = AudioImportReport.Imported(sessionID: UUID(), fileName: "a.wav", title: "a", duration: 600)
        #expect(AudioImportCostEstimate.make(engine: .sfSpeech(language: "es"), files: [file]) == nil)
        #expect(AudioImportCostEstimate.make(engine: .deepgram, files: []) == nil)
        let cloud = try #require(AudioImportCostEstimate.make(engine: .deepgram, files: [file, file]))
        #expect(cloud.fileCount == 2)
        #expect(cloud.totalDuration == 1200)
        #expect(cloud.durationText == "20 min 00 s")
    }
}
