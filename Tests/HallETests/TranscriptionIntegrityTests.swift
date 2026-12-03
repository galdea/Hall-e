import Testing
import Foundation
import AVFoundation
@testable import HallE

/// The audit of 2026-12-02, findings B1, M1, M5, M6 and M11: what the
/// transcription pipeline does once something has already gone wrong.
///
/// Every test works under a temporary recordings root, a temporary response
/// cache or an explicit ledger file. Nothing here reads or writes the real
/// library, the real caches or the real spend ledger.
@Suite("Transcription integrity")
struct TranscriptionIntegrityTests {
    private static let start = Date(timeIntervalSince1970: 1_796_000_000)

    // MARK: - B1 · a re-transcription must not be built on the old transcript

    /// The bug: `transcribeTracks` loaded `transcript.json` as the baseline for
    /// every run. A local re-run then appended each chunk onto the sentences
    /// already there, and a cloud→local re-run kept the previous provider's
    /// `mixed` segments forever. A job whose track progress was cleared — which
    /// is exactly what `resetForRetranscription` does — has nothing to resume.
    @Test func aReTranscriptionStartsFromAnEmptyTranscriptNotTheOneOnDisk() {
        let staged = Transcript(sessionID: UUID(), localeUsed: "es-CL",
                                segments: [.init(start: 0, duration: 4, text: "Hola", track: "mixed")],
                                status: .completed, source: "speechmatics:melia-1")
        var job = TranscriptionJob(status: .completed, attemptCount: 3,
                                   tracks: [.init(track: "mic", fileName: "mic.m4a", status: .completed,
                                                  chunks: [.init(index: 0, offset: 0, completed: true)],
                                                  lastError: nil)])
        // While the job still has its own progress, a resume keeps it.
        #expect(TranscriptStaging.baseline(job: job, staged: staged)?.segments.count == 1)

        job.resetForRetranscription()
        #expect(job.tracks.isEmpty)
        #expect(TranscriptStaging.baseline(job: job, staged: staged) == nil)
        // A first attempt is the same shape and must behave the same way.
        #expect(TranscriptStaging.baseline(job: TranscriptionJob(), staged: staged) == nil)
    }

    /// Progress that cannot be resumed must not be trusted either: with no
    /// staged transcript there are no segments to go with the chunk flags, and
    /// a run that honoured them would promote a transcript missing whole chunks.
    @Test func progressWithoutAStagedTranscriptIsNotResumed() {
        let job = TranscriptionJob(tracks: [.init(track: "mic", fileName: "mic.m4a", status: .running,
                                                  chunks: [.init(index: 0, offset: 0, completed: true)],
                                                  lastError: nil)])
        #expect(TranscriptStaging.baseline(job: job, staged: nil) == nil)
    }

    /// The promise the UI makes — "the current transcript is kept until its
    /// replacement is ready". Checkpoints land in the staging file; the active
    /// transcript is byte-identical until the run succeeds.
    @Test func checkpointsLeaveTheActiveTranscriptUntouchedUntilTheRunSucceeds() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = box.capture()
        try box.write(session)
        let active = session.transcriptFileURL(in: box.url)
        let good = transcript(session.id, texts: ["Primera frase", "Segunda frase"])
        try JSONEncoder().encode(good).write(to: active)
        let before = try Data(contentsOf: active)

        // Two checkpoints of a replacement run that is only half done.
        TranscriptStaging.save(transcript(session.id, texts: ["Nueva uno"]), for: session, in: box.url)
        TranscriptStaging.save(transcript(session.id, texts: ["Nueva uno", "Nueva dos"]),
                               for: session, in: box.url)

        #expect(try Data(contentsOf: active) == before)
        let kept = try #require(TranscriptStore.load(session, in: box.url))
        #expect(kept.segments.map(\.text) == ["Primera frase", "Segunda frase"])
        // The run can still resume from its own staged work.
        #expect(TranscriptStaging.load(for: session, in: box.url)?.segments.count == 2)

        let finished = transcript(session.id, texts: ["Nueva uno", "Nueva dos", "Nueva tres"])
        try TranscriptStaging.promote(finished, for: session, in: box.url)

        let promoted = try #require(TranscriptStore.load(session, in: box.url))
        #expect(promoted.segments.map(\.text) == ["Nueva uno", "Nueva dos", "Nueva tres"])
        #expect(!FileManager.default.fileExists(atPath: TranscriptStaging.fileURL(for: session, in: box.url).path))
    }

    /// A first transcription has nothing to replace, so the promote has to land
    /// the file rather than fail for want of one.
    @Test func promotingWithNoPreviousTranscriptStillWritesIt() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = box.capture()
        try box.write(session)

        try TranscriptStaging.promote(transcript(session.id, texts: ["Única"]), for: session, in: box.url)

        #expect(TranscriptStore.load(session, in: box.url)?.segments.map(\.text) == ["Única"])
        #expect(!FileManager.default.fileExists(atPath: TranscriptStaging.fileURL(for: session, in: box.url).path))
    }

    /// A staging file left behind by an abandoned run must not become the
    /// baseline of the next one — that would reproduce the duplication inside
    /// staging. The coordinator discards it whenever it starts fresh.
    @Test func anAbandonedStagingFileIsDiscardedRatherThanResumed() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = box.capture()
        try box.write(session)
        TranscriptStaging.save(transcript(session.id, texts: ["Abandonada"]), for: session, in: box.url)

        TranscriptStaging.discard(for: session, in: box.url)

        #expect(TranscriptStaging.load(for: session, in: box.url) == nil)
    }

    // MARK: - M1 · a failed mixdown must not be uploaded as if it were whole

    /// The cloud providers upload one file. `playbackURL` falls back to
    /// `mic.m4a` when the mix is missing, and `mic.m4a` always exists, so every
    /// existence check in the pipeline passed and the paid transcript silently
    /// held one side of the call. This is the check that now blocks it.
    @Test func aFailedMixdownIsRecognisedAsIncompleteCloudAudio() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.capture()
        session.systemAudioFileName = "system.m4a"
        try box.write(session)

        // No failure recorded: nothing to block.
        #expect(!session.mixedAudioIsIncomplete(in: box.url))

        session.mixdownFailedAt = Self.start
        #expect(session.mixedAudioIsIncomplete(in: box.url))

        // A name left over from a mix that was deleted before a failed re-export.
        session.playbackFileName = "playback.m4a"
        #expect(session.mixedAudioIsIncomplete(in: box.url))

        // A mix that is actually there is complete coverage again.
        let mixed = session.folderURL(in: box.url).appendingPathComponent("playback.m4a")
        try Data("mixed".utf8).write(to: mixed)
        #expect(!session.mixedAudioIsIncomplete(in: box.url))
    }

    /// A recording that never needed a mix is complete coverage, so it must not
    /// be mistaken for a failure and blocked.
    @Test func aMicrophoneOnlyRecordingIsNeverTreatedAsIncomplete() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.capture()
        session.mixdownFailedAt = nil
        #expect(!session.mixedAudioIsIncomplete(in: box.url))
    }

    /// `makePlaybackMix` has to say which of the two it found: nothing to mix,
    /// or a mix it could not produce. Reporting both as "nothing" is what let
    /// the upload proceed; reporting both as "failed" would block recordings
    /// whose second track never carried audio.
    @Test func theMixdownSeparatesNothingToMixFromAFailureToMixIt() async throws {
        let box = try Library()
        defer { box.cleanUp() }

        // No second track at all.
        var micOnly = box.capture()
        micOnly.systemAudioFileName = nil
        try box.write(micOnly)
        try box.tone(micOnly, named: "mic.m4a")
        #expect(await RecordingMixdownService.makePlaybackMix(for: micOnly, in: box.url) == .notNeeded)

        // A second track that was named but never written.
        var missing = micOnly
        missing.systemAudioFileName = "system.m4a"
        #expect(await RecordingMixdownService.makePlaybackMix(for: missing, in: box.url) == .notNeeded)

        // Both tracks present and readable.
        var mixable = missing
        try box.tone(mixable, named: "system.m4a")
        #expect(await RecordingMixdownService.makePlaybackMix(for: mixable, in: box.url) == .mixed("playback.m4a"))

        // A second track with audio and a first track that cannot be read: the
        // other party's speech is in the folder and not in the upload.
        var broken = mixable
        broken.micFileName = "broken.m4a"
        try Data("definitely not AAC".utf8)
            .write(to: broken.folderURL(in: box.url).appendingPathComponent("broken.m4a"))
        #expect(await RecordingMixdownService.makePlaybackMix(for: broken, in: box.url) == .failed)

        // A second track that is present but unreadable. This is the shape the
        // audit found in the real library, and the one that must not be read as
        // "nothing to mix": an unreadable file may well hold the other party.
        var unreadable = mixable
        unreadable.systemAudioFileName = "corrupt.m4a"
        try Data("definitely not AAC either".utf8)
            .write(to: unreadable.folderURL(in: box.url).appendingPathComponent("corrupt.m4a"))
        #expect(await RecordingMixdownService.makePlaybackMix(for: unreadable, in: box.url) == .failed)
    }

    /// The message has to read as "retry this", not as "your audio is damaged",
    /// and it has to read that way in both languages.
    @MainActor @Test func theIncompleteMixFailureExplainsItselfInBothLanguages() {
        let english = PublicUICopy.$languageOverride.withValue("en") {
            RecordingCoordinator.incompleteMixMessage
        }
        let spanish = PublicUICopy.$languageOverride.withValue("es") {
            RecordingCoordinator.incompleteMixMessage
        }
        #expect(english.contains("combine the microphone"))
        #expect(spanish.contains("combinar el micrófono"))
        #expect(english != spanish)

        // Not the generic "the audio could not be read" guidance: both tracks
        // are on disk and the on-device engine can still read them.
        for message in [english, spanish] {
            let guidance = PublicUICopy.$languageOverride.withValue("en") {
                TranscriptionErrorSanitizer.guidance(for: message)
            }
            #expect(guidance.contains("rebuild the combined file"))
        }
    }

    // MARK: - M5 · one unattributed speaker is not a missing diarization

    /// `normalize` maps Speechmatics' unknown-speaker label `UU` to nil on
    /// purpose, then rejected the whole response if *any* word carried that
    /// nil. One unidentifiable voice in a meeting with crosstalk threw away an
    /// already-paid transcript in which every other word was attributed.
    @Test func oneUnattributedSpeakerKeepsTheRestOfTheTranscript() throws {
        let response = try Self.speechmaticsResponse(#"""
        {"format":"2.9","job":{"id":"job"},"results":[
          {"type":"word","start_time":0,"end_time":1,"alternatives":[{"content":"Hola","confidence":1,"speaker":"S1"}]},
          {"type":"word","start_time":1,"end_time":2,"alternatives":[{"content":"ruido","confidence":1,"speaker":"UU"}]},
          {"type":"word","start_time":2,"end_time":3,"alternatives":[{"content":"Hello","confidence":1,"speaker":"S2"}]}
        ]}
        """#)
        let provider = Self.speechmatics()

        let transcript = try provider.normalize(response, sessionID: UUID(), track: "mixed", digest: "abc")

        #expect(transcript.segments.map(\.text) == ["Hola", "ruido", "Hello"])
        #expect(transcript.segments.map(\.speaker) == [0, nil, 1])
        #expect(transcript.words?.map(\.speaker) == [0, nil, 1])
    }

    /// The boundary the check exists for is unchanged: a response in which no
    /// word at all was attributed means diarization did not run, and must not
    /// replace an existing transcript.
    @Test func aResponseWithNoAttributedSpeakerIsStillRefused() throws {
        let response = try Self.speechmaticsResponse(#"""
        {"format":"2.9","job":{"id":"job"},"results":[
          {"type":"word","start_time":0,"end_time":1,"alternatives":[{"content":"speech","confidence":1,"speaker":"UU"}]},
          {"type":"word","start_time":1,"end_time":2,"alternatives":[{"content":"more","confidence":1,"speaker":"UU"}]}
        ]}
        """#)
        #expect(throws: SpeechmaticsError.self) {
            try Self.speechmatics().normalize(response, sessionID: UUID(), track: "mixed", digest: "abc")
        }
    }

    // MARK: - M6 · a response is cached only once it has produced a transcript

    /// Both providers wrote the raw body into the long-lived shared cache
    /// before decoding it, so one unusable response answered every later
    /// attempt from disk — in milliseconds, with no request — forever.
    @Test func speechmaticsCachesAResponseOnlyAfterItValidates() throws {
        let box = try Cache()
        defer { box.cleanUp() }
        let provider = Self.speechmatics(cache: box.url, raw: box.raw)
        let cached = try #require(provider.cachedResponseURL(digest: "abc"))

        let unusable = Data(#"""
        {"format":"2.9","job":{"id":"job"},"results":[
          {"type":"word","start_time":0,"end_time":1,"alternatives":[{"content":"x","confidence":1,"speaker":"UU"}]}
        ]}
        """#.utf8)
        #expect(throws: SpeechmaticsError.self) {
            try provider.transcript(from: unusable, sessionID: UUID(), track: "mixed", digest: "abc")
        }
        #expect(!FileManager.default.fileExists(atPath: cached.path))

        let usable = Data(#"""
        {"format":"2.9","job":{"id":"job"},"results":[
          {"type":"word","start_time":0,"end_time":1,"alternatives":[{"content":"Hola","confidence":1,"speaker":"S1"}]}
        ]}
        """#.utf8)
        let transcript = try provider.transcript(from: usable, sessionID: UUID(), track: "mixed", digest: "abc")
        #expect(transcript.segments.map(\.text) == ["Hola"])
        #expect(FileManager.default.fileExists(atPath: cached.path))
    }

    /// And a cache entry written by an earlier build, which cannot produce a
    /// transcript, degrades into a fresh request instead of failing from disk.
    @Test func aPoisonedSpeechmaticsCacheEntryIsDiscardedRatherThanReplayed() throws {
        let box = try Cache()
        defer { box.cleanUp() }
        let provider = Self.speechmatics(cache: box.url, raw: box.raw)
        let cached = try #require(provider.cachedResponseURL(digest: "abc"))
        try Data(#"""
        {"format":"2.9","job":{"id":"job"},"results":[
          {"type":"word","start_time":0,"end_time":1,"alternatives":[{"content":"x","confidence":1,"speaker":"UU"}]}
        ]}
        """#.utf8).write(to: cached)

        #expect(try provider.cachedTranscript(digest: "abc", sessionID: UUID(), track: "mixed") == nil)
        #expect(!FileManager.default.fileExists(atPath: cached.path))
    }

    @Test func deepgramCachesAResponseOnlyAfterItValidatesAndDropsAPoisonedOne() throws {
        let box = try Cache()
        defer { box.cleanUp() }
        let provider = DeepgramTranscriptionProvider(configuration: .init(), rawResponseDirectory: box.raw,
                                                      duration: 1, responseCache: box.url)
        let cached = try #require(provider.cachedResponseURL(digest: "abc"))

        #expect(throws: DeepgramError.self) {
            try provider.transcript(from: Data(#"{"results":{}}"#.utf8),
                                    sessionID: UUID(), track: "mixed", digest: "abc")
        }
        #expect(!FileManager.default.fileExists(atPath: cached.path))

        let usable = Data(#"""
        {"metadata":{"request_id":"req-1"},"results":{"channels":[{"alternatives":[
          {"transcript":"Hola","words":[{"word":"Hola","punctuated_word":"Hola","start":0,"end":1,"confidence":1,"speaker":0}]}]}],
          "utterances":[{"start":0,"end":1,"transcript":"Hola","speaker":0}]}}
        """#.utf8)
        let transcript = try provider.transcript(from: usable, sessionID: UUID(), track: "mixed", digest: "abc")
        #expect(transcript.segments.map(\.text) == ["Hola"])
        #expect(FileManager.default.fileExists(atPath: cached.path))

        // An entry that cannot be decoded at all goes the same way.
        try Data("{".utf8).write(to: cached)
        #expect(try provider.cachedTranscript(digest: "abc", sessionID: UUID(), track: "mixed") == nil)
        #expect(!FileManager.default.fileExists(atPath: cached.path))
    }

    // MARK: - M11 · a reservation for a request that never ran is released

    /// `authorize` reserved the estimate before the request; nothing ever wrote
    /// `"failed"`, so a rejected request left its estimate counted against the
    /// monthly guard permanently. Once the phantom total passed the limit,
    /// every new transcription failed for money that was never spent.
    @Test func aRefusedRequestReleasesItsReservation() throws {
        let box = try Ledger()
        defer { box.cleanUp() }

        try CloudTranscriptionSpendLedger.authorize(provider: .deepgram, estimateUSD: 1.5,
                                                    fingerprint: "deepgram|a", now: Self.start, url: box.url)
        #expect(box.states == ["reserved"])

        CloudTranscriptionSpendLedger.release(fingerprint: "deepgram|a", now: Self.start, url: box.url)

        #expect(box.states == ["failed"])
        #expect(box.projected(month: CloudTranscriptionSpendLedger.monthKey(Self.start)) == 0)
    }

    /// A released reservation is reused in place. A second entry for the same
    /// fingerprint would be invisible to `complete`, which settles the first
    /// one it finds, leaving the newer reservation counted forever.
    @Test func reAuthorizingAfterAReleaseKeepsOneEntryThatCanStillSettle() throws {
        let box = try Ledger()
        defer { box.cleanUp() }
        try CloudTranscriptionSpendLedger.authorize(provider: .deepgram, estimateUSD: 1.5,
                                                    fingerprint: "deepgram|a", now: Self.start, url: box.url)
        CloudTranscriptionSpendLedger.release(fingerprint: "deepgram|a", now: Self.start, url: box.url)

        try CloudTranscriptionSpendLedger.authorize(provider: .deepgram, estimateUSD: 1.5,
                                                    fingerprint: "deepgram|a", now: Self.start, url: box.url)
        #expect(box.states == ["reserved"])

        CloudTranscriptionSpendLedger.complete(provider: .deepgram, estimateUSD: 1.5,
                                               fingerprint: "deepgram|a", requestID: "req-1",
                                               now: Self.start, url: box.url)
        #expect(box.states == ["completed"])
        #expect(box.entries.first?.requestID == "req-1")
    }

    /// Spend that may be real is never rewritten: only an open reservation is
    /// released.
    @Test func releasingNeverRewritesSettledSpend() throws {
        let box = try Ledger()
        defer { box.cleanUp() }
        try CloudTranscriptionSpendLedger.authorize(provider: .deepgram, estimateUSD: 1,
                                                    fingerprint: "done", now: Self.start, url: box.url)
        CloudTranscriptionSpendLedger.complete(provider: .deepgram, estimateUSD: 1, fingerprint: "done",
                                               requestID: "req", now: Self.start, url: box.url)
        try CloudTranscriptionSpendLedger.authorize(provider: .speechmatics, estimateUSD: 2,
                                                    fingerprint: "unsure", now: Self.start, url: box.url)
        CloudTranscriptionSpendLedger.markAmbiguous(fingerprint: "unsure", now: Self.start, url: box.url)

        CloudTranscriptionSpendLedger.release(fingerprint: "done", now: Self.start, url: box.url)
        CloudTranscriptionSpendLedger.release(fingerprint: "unsure", now: Self.start, url: box.url)

        #expect(box.states == ["completed", "ambiguous"])
    }

    /// The repair for ledgers that already carry phantom spend. It ages out
    /// only a reservation old enough that no request could still be in flight
    /// and with no provider reference recorded against it, and running it again
    /// changes nothing.
    @Test func theRepairClearsOnlyStalePhantomReservationsAndIsIdempotent() throws {
        let box = try Ledger()
        defer { box.cleanUp() }
        let old = Self.start.addingTimeInterval(-72 * 60 * 60)
        box.write([
            box.entry("phantom", state: "reserved", requestID: nil, at: old),
            box.entry("in-flight", state: "reserved", requestID: nil, at: Self.start.addingTimeInterval(-600)),
            box.entry("submitted", state: "reserved", requestID: "sm-job-1", at: old),
            box.entry("charged", state: "completed", requestID: "req", at: old),
            box.entry("unsure", state: "ambiguous", requestID: nil, at: old),
        ])

        let repaired = CloudTranscriptionSpendLedger.repairStaleReservations(now: Self.start, url: box.url)

        #expect(repaired == 1)
        #expect(box.states == ["failed", "reserved", "reserved", "completed", "ambiguous"])
        #expect(CloudTranscriptionSpendLedger.repairStaleReservations(now: Self.start, url: box.url) == 0)
        #expect(box.states == ["failed", "reserved", "reserved", "completed", "ambiguous"])
    }

    /// The limit of what the ledger can prove on its own. Before this build
    /// only `complete` wrote `requestID`, so a Speechmatics job that really was
    /// accepted — and then failed validation, which is exactly M5 — left a
    /// reservation indistinguishable from one for a request that never left the
    /// Mac. The recording still knows: it holds the provider's job ID against
    /// that fingerprint, so the repair is told to keep it.
    @Test func therepairKeepsAReservationARecordingCanStillAccountFor() throws {
        let box = try Ledger()
        defer { box.cleanUp() }
        let old = Self.start.addingTimeInterval(-72 * 60 * 60)
        box.write([
            box.entry("speechmatics|accepted", state: "reserved", requestID: nil, at: old),
            box.entry("speechmatics|never-sent", state: "reserved", requestID: nil, at: old),
        ])

        let library = try Library()
        defer { library.cleanUp() }
        var session = library.capture()
        session.transcriptionJob = TranscriptionJob(
            status: .actionRequired,
            cloud: .init(state: .actionRequired, requestFingerprint: "speechmatics|accepted",
                         estimatedCostUSD: 1, requestID: nil, updatedAt: old,
                         provider: .speechmatics, providerJobID: "sm-job-1"))
        let protected = CloudTranscriptionSpendLedger.chargeableFingerprints(in: [session, library.capture()])
        #expect(protected == ["speechmatics|accepted"])

        let repaired = CloudTranscriptionSpendLedger.repairStaleReservations(
            keeping: protected, now: Self.start, url: box.url)

        #expect(repaired == 1)
        #expect(box.states == ["reserved", "failed"])
    }

    /// An unreadable ledger decodes as an empty document. A pass that writes
    /// one back would erase the spend it could not read, so a pass with nothing
    /// to change writes nothing.
    @Test func anUnreadableLedgerIsLeftAloneRatherThanOverwritten() throws {
        let box = try Ledger()
        defer { box.cleanUp() }
        try Data("not json".utf8).write(to: box.url)

        #expect(CloudTranscriptionSpendLedger.repairStaleReservations(now: Self.start, url: box.url) == 0)
        CloudTranscriptionSpendLedger.release(fingerprint: "anything", now: Self.start, url: box.url)

        #expect(try Data(contentsOf: box.url) == Data("not json".utf8))
    }

    // MARK: - Helpers

    private func transcript(_ sessionID: UUID, texts: [String]) -> Transcript {
        Transcript(sessionID: sessionID, localeUsed: "es-CL",
                   segments: texts.enumerated().map {
                       .init(start: Double($0.offset), duration: 1, text: $0.element, track: "mic")
                   },
                   status: .completed, source: "sfspeech-on-device")
    }

    private static func speechmaticsResponse(_ json: String) throws -> SpeechmaticsTranscriptResponse {
        try JSONDecoder().decode(SpeechmaticsTranscriptResponse.self, from: Data(json.utf8))
    }

    private static func speechmatics(cache: URL? = nil,
                                     raw: URL = FileManager.default.temporaryDirectory) -> SpeechmaticsTranscriptionProvider {
        SpeechmaticsTranscriptionProvider(configuration: .init(region: .us1), rawResponseDirectory: raw,
                                          duration: 2, responseCache: cache)
    }
}

/// A recordings root of its own, so no test here resolves a session against
/// `AppPaths.recordingsDir`.
private struct Library {
    let url: URL
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-transcription-integrity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: url) }

    func capture() -> RecordingSession {
        var session = RecordingSession(event: event(), notePath: nil, sourceKind: .manual, startedAt: start)
        session.folderPath = "Unclassified/capture"
        session.endedAt = start.addingTimeInterval(600)
        session.state = .completed
        return session
    }

    func write(_ session: RecordingSession) throws { try session.persist(in: url) }

    /// A one-second mono tone in the session's folder, so the mixdown has real
    /// audio to read rather than a file that merely exists.
    func tone(_ session: RecordingSession, named name: String) throws {
        let destination = session.folderURL(in: url).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        let rate = 16_000.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let frames = AVAudioFrameCount(rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let samples = buffer.floatChannelData![0]
        for index in 0..<Int(frames) { samples[index] = Float(0.3 * sin(2 * .pi * 440 * Double(index) / rate)) }
        let file = try AVAudioFile(forWriting: destination,
                                   settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                                              AVSampleRateKey: rate, AVNumberOfChannelsKey: 1],
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    private func event() -> UnifiedEvent {
        UnifiedEvent(dedupKey: "local:integrity", title: "Capture", startTs: start,
                     endTs: start.addingTimeInterval(3600), isAllDay: false, status: "confirmed",
                     effectiveResponse: nil, meetingURL: nil, location: nil, descriptionText: nil,
                     htmlLink: nil, organizerEmail: nil, attendeesJSON: nil, iCalUID: nil,
                     winnerAccountEmail: "owner@example.com", projectId: nil,
                     projectConfidence: nil, sourcesJSON: "[]")
    }
}

/// A provider response cache and raw-response folder of their own.
private struct Cache {
    let url: URL
    let raw: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-response-cache-\(UUID().uuidString)", isDirectory: true)
        url = base.appendingPathComponent("cache", isDirectory: true)
        raw = base.appendingPathComponent("raw", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

/// A spend ledger file of its own, so no test here reads or writes the real one.
private struct Ledger {
    let url: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-spend-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        url = base.appendingPathComponent("cloud-spend.json")
    }

    func cleanUp() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    var entries: [CloudTranscriptionSpendEntry] { CloudTranscriptionSpendLedger.load(url: url).entries }
    var states: [String] { entries.map(\.state) }

    func projected(month: String) -> Double {
        entries.filter { $0.month == month && ["reserved", "completed", "ambiguous"].contains($0.state) }
            .reduce(0) { $0 + $1.estimatedUSD }
    }

    func entry(_ fingerprint: String, state: String, requestID: String?,
               at date: Date) -> CloudTranscriptionSpendEntry {
        .init(fingerprint: fingerprint, month: CloudTranscriptionSpendLedger.monthKey(date),
              estimatedUSD: 1, state: state, requestID: requestID, updatedAt: date, provider: .deepgram)
    }

    func write(_ entries: [CloudTranscriptionSpendEntry]) {
        var document = CloudTranscriptionSpendLedgerDocument()
        document.entries = entries
        CloudTranscriptionSpendLedger.save(document, url: url)
    }
}
