import Testing
import Foundation
import AVFoundation
@testable import HallE

/// ADR 0011 D5, slice ENGINE: the launch pass that reconciles clip files
/// against `session.json`, and the read-modify-write that keeps a clip from
/// clobbering anything else in that file.
@Suite("Screen recorder recovery")
struct ScreenRecorderRecoveryTests {

    // MARK: - The index, which must never clobber

    /// The whole reason this path exists: `RecordingService.finalize` writes the
    /// session it holds over `session.json`, so anything that edits the file
    /// afterwards has to read what is there **now** and change only `screenClips`.
    @Test func recordingAClipLeavesEverySiblingFieldAlone() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.capture()
        session.contentTitle = "Revisión del sitio"
        session.audioCaptureNotice = "mic only"
        try box.write(session)

        let clip = ScreenClip(fileName: "screen-01-light.mp4", quality: .light,
                              startOffsetSeconds: 123, durationSeconds: 45, bytes: 900)
        #expect(ScreenRecorderClipIndex.record(clip, inSessionIn: box.folder(session)))

        let reloaded = try #require(RecordingStore.sessions(in: box.url).first)
        #expect(reloaded.screenClips == [clip])
        #expect(reloaded.contentTitle == "Revisión del sitio")
        #expect(reloaded.audioCaptureNotice == "mic only")
        #expect(reloaded.id == session.id)
        #expect(reloaded.transcriptStatus == session.transcriptStatus)
    }

    /// The same clip recorded twice — once when it started, once when it
    /// finished — replaces rather than duplicates.
    @Test func recordingTheSameClipTwiceUpdatesItInPlace() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = box.capture()
        try box.write(session)
        let folder = box.folder(session)

        let pending = ScreenClip(fileName: "screen-01-light.mp4", quality: .light, startOffsetSeconds: 10)
        ScreenRecorderClipIndex.record(pending, inSessionIn: folder)
        var finished = pending
        finished.durationSeconds = 30
        finished.bytes = 1_000
        ScreenRecorderClipIndex.record(finished, inSessionIn: folder)

        let reloaded = try #require(RecordingStore.sessions(in: box.url).first)
        #expect(reloaded.screenClips == [finished])
    }

    /// Clips stay in clip-number order however they arrive, because the order is
    /// what every notice renders.
    @Test func clipsAreKeptInNumberOrder() {
        let second = ScreenClip(fileName: "screen-02-hd.mp4", quality: .highDefinition)
        let first = ScreenClip(fileName: "screen-01-light.mp4", quality: .light)
        let merged = ScreenRecorderClipIndex.merged(first, into: [second])
        #expect(merged.map(\.fileName) == ["screen-01-light.mp4", "screen-02-hd.mp4"])
    }

    /// Withdrawing the last clip leaves `nil`, not `[]`, so the file reads
    /// exactly like one written before the field existed.
    @Test func withdrawingTheLastClipLeavesNilRatherThanAnEmptyList() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.capture()
        session.screenClips = [ScreenClip(fileName: "screen-01-light.mp4", quality: .light)]
        try box.write(session)

        #expect(ScreenRecorderClipIndex.remove(fileName: "screen-01-light.mp4",
                                               inSessionIn: box.folder(session)))

        let reloaded = try #require(RecordingStore.sessions(in: box.url).first)
        #expect(reloaded.screenClips == nil)
    }

    @Test func aSessionJsonThatIsNotThereIsNotWritten() {
        let nowhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-absent-\(UUID().uuidString)", isDirectory: true)
        #expect(!ScreenRecorderClipIndex.record(ScreenClip(fileName: "screen-01-light.mp4", quality: .light),
                                                inSessionIn: nowhere))
        #expect(!FileManager.default.fileExists(atPath: nowhere.path))
    }

    // MARK: - The plan, as pure arithmetic

    /// A clip file with no metadata: the entry is rebuilt, and its offset stays
    /// **unknown** rather than being guessed at zero — a guessed offset would
    /// send an AI to the wrong moment in the meeting.
    @Test func aClipRecoveredFromDiskGetsItsDurationAndKeepsAnUnknownOffset() {
        let audit = ScreenClipAudit(
            clips: [ScreenClip(fileName: "screen-01-light.mp4", quality: .light, bytes: 2_048)],
            recoveredFromDisk: ["screen-01-light.mp4"])
        let plan = ScreenRecorderRecoveryPlan.make(audit: audit,
                                                   durations: ["screen-01-light.mp4": 61.5])
        #expect(plan.recovered == ["screen-01-light.mp4"])
        #expect(plan.completed.isEmpty)
        #expect(plan.clips?.first?.durationSeconds == 61.5)
        #expect(plan.clips?.first?.startOffsetSeconds == nil)
    }

    /// An entry that was published at the start and never completed: the app
    /// crashed or was quit mid-clip. Its offset survives, which is the value
    /// the file could never have carried.
    @Test func anInterruptedClipIsCompletedWithoutLosingItsOffset() {
        let interrupted = ScreenClip(fileName: "screen-02-hd.mp4", quality: .highDefinition,
                                     startOffsetSeconds: 300)
        let audit = ScreenClipAudit(clips: [interrupted], unfinalized: ["screen-02-hd.mp4"])
        let plan = ScreenRecorderRecoveryPlan.make(audit: audit,
                                                   durations: ["screen-02-hd.mp4": 12])
        #expect(plan.completed == ["screen-02-hd.mp4"])
        #expect(plan.recovered.isEmpty)
        #expect(plan.clips?.first?.durationSeconds == 12)
        #expect(plan.clips?.first?.startOffsetSeconds == 300)
    }

    /// A file that cannot be opened is reported and **kept**. `RecordingStore`'s
    /// "nothing expires, rotates or prunes" guarantee covers video too.
    @Test func anUnreadableFileIsReportedAndNeverDeleted() {
        let audit = ScreenClipAudit(clips: [ScreenClip(fileName: "screen-01-light.mp4", quality: .light)],
                                    unfinalized: ["screen-01-light.mp4"])
        let plan = ScreenRecorderRecoveryPlan.make(audit: audit, durations: ["screen-01-light.mp4": nil])
        #expect(plan.unreadable == ["screen-01-light.mp4"])
        #expect(plan.clips?.count == 1)
        #expect(plan.clips?.first?.durationSeconds == nil)
    }

    /// A healthy meeting is read and left alone: the pass rewrites nothing.
    @Test func aHealthyClipListIsNotRewritten() {
        let healthy = ScreenClip(fileName: "screen-01-light.mp4", quality: .light,
                                 startOffsetSeconds: 10, durationSeconds: 20, bytes: 100)
        let plan = ScreenRecorderRecoveryPlan.make(audit: ScreenClipAudit(clips: [healthy]), durations: [:])
        #expect(!plan.changesAnything(from: [healthy]))
    }

    // MARK: - The launch pass over a real folder

    /// The two orphan cases end to end, on real `.mp4` files written by the real
    /// writer, under a temporary recordings root.
    @Test func theLaunchPassRecoversAnOrphanAndCompletesAnInterruptedClip() async throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.capture()
        // One clip the metadata knows about but never finished, and one it has
        // never heard of at all.
        session.screenClips = [ScreenClip(fileName: "screen-01-light.mp4", quality: .light,
                                          startOffsetSeconds: 42)]
        try box.write(session)
        let folder = box.folder(session)
        try await box.writeClip(named: "screen-01-light.mp4", in: folder, frames: 10)
        try await box.writeClip(named: "screen-02-hd.mp4", in: folder, frames: 10)

        let report = await RecordingRecovery.reconcileScreenClips(in: box.url)

        #expect(report.sessionsChanged == 1)
        #expect(report.completed == ["screen-01-light.mp4"])
        #expect(report.recovered == ["screen-02-hd.mp4"])
        #expect(report.unreadable.isEmpty)

        let reloaded = try #require(RecordingStore.sessions(in: box.url).first)
        let clips = try #require(reloaded.screenClips)
        #expect(clips.map(\.fileName) == ["screen-01-light.mp4", "screen-02-hd.mp4"])
        #expect(clips[0].startOffsetSeconds == 42)
        #expect(clips[0].isFinalized)
        #expect(clips[1].quality == .highDefinition)
        #expect(clips[1].startOffsetSeconds == nil, "a file cannot carry an offset")
        #expect(clips[1].isFinalized)
        #expect((clips[1].bytes ?? 0) > 0)
        // Nothing was deleted.
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("screen-02-hd.mp4").path))
    }

    /// An index entry whose file is gone is reported and dropped from the list,
    /// so no notice names a file that is not there. The file is not recreated.
    @Test func anEntryWhoseFileIsGoneIsDroppedAndReported() async throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.capture()
        session.screenClips = [ScreenClip(fileName: "screen-01-light.mp4", quality: .light,
                                          startOffsetSeconds: 1, durationSeconds: 2, bytes: 3)]
        try box.write(session)

        let report = await RecordingRecovery.reconcileScreenClips(in: box.url)

        #expect(report.missing == ["screen-01-light.mp4"])
        let reloaded = try #require(RecordingStore.sessions(in: box.url).first)
        #expect(reloaded.screenClips == nil)
    }

    /// A library with no clips anywhere is read and left byte-identical: the
    /// pass must not rewrite every `session.json` at every launch.
    @Test func aLibraryWithNoClipsIsNotTouched() async throws {
        let box = try Library()
        defer { box.cleanUp() }
        let session = box.capture()
        try box.write(session)
        let before = try box.sessionJSON(session)

        let report = await RecordingRecovery.reconcileScreenClips(in: box.url)

        #expect(report.sessionsChanged == 0)
        #expect(!report.needsAttention)
        #expect(try box.sessionJSON(session) == before)
    }

    /// The pass that already runs at launch is about interrupted **audio** and
    /// is untouched by this slice: a session with clips still decodes through it
    /// and keeps its clips.
    @Test func theAudioRecoveryPassStillLeavesClipsAlone() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.capture()
        session.endedAt = nil
        session.state = .recording
        session.screenClips = [ScreenClip(fileName: "screen-01-light.mp4", quality: .light,
                                          startOffsetSeconds: 5, durationSeconds: 6, bytes: 7)]
        try box.write(session)

        RecordingRecovery.reconcileInterruptedCaptures(in: box.url)

        let reloaded = try #require(RecordingStore.sessions(in: box.url).first)
        #expect(reloaded.transcriptStatus == .failed)
        #expect(reloaded.screenClips?.count == 1)
        #expect(reloaded.screenClips?.first?.startOffsetSeconds == 5)
    }
}

// MARK: - Fixtures

private struct Library {
    let url: URL
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-screen-recovery-\(UUID().uuidString)", isDirectory: true)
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

    func folder(_ session: RecordingSession) -> URL { session.folderURL(in: url) }

    func sessionJSON(_ session: RecordingSession) throws -> Data {
        try Data(contentsOf: folder(session).appendingPathComponent("session.json"))
    }

    /// A real, playable clip, so the pass probes a real duration rather than a
    /// stub the probe would have refused anyway.
    func writeClip(named name: String, in folder: URL, frames: Int) async throws {
        let size = CGSize(width: 160, height: 120)
        let writer = try ScreenRecorderWriter(url: folder.appendingPathComponent(name),
                                              pixelSize: size,
                                              settings: ScreenClipQuality.light.settings)
        for index in 0..<frames {
            let sample = try ScreenRecorderTestFrames.makeSampleBuffer(size: size, index: index, fps: 5)
            var accepted = writer.append(sample)
            var attempts = 0
            while !accepted, attempts < 200 {
                usleep(2_000)
                accepted = writer.append(sample)
                attempts += 1
            }
        }
        _ = await writer.finish()
    }

    private func event() -> UnifiedEvent {
        UnifiedEvent(dedupKey: "local:screen", title: "Revisión", startTs: start,
                     endTs: start.addingTimeInterval(3600), isAllDay: false, status: "confirmed",
                     effectiveResponse: nil, meetingURL: nil, location: nil, descriptionText: nil,
                     htmlLink: nil, organizerEmail: nil, attendeesJSON: nil, iCalUID: nil,
                     winnerAccountEmail: "owner@example.com", projectId: nil,
                     projectConfidence: nil, sourcesJSON: "[]")
    }
}
