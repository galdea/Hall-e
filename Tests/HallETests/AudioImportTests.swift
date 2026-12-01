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
}
