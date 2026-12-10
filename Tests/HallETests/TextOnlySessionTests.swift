import Testing
import Foundation
@testable import HallE

/// ADR 0009 §4 and §11, slice M1. A transcript delivered by the cloud account
/// service becomes a library session with text and no audio file. Every caller
/// that reads audio gets its own test here, because the risk is not that the
/// model is wrong — it is that one pass over the library quietly damages these
/// sessions or fails loudly on them.
///
/// Every test works under a temporary recordings root; nothing here reads or
/// writes the real library.
struct TextOnlySessionTests {
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    // MARK: - The notion itself

    /// `audioAvailable` is what states it. `nil` must stay "an ordinary
    /// capture", or every session written before this field would be treated
    /// as text-only the moment its audio were unreadable.
    @Test func onlyAnExplicitFalseMakesASessionTextOnly() throws {
        let box = try Library()
        defer { box.cleanUp() }

        #expect(box.capture().isTextOnly == false)
        var flagged = box.capture()
        flagged.audioAvailable = true
        #expect(flagged.isTextOnly == false)
        #expect(box.textOnly().isTextOnly)
    }

    /// The short-circuit the rest of the app keys off: no audio is reported
    /// without a filesystem lookup, so the launch passes stay cheap and a
    /// session in a temporary root is never resolved against the real library.
    @Test func textOnlySessionsReportNoPlayableAudio() throws {
        let box = try Library()
        defer { box.cleanUp() }
        #expect(!box.textOnly().hasPlayableAudio)
    }

    // MARK: - Playback

    /// Playback is hidden for these sessions; a stray call must stay a no-op
    /// rather than raise an error that reads as "the audio went missing".
    @Test @MainActor func playbackRefusesATextOnlySessionWithoutAnError() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let playback = RecordingPlaybackService.shared
        playback.stop()

        playback.play(box.textOnly())
        #expect(playback.activeSessionID == nil)
        #expect(playback.errorMessage == nil)
        #expect(!playback.isPlaying)

        playback.toggle(box.textOnly())
        #expect(playback.activeSessionID == nil)
        #expect(playback.errorMessage == nil)
    }

    // MARK: - Mixdown

    /// There is nothing to mix, and no `playback.m4a` may appear in the folder
    /// on the way to discovering that.
    @Test func mixdownProducesNothingForATextOnlySession() async throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.textOnly()
        // The pathological shape: it claims a system track as well.
        session.systemAudioFileName = "system.m4a"
        try box.write(session)

        let mix = await RecordingMixdownService.makePlaybackMix(for: session, in: box.url)

        // `notNeeded` rather than `nil`: the mixdown now distinguishes having
        // nothing to mix from failing to mix a second track that holds audio,
        // because only the second may not be uploaded as a whole recording.
        #expect(mix == .notNeeded)
        let folder = session.folderURL(in: box.url)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("playback.m4a").path))
    }

    // MARK: - Re-transcription

    /// The explanation has to be its own: `noAudio` says "this meeting's audio
    /// is not here", which invites the owner to go looking for it.
    @Test func reTranscriptionIsUnavailableWithItsOwnExplanation() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.textOnly()
        session.transcriptStatus = .completed
        session.transcriptionJob = nil

        let action = MeetingTranscriptionAction.forSession(session, isProcessing: false)

        #expect(action == .unavailable(.textOnly))
        #expect(!action.isEnabled)
        #expect(action.help != MeetingTranscriptionAction.unavailable(.noAudio).help)
    }

    /// A session with audio is unaffected by the new branch.
    @Test func reTranscriptionStaysAvailableForASessionWithAudio() throws {
        var job = TranscriptionJob()
        job.status = .completed
        #expect(MeetingTranscriptionAction.evaluate(isFinished: true, hasAudio: true, job: job,
                                                    isProcessing: false) == .retranscribe)
        #expect(MeetingTranscriptionAction.evaluate(isFinished: true, hasAudio: true, job: job,
                                                    isProcessing: false,
                                                    isTextOnly: true) == .unavailable(.textOnly))
    }

    /// Queuing a re-transcription would reset a good transcript to pending for
    /// a job that can never run. It is refused, and `session.json` is left
    /// exactly as it was.
    @Test func queueingARetranscriptionLeavesATextOnlySessionUntouched() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.textOnly()
        session.transcriptStatus = .completed
        try box.write(session)
        let before = try box.sessionJSON(session)

        #expect(RecordingStore.queueRetranscription(slug: session.slug, in: box.url) == nil)
        #expect(RecordingStore.queueRetry(slug: session.slug, in: box.url) == nil)

        #expect(try box.sessionJSON(session) == before)
        #expect(RecordingStore.sessions(in: box.url).first?.transcriptStatus == .completed)
    }

    /// The automatic queue picks its work in one place. A text-only session
    /// left looking queued — the shape `RecordingSession.init` would give it —
    /// must not be picked up and run into the providers' "no audio" failure.
    @Test func theAutomaticQueueSkipsATextOnlySession() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var queued = box.textOnly()
        var job = TranscriptionJob()
        job.status = .queued
        queued.transcriptionJob = job
        queued.transcriptStatus = .pending
        try box.write(queued)

        var capture = box.capture()
        capture.transcriptionJob = job
        capture.transcriptStatus = .pending
        try box.write(capture)

        let picked = RecordingStore.queuedSessions(in: box.url)

        #expect(picked.map(\.id) == [capture.id])
    }

    // MARK: - Interrupted-capture reconciliation

    /// The pass that runs over the whole library at launch. A text-only
    /// session has no capture to have been interrupted, so it must never be
    /// rewritten as a damaged recording with a failed transcript.
    @Test func reconcileNeverTouchesATextOnlySession() throws {
        let box = try Library()
        defer { box.cleanUp() }
        // Deliberately pathological: the exact shape `interrupted` repairs.
        var session = box.textOnly()
        session.endedAt = nil
        session.state = .recording
        session.transcriptStatus = .completed
        try box.write(session)
        let before = try box.sessionJSON(session)

        #expect(RecordingRecovery.interrupted(session, audioDuration: nil, now: start) == nil)
        RecordingRecovery.reconcileInterruptedCaptures(in: box.url)

        #expect(try box.sessionJSON(session) == before)
        let reloaded = try #require(RecordingStore.sessions(in: box.url).first)
        #expect(reloaded.transcriptStatus == .completed)
        #expect(reloaded.state == .recording)
    }

    /// The same pass still repairs an ordinary interrupted capture, so the
    /// guard narrows nothing it should not.
    @Test func reconcileStillRepairsAnInterruptedCapture() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.capture()
        session.endedAt = nil
        session.state = .recording
        try box.write(session)

        RecordingRecovery.reconcileInterruptedCaptures(in: box.url)

        let reloaded = try #require(RecordingStore.sessions(in: box.url).first)
        #expect(reloaded.transcriptStatus == .failed)
        #expect(reloaded.stopReason == .recorderFailed)
    }

    // MARK: - Export

    /// Copy and export read the transcript, not the audio, so both keep
    /// working on a session that never had any.
    @Test func theTranscriptStillLoadsAndExportsWithoutAudio() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = box.textOnly()
        try box.write(session)
        let transcript = Transcript(
            sessionID: session.id, localeUsed: "und",
            segments: [.init(start: 0, duration: 4, text: "Buenos días", track: "mic", speaker: 0)],
            status: .completed, source: "account-service")
        try JSONEncoder().encode(transcript)
            .write(to: session.transcriptFileURL(in: box.url))

        let loaded = try #require(TranscriptStore.load(session, in: box.url))

        #expect(loaded.plainText.contains("Buenos días"))
        #expect(!loaded.speakerLabeledText.isEmpty)
    }

    // MARK: - Deletion

    /// Deletion is folder-based, so it removes a text-only session as it
    /// removes any other — no audio file is required for it to succeed.
    @Test @MainActor func deletingATextOnlySessionRemovesItsFolder() async throws {
        let box = try Library()
        defer { box.cleanUp() }
        let database = try AppDatabase(inMemory: true)
        let session = box.textOnly()
        try box.write(session)

        try await RecordingDeletionService.delete(session, database: database,
                                                   recordingsDirectory: box.url)

        #expect(RecordingStore.sessions(in: box.url).isEmpty)
    }

    // MARK: - Historical backfill

    /// `makeManifest` hashes and sizes each session's audio and throws when it
    /// cannot. One text-only session would otherwise fail the whole manifest;
    /// it is dropped, and the sessions with audio are still described.
    @Test func theBackfillManifestSkipsTextOnlySessionsInsteadOfThrowing() async throws {
        let box = try Library()
        defer { box.cleanUp() }
        let destination = box.url.appendingPathComponent("manifest.json")

        let url = try await MainActor.run {
            try HistoricalBackfillController.makeManifest(sessions: [box.textOnly()],
                                                           destination: destination)
        }

        let manifest = try JSONDecoder().decode(HistoricalBackfillManifest.self,
                                                from: Data(contentsOf: url))
        #expect(manifest.items.isEmpty)
    }

    // MARK: - Provenance

    /// The account provenance sits beside the imported-audio one and is shown
    /// the same way: a short label naming where the recording came from. The
    /// transcription provider is never named — the user did not choose it per
    /// recording and cannot act on it here.
    @Test func accountProvenanceIsShownLikeAnImportedFile() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.textOnly()
        let badge = RecordingTransportView.provenance(session)
        #expect(badge.contains("account") || badge.contains("cuenta"), "\(badge)")
        #expect(!badge.contains("Deepgram"), "\(badge)")

        // Clearing the provider changes nothing: it was never shown.
        session.accountImport?.provider = nil
        #expect(RecordingTransportView.provenance(session) == badge)

        var imported = box.capture()
        imported.importedAudio = ImportedAudioSource(originalFileName: "call.m4a", sha256: "abc",
                                                      importedAt: start)
        #expect(RecordingTransportView.provenance(imported).contains("call.m4a"))

        // A session that is both — an account recording recognised as audio
        // already imported from a file (ADR 0009 §11) — still has its audio,
        // so the line names the file the playing audio came from.
        var linked = imported
        linked.accountImport = box.textOnly().accountImport
        #expect(!linked.isTextOnly)
        #expect(RecordingTransportView.provenance(linked).contains("call.m4a"))
    }

    // MARK: - session.json compatibility

    /// A `session.json` from before text-only sessions existed: neither new
    /// key is present, and it must decode with both absent — which is what
    /// keeps it an ordinary capture rather than a text-only one.
    private static let preTextOnlySessionJSON = """
        {"id":"B2E0B0C6-6D6E-4F23-9A2E-0E0F6B1D4A11","eventDedupKey":"local:4A11",
         "eventTitle":"Older capture","micFileName":"mic.m4a","startedAt":781000000,
         "endedAt":781000600,"state":{"completed":{}},"transcriptStatus":"completed",
         "sourceKind":"manual","stopReason":"manual",
         "slug":"2026-10-02-1200-Older capture-B2E0B0C6-6D6E-4F23-9A2E-0E0F6B1D4A11"}
        """

    @Test func anOldSessionDecodesAndStaysAnOrdinaryCapture() throws {
        let session = try JSONDecoder()
            .decode(RecordingSession.self, from: Data(Self.preTextOnlySessionJSON.utf8))

        #expect(session.audioAvailable == nil)
        #expect(session.accountImport == nil)
        #expect(!session.isTextOnly)
        #expect(RecordingRecovery.interrupted(session, audioDuration: nil, now: start) == nil)
    }

    /// The same shape with the new keys present, which is what the account
    /// importer of slice M4 will write.
    private static let textOnlySessionJSON = """
        {"id":"C3F1C1D7-7E7F-4A34-8B3F-1F106C2E5B22","eventDedupKey":"account:meeting-1",
         "eventTitle":"Reunión del teléfono","micFileName":"mic.m4a","startedAt":781000000,
         "endedAt":781000600,"state":{"completed":{}},"transcriptStatus":"completed",
         "sourceKind":"manual","audioAvailable":false,
         "accountImport":{"accountPartition":"partition-1","meetingID":"meeting-1",
                          "recordingID":"recording-1","provider":"deepgram",
                          "audioSHA256":"d0","importedAt":781000700},
         "slug":"2026-10-02-1200-Reunion-C3F1C1D7-7E7F-4A34-8B3F-1F106C2E5B22"}
        """

    @Test func aTextOnlySessionDecodesWithItsNewFields() throws {
        let session = try JSONDecoder()
            .decode(RecordingSession.self, from: Data(Self.textOnlySessionJSON.utf8))

        #expect(session.isTextOnly)
        #expect(session.accountImport?.recordingID == "recording-1")
        #expect(session.accountImport?.deletedOnAccountAt == nil)
        #expect(!session.hasPlayableAudio)
    }

    /// The fields a build that predates this slice requires, with its enums.
    /// Decoding a text-only session with it proves such a build still reads
    /// the folder instead of dropping it from the library.
    private struct PreTextOnlySessionShape: Decodable {
        var id: UUID
        var eventDedupKey: String
        var eventTitle: String
        var micFileName: String
        var startedAt: Date
        var endedAt: Date?
        var state: RecordingState
        var transcriptStatus: TranscriptStatus
        var sourceKind: RecordingSourceKind?
        var importedAudio: ImportedAudioSource?
        var folderPath: String?
        var slug: String
    }

    @Test func textOnlySessionsStayReadableByOlderBuilds() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = box.textOnly()
        try box.write(session)
        let data = try box.sessionJSON(session)

        let old = try JSONDecoder().decode(PreTextOnlySessionShape.self, from: data)
        #expect(old.id == session.id)
        #expect(old.sourceKind == .manual)
        #expect(old.importedAudio == nil)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["audioAvailable"] as? Bool == false)
        let account = try #require(object["accountImport"] as? [String: Any])
        #expect(account["recordingID"] as? String == "recording-1")
    }
}

/// A recordings root of its own, so no test here resolves a session against
/// `AppPaths.recordingsDir`.
private struct Library {
    let url: URL
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-text-only-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: url) }

    /// An ordinary capture: the audio file is not written, but nothing claims
    /// the session is text-only, so it keeps a capture's behaviour.
    func capture() -> RecordingSession {
        var session = RecordingSession(event: event(dedupKey: "local:capture", title: "Capture"),
                                        notePath: nil, sourceKind: .manual, startedAt: start)
        session.folderPath = "Unclassified/capture"
        session.endedAt = start.addingTimeInterval(600)
        session.state = .completed
        return session
    }

    /// What slice M4's importer will write: a transcript, no audio, and the
    /// account provenance beside it.
    func textOnly() -> RecordingSession {
        var session = RecordingSession(event: event(dedupKey: "account:meeting-1", title: "Reunión"),
                                        notePath: nil, sourceKind: .manual, startedAt: start)
        session.folderPath = "Unclassified/account-import"
        session.endedAt = start.addingTimeInterval(600)
        session.state = .completed
        session.transcriptStatus = .completed
        session.audioAvailable = false
        session.accountImport = AccountImportSource(accountPartition: "partition-1",
                                                     meetingID: "meeting-1",
                                                     recordingID: "recording-1",
                                                     provider: "deepgram",
                                                     audioSHA256: "d0",
                                                     importedAt: start)
        return session
    }

    func write(_ session: RecordingSession) throws { try session.persist(in: url) }

    func sessionJSON(_ session: RecordingSession) throws -> Data {
        try Data(contentsOf: session.folderURL(in: url).appendingPathComponent("session.json"))
    }

    private func event(dedupKey: String, title: String) -> UnifiedEvent {
        UnifiedEvent(dedupKey: dedupKey, title: title, startTs: start,
                     endTs: start.addingTimeInterval(3600), isAllDay: false, status: "confirmed",
                     effectiveResponse: nil, meetingURL: nil, location: nil, descriptionText: nil,
                     htmlLink: nil, organizerEmail: nil, attendeesJSON: nil, iCalUID: nil,
                     winnerAccountEmail: "owner@example.com", projectId: nil,
                     projectConfidence: nil, sourcesJSON: "[]")
    }
}
