import Testing
import Foundation
import CoreGraphics
import CoreMedia
@testable import HallE

/// ADR 0011 D2, D4, D7 and D8, slice ENGINE. The picker, the stream and the
/// writer are all behind seams, so the whole capture state machine runs here
/// with no display, no permission and no file larger than a few bytes.
@Suite("Screen recorder engine")
@MainActor
struct ScreenRecorderEngineTests {

    // MARK: - Starting

    /// The offset is measured at the **first captured frame**, not when the
    /// request was built: the picker was up in between and the user may have
    /// spent ten seconds in it.
    @Test func theOffsetComesFromTheFirstFrameAndNotFromThePickerBeingOpened() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.clock.value = 1_000
        rig.picker.pickerCostsSeconds = 12
        rig.streamer.firstFrameAfterSeconds = 0.5

        let started = try #require(await rig.session.start(rig.request()))

        #expect(started.startedAtUptime == 1_012.5)
        #expect(started.surfaceKind == .window)
        #expect(started.owningAppName == "Google Chrome")
        #expect(rig.writerFactory.madeURLs == [rig.folder.appendingPathComponent("screen-01-light.mp4")])
    }

    /// What the stream and the writer are actually asked for: the preset's
    /// pixel size and frame rate, the cursor on, and **no audio** — the
    /// meeting's own recording is the transcript's source (ADR 0011 D4).
    @Test func theStreamAsksForThePresetSizeWithTheCursorOnAndNoAudio() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.picker.surface = ScreenRecorderSurface(kind: .display,
                                                   pointSize: CGSize(width: 1920, height: 1080),
                                                   pointPixelScale: 2)

        _ = try await rig.session.start(rig.request())

        let configuration = try #require(rig.streamer.lastConfiguration)
        #expect(configuration.pixelSize == CGSize(width: 1600, height: 900))
        #expect(configuration.framesPerSecond == 5)
        #expect(configuration.showsCursor)
        #expect(!configuration.capturesAudio)
        #expect(rig.writerFactory.pixelSizes == [CGSize(width: 1600, height: 900)])
        // Imba-Context's own windows are kept out of the picker (ADR 0011 D2).
        #expect(rig.picker.lastExcludedBundleIDs == ["cl.gabriel.hall-e"])
        #expect(rig.picker.lastExcludedWindowIDs == [7, 9])
    }

    /// Dismissing the picker is not an error and must leave nothing behind: no
    /// writer, no file, nothing to recover at the next launch.
    @Test func dismissingThePickerWritesNothing() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.picker.result = .dismissed

        let started = try await rig.session.start(rig.request())

        #expect(started == nil)
        #expect(rig.writerFactory.madeURLs.isEmpty)
        #expect(!rig.session.isBusy)
    }

    /// ADR 0011 D8's starting floor. The picker is never even shown, because
    /// asking the user to choose a window and then refusing is worse than
    /// refusing first.
    @Test func belowTwoGigabytesFreeAClipIsRefusedBeforeThePickerAppears() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.freeBytes = 1_500_000_000

        await #expect(throws: ScreenRecorderSessionError.self) {
            _ = try await rig.session.start(rig.request())
        }
        #expect(rig.picker.pickCount == 0)
        #expect(rig.writerFactory.madeURLs.isEmpty)
    }

    /// The engine never creates the session folder: after a refile that would
    /// resurrect a ghost folder at the old path.
    @Test func aMissingSessionFolderIsRefusedRatherThanCreated() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let gone = rig.folder.appendingPathComponent("not-there", isDirectory: true)

        await #expect(throws: ScreenRecorderSessionError.self) {
            _ = try await rig.session.start(
                ScreenCaptureRequest(quality: .light, folder: gone, fileName: "screen-01-light.mp4"))
        }
        #expect(!FileManager.default.fileExists(atPath: gone.path))
    }

    // MARK: - Stopping

    /// The duration is taken from the monotonic clock rather than the media
    /// timeline: a static screen produces very few frames, and the media
    /// timeline would then report a clip far shorter than it really was.
    @Test func stoppingReturnsTheClipWithAMonotonicDurationAndTheRealFileSize() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.clock.value = 500
        rig.writerFactory.bytes = 7_654_321
        _ = try await rig.session.start(rig.request())
        rig.clock.value = 590

        let clip = try await rig.session.stop()

        #expect(clip.fileName == "screen-01-light.mp4")
        #expect(clip.quality == .light)
        #expect(clip.durationSeconds == 90)
        #expect(clip.bytes == 7_654_321)
        #expect(clip.surfaceKind == .window)
        #expect(clip.isFinalized)
        #expect(!rig.session.isBusy)
        #expect(rig.session.activeFolder == nil)
    }

    /// The gate the refile gets scoped by: while a clip is open the engine says
    /// which folder it is writing into, and says nothing once it is closed.
    @Test func theEngineNamesTheFolderItIsWritingIntoWhileAClipRuns() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        _ = try await rig.session.start(rig.request())
        #expect(rig.session.activeFolder?.standardizedFileURL == rig.folder.standardizedFileURL)
        _ = try await rig.session.stop()
        #expect(rig.session.activeFolder == nil)
    }

    /// A picture that is late is not a recording that failed. The stream is
    /// alive, only `.complete` frames count, and a window on another Space or
    /// an occluded one can take far longer than the wait to produce its first
    /// — so the clip **keeps running**, with no offset yet, and the UI is told
    /// there is no picture so far instead of being shown an elapsed counter.
    @Test func aStartWithNoPictureYetKeepsRecordingAndSaysSo() async throws {
        let rig = try Rig(firstFrameTimeout: .milliseconds(30))
        defer { rig.cleanUp() }
        rig.streamer.firstFrameAfterSeconds = nil

        let started = try #require(await rig.session.start(rig.request()))

        #expect(started.startedAtUptime == nil)
        #expect(rig.pictureStates == [false])
        #expect(rig.abandoned.isEmpty)
        #expect(rig.writerFactory.writers.first?.cancelled == false)
        #expect(rig.session.isBusy)
    }

    /// And when no picture ever arrives, the stop says exactly that — not
    /// "there is no screen recording to stop", which is what an owner used to
    /// read after an hour of recording nothing. The teardown is unchanged: the
    /// empty file is cancelled and its index entry withdrawn.
    @Test func aClipThatNeverGotAPictureIsDiscardedAtStopAndSaysWhy() async throws {
        let rig = try Rig(firstFrameTimeout: .milliseconds(30))
        defer { rig.cleanUp() }
        rig.streamer.firstFrameAfterSeconds = nil
        _ = try await rig.session.start(rig.request())

        await #expect(throws: ScreenRecorderSessionError.noPictureReceived) {
            _ = try await rig.session.stop()
        }

        #expect(rig.abandoned == ["screen-01-light.mp4"])
        #expect(rig.writerFactory.writers.first?.cancelled == true)
        #expect(rig.writerFactory.writers.first?.finished == false)
        #expect(!rig.session.isBusy)
    }

    /// The picture arriving after the wait is the whole point of keeping the
    /// clip: it supplies its exact offset when the file closes, and the line
    /// the control was showing is taken back.
    @Test func aPictureThatArrivesLateStillSuppliesTheOffset() async throws {
        let rig = try Rig(firstFrameTimeout: .milliseconds(30))
        defer { rig.cleanUp() }
        rig.clock.value = 1_000
        rig.streamer.firstFrameAfterSeconds = nil

        _ = try await rig.session.start(rig.request())
        rig.clock.value = 1_020
        rig.streamer.deliverFirstFrame(atUptime: 1_020)
        rig.clock.value = 1_050
        let clip = try await rig.session.stop()

        #expect(rig.pictureStates == [false, true])
        #expect(clip.durationSeconds == 30)
        #expect(clip.isFinalized)
    }

    /// The writer ending in `.failed` used to reach `Log.rec` and nothing else:
    /// the clip was reported as an ordinary finished recording over a file that
    /// is truncated or empty.
    @Test func aWriterThatFailedToCloseIsReportedAndNotOnlyLogged() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.writerFactory.failureMessage = "the writer gave up"

        _ = try await rig.session.start(rig.request())
        _ = try? await rig.session.stop()

        #expect(rig.writeFailures == ["the writer gave up"])
    }

    // MARK: - Stops the engine makes on its own (ADR 0011 D7, D8)

    /// The shared window closed. CORE's `onStreamFailure` only clears the
    /// controller's state, so the engine has to close the file and publish the
    /// finished clip itself — and it has to do that **first**, or a perfectly
    /// good file would be reported as interrupted at the next launch.
    @Test func aDeadStreamFinalizesTheClipBeforeItReportsTheFailure() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.clock.value = 100
        _ = try await rig.session.start(rig.request())
        rig.clock.value = 130

        rig.streamer.die(message: nil)
        try await rig.settle()

        #expect(rig.order.first == "clip")
        #expect(rig.order.last == "failure")
        let clip = try #require(rig.selfFinished.first)
        #expect(clip.isFinalized)
        #expect(clip.durationSeconds == 30)
        #expect(rig.writerFactory.writers.first?.finished == true)
        #expect(!rig.failures.isEmpty)
        #expect(!rig.session.isBusy)
    }

    /// ADR 0011 D8's running floor stops the **clip**, finalizing it, and says
    /// in both languages that the meeting's audio is still recording. Nothing
    /// here can stop the audio.
    @Test func theRunningDiskFloorStopsTheClipAndSaysTheAudioKeepsGoing() async throws {
        let rig = try Rig(diskPollInterval: .milliseconds(10))
        defer { rig.cleanUp() }
        _ = try await rig.session.start(rig.request())
        rig.freeBytes = 900_000_000

        try await rig.settle()

        #expect(rig.selfFinished.count == 1)
        #expect(rig.selfFinished.first?.isFinalized == true)
        #expect(rig.failures == [ScreenRecorderDisk.stoppedForDiskMessage])
        #expect(rig.writerFactory.writers.first?.finished == true)
    }

    /// Two clips in one meeting, which ADR 0011 D3 allows. The second never
    /// reuses the first one's number.
    @Test func aSecondClipIsAcceptedAfterTheFirstFinishes() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        _ = try await rig.session.start(rig.request())
        _ = try await rig.session.stop()

        let second = ScreenCaptureRequest(quality: .highDefinition, folder: rig.folder,
                                          fileName: "screen-02-hd.mp4")
        _ = try await rig.session.start(second)
        let clip = try await rig.session.stop()

        #expect(clip.fileName == "screen-02-hd.mp4")
        #expect(clip.quality == .highDefinition)
        #expect(rig.writerFactory.madeURLs.count == 2)
    }

    @Test func onlyOneClipRecordsAtATime() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        _ = try await rig.session.start(rig.request())
        await #expect(throws: ScreenRecorderSessionError.self) {
            _ = try await rig.session.start(rig.request())
        }
    }

    // MARK: - The ordering gate (ADR 0011 D8)

    /// The gate is a **wait, never a cancel**: the clip is finalized, its
    /// metadata published, and only then is the engine idle — which is what
    /// makes it safe for `finalize` to hand the folder to the pipeline.
    @Test func settlingFinalizesARunningClipAndLeavesNothingBusy() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let center = rig.center()
        rig.clock.value = 10
        await center.controller.start()
        #expect(center.isBusy)
        rig.clock.value = 25

        await center.settle()

        #expect(!center.isBusy)
        #expect(rig.recorded.count == 2, "one entry at start, one when it finished")
        let finished = try #require(rig.recorded.last)
        #expect(finished.isFinalized)
        #expect(finished.durationSeconds == 15)
    }

    /// The entry published the moment capture begins is what makes a clip
    /// interrupted by a crash recognisable at the next launch: it carries the
    /// offset — the one value a file cannot carry — and no duration.
    @Test func theEntryIsPublishedWithItsOffsetBeforeTheWriterFinishes() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let center = rig.center()
        rig.clock.value = rig.timeline.audioStartUptime + 60

        await center.controller.start()

        let pending = try #require(rig.recorded.first)
        #expect(!pending.isFinalized)
        #expect(pending.durationSeconds == nil)
        #expect(pending.startOffsetSeconds == 60)
    }

    /// A clip the engine closed by itself still reaches `session.json` complete,
    /// offset included — the engine never knew the meeting's timeline, so the
    /// centre puts the offset back from the entry published at the start.
    @Test func aSelfFinishedClipKeepsTheOffsetTheControllerMeasured() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let center = rig.center()
        rig.clock.value = rig.timeline.audioStartUptime + 90
        await center.controller.start()
        rig.clock.value = rig.timeline.audioStartUptime + 120

        rig.streamer.die(message: nil)
        try await rig.settle()

        let finished = try #require(rig.recorded.last)
        #expect(finished.isFinalized)
        #expect(finished.startOffsetSeconds == 90)
        #expect(finished.durationSeconds == 30)
    }

    @Test func audioStopAndQuitCompletionsWaitUntilTheClipIsFiled() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let center = rig.center()
        let latch = FinishLatch()
        rig.writerFactory.finishLatch = latch
        await center.controller.start()

        var callbacks: [String] = []
        for name in ["audio", "quit"] {
            ScreenRecorderCenter.afterClosingClips(in: center) {
                #expect(rig.recorded.last?.isFinalized == true)
                #expect(!center.isBusy)
                callbacks.append(name)
            }
        }
        for _ in 0..<500 where rig.writerFactory.writers.first?.isFinishing != true {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(rig.writerFactory.writers.first?.isFinishing == true)
        #expect(callbacks.isEmpty)
        latch.open()
        for _ in 0..<500 where callbacks.count < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(Set(callbacks) == ["audio", "quit"])
        #expect(rig.streamer.stopCount == 1)

        var immediate = false
        ScreenRecorderCenter.afterClosingClips(in: center) { immediate = true }
        #expect(immediate)
    }

    /// The window this gate exists for: the clip has stopped being the active
    /// one, but its file is not closed yet. Going idle here is exactly what
    /// would let the folder be renamed, or the app quit, under a live writer.
    @Test func theGateStaysBusyWhileTheFileIsStillClosing() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let latch = FinishLatch()
        rig.writerFactory.finishLatch = latch
        _ = try await rig.session.start(rig.request())

        let closing = Task { try await rig.session.stop() }
        var closingTheFile = false
        for _ in 0..<500 where !closingTheFile {
            try await Task.sleep(for: .milliseconds(2))
            closingTheFile = rig.writerFactory.writers.first?.isFinishing == true
        }
        #expect(closingTheFile, "the writer never reached finish()")
        #expect(rig.session.isBusy, "the clip's file is still being closed")
        #expect(rig.session.activeFolder?.path == rig.folder.path,
                "the folder is still named while the file is open, so a refile waits")

        latch.open()
        _ = try await closing.value
        #expect(!rig.session.isBusy)
        #expect(rig.session.activeFolder == nil)
    }

    // MARK: - Where the entry is written

    /// A clip that finishes *after* `RecordingService` let go of the session has
    /// nowhere to be written unless it was told where, so every entry carries
    /// the folder the file is in — captured when the clip started.
    @Test func everyClipEntryArrivesWithTheFolderItIsBeingWrittenInto() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let center = rig.center()

        await center.controller.start()
        await center.settle()

        #expect(rig.recordedFolders.count == 2, "one entry at start, one when it finished")
        #expect(rig.recordedFolders.allSatisfy {
            $0?.standardizedFileURL == rig.folder.standardizedFileURL
        })
    }

    /// Including the clip the engine closed by itself, which is the case the
    /// fallback exists for: the stream died, the meeting is over, and nothing
    /// else knows where that file lives.
    @Test func aSelfFinishedClipAlsoArrivesWithItsFolder() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let center = rig.center()
        await center.controller.start()

        rig.streamer.die(message: nil)
        try await rig.settle()

        #expect(rig.recordedFolders.count == 2)
        #expect(rig.recordedFolders.last??.standardizedFileURL == rig.folder.standardizedFileURL)
    }

    // MARK: - Refile scoping

    /// A move of the folder being recorded into waits for the clip to be closed
    /// — renaming a folder under a live writer is the thing this gate exists to
    /// prevent.
    @Test func aRefileWaitsForAClipInTheFolderBeingMoved() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let center = rig.center()
        rig.clock.value = 10
        await center.controller.start()
        #expect(center.isBusy)
        rig.clock.value = 40

        // Deliberately the file-form URL, without the trailing slash: that is
        // what `RecordingSession.folderURL` hands the library when the folder
        // is not on disk at the moment it is built.
        await center.settleBeforeRefiling(folder: URL(fileURLWithPath: rig.folder.path,
                                                      isDirectory: false))

        #expect(!center.isBusy)
        #expect(rig.recorded.last?.isFinalized == true)
        #expect(rig.recorded.last?.durationSeconds == 30)
    }

    /// And a move of some *other* meeting's folder neither waits for this clip
    /// nor stops it: the next meeting's capture is none of its business.
    @Test func aRefileOfAnotherFolderLeavesARunningClipAlone() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let center = rig.center()
        await center.controller.start()
        let somebodyElse = rig.root.appendingPathComponent("another-session", isDirectory: true)

        await center.settleBeforeRefiling(folder: somebodyElse)

        #expect(center.isBusy, "the clip belongs to a different meeting")
        #expect(rig.recorded.count == 1, "nothing was finalized")
        await center.settle()
    }

    /// Every path releases the gate. A clip whose writer failed to close still
    /// leaves the engine idle, because a leaked busy token would block the
    /// audio's own finalize — and with it the transcript pipeline and the quit.
    @Test func theGateIsReleasedEvenWhenTheWriterFails() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.writerFactory.failureMessage = "the writer gave up"
        _ = try await rig.session.start(rig.request())
        _ = try? await rig.session.stop()
        #expect(!rig.session.isBusy)

        let center = rig.center()
        await center.settle()
        #expect(!center.isBusy)
    }

    /// And a start that threw leaves nothing behind either.
    @Test func theGateIsReleasedWhenTheStreamRefusesToStart() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.streamer.startFails = true

        await #expect(throws: (any Error).self) { _ = try await rig.session.start(rig.request()) }

        #expect(!rig.session.isBusy)
        #expect(rig.writerFactory.writers.first?.cancelled == true)
    }
}

// MARK: - Fakes

/// One capture's worth of world: a temporary session folder, a clock the test
/// moves by hand, and the three seams the engine is built on.
@MainActor
private final class Rig {
    let root: URL
    let folder: URL
    let clock = Clock()
    let picker = FakePicker()
    let streamer = FakeStreamer()
    let writerFactory = FakeWriterFactory()
    let timeline = ScreenClipTimeline(audioStartUptime: 1_000, audioStartWallClock: Date())
    var freeBytes: Int64? = 50_000_000_000
    var selfFinished: [ScreenClip] = []
    var failures: [String] = []
    var abandoned: [String] = []
    var writeFailures: [String] = []
    /// Whether the surface was sending a picture, each time that changed.
    var pictureStates: [Bool] = []
    /// How many times the controller's state moved, so the hook the menu bar
    /// hangs off is exercised without a status bar.
    var stateChanges = 0
    /// What the Center was asked to say about a clip's file, so the default
    /// route to the app's singleton is never taken from a test.
    var reportedProblems: [ScreenRecordingProblem] = []
    var recorded: [ScreenClip] = []
    /// The folder each entry was handed, in step with `recorded`. It is the one
    /// thing a clip that lands after the session was released cannot look up.
    var recordedFolders: [URL?] = []
    var removedFolders: [URL?] = []
    var order: [String] = []
    private(set) var session: ScreenRecorderSession!

    final class Clock {
        var value: TimeInterval = 0
    }

    init(firstFrameTimeout: Duration = .seconds(1),
         diskPollInterval: Duration = .seconds(60)) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-screen-engine-\(UUID().uuidString)", isDirectory: true)
        folder = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        picker.clock = clock
        streamer.clock = clock
        session = ScreenRecorderSession(picker: picker, streamer: streamer,
                                        writerFactory: writerFactory,
                                        excludedBundleIDs: ["cl.gabriel.hall-e"],
                                        excludedWindowIDs: { [7, 9] },
                                        availableBytes: { [unowned self] _ in self.freeBytes },
                                        now: { [unowned self] in self.clock.value },
                                        firstFrameTimeout: firstFrameTimeout,
                                        diskPollInterval: diskPollInterval)
        session.onClipSelfFinished = { [unowned self] clip in
            self.order.append("clip")
            self.selfFinished.append(clip)
        }
        session.onStreamFailure = { [unowned self] message in
            self.order.append("failure")
            self.failures.append(message)
        }
        session.onClipAbandoned = { [unowned self] name in self.abandoned.append(name) }
        session.onClipWriteFailure = { [unowned self] message in self.writeFailures.append(message) }
        session.onPictureStateChanged = { [unowned self] has in self.pictureStates.append(has) }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func request(_ quality: ScreenClipQuality = .light) -> ScreenCaptureRequest {
        ScreenCaptureRequest(quality: quality, folder: folder,
                             fileName: ScreenClipStore.fileName(index: 1, quality: quality))
    }

    /// A centre wired to this rig, with `session.json` writes captured rather
    /// than performed — nothing in this suite may reach the real library.
    func center() -> ScreenRecorderCenter {
        let center = ScreenRecorderCenter(
            engine: session,
            context: { [unowned self] in
                ScreenRecordingContext(isMacAppStore: false, isMeetingRecording: true,
                                       sessionFolder: self.folder, recordedClips: [],
                                       timeline: self.timeline)
            },
            recordClip: { [unowned self] clip, folder in
                self.recorded.append(clip)
                self.recordedFolders.append(folder)
                return true
            },
            removeClip: { [unowned self] name, folder in
                self.abandoned.append(name)
                self.removedFolders.append(folder)
            },
            // Never the defaults, which reach `ScreenRecordingCenter.shared`:
            // this suite may not touch the app's singleton.
            reportProblem: { [unowned self] problem, _ in self.reportedProblems.append(problem) },
            stateChanged: { [unowned self] in self.stateChanges += 1 },
            pictureStateChanged: { [unowned self] has in self.pictureStates.append(has) })
        return center
    }

    /// Lets the engine's own `Task`s run to completion. Everything the engine
    /// does off the call stack happens on the main actor, so a handful of yields
    /// is enough; the loop stops as soon as nothing is busy.
    func settle() async throws {
        for _ in 0..<400 {
            try await Task.sleep(for: .milliseconds(5))
            if !session.isBusy { return }
        }
        Issue.record("the engine never became idle")
    }
}

@MainActor
private final class FakePickedSurface: ScreenRecorderPickedSurface {
    let surface: ScreenRecorderSurface
    init(_ surface: ScreenRecorderSurface) { self.surface = surface }
}

@MainActor
private final class FakePicker: ScreenRecorderSurfacePicking {
    enum Result { case picked, dismissed, failed }
    struct Failure: LocalizedError { var errorDescription: String? { "the picker could not open" } }

    var result: Result = .picked
    /// How long the user spends choosing, on the monotonic clock.
    var pickerCostsSeconds: TimeInterval = 0
    var surface = ScreenRecorderSurface(kind: .window,
                                        pointSize: CGSize(width: 1440, height: 900),
                                        pointPixelScale: 2,
                                        owningAppName: "Google Chrome")
    var clock: Rig.Clock?
    private(set) var pickCount = 0
    private(set) var lastExcludedBundleIDs: [String] = []
    private(set) var lastExcludedWindowIDs: [UInt32] = []

    func pick(excludedBundleIDs: [String],
              excludedWindowIDs: [UInt32]) async throws -> ScreenRecorderPickedSurface? {
        pickCount += 1
        lastExcludedBundleIDs = excludedBundleIDs
        lastExcludedWindowIDs = excludedWindowIDs
        clock?.value += pickerCostsSeconds
        switch result {
        case .picked: return FakePickedSurface(surface)
        case .dismissed: return nil
        case .failed: throw Failure()
        }
    }

    func cancelPicking() { result = .dismissed }
}

@MainActor
private final class FakeStreamer: ScreenRecorderStreaming {
    struct Failure: LocalizedError { var errorDescription: String? { "the stream refused to start" } }

    var onFirstFrame: ((TimeInterval) -> Void)?
    var onStopped: ((String?) -> Void)?
    var startFails = false
    /// `nil` stands for a surface that never produces a frame.
    var firstFrameAfterSeconds: TimeInterval? = 0
    var clock: Rig.Clock?
    /// Kept so a frame can be delivered after `start` returned.
    private var writer: ScreenRecorderVideoWriting?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var lastConfiguration: ScreenRecorderStreamConfiguration?

    func start(surface: ScreenRecorderPickedSurface, writer: ScreenRecorderVideoWriting,
               configuration: ScreenRecorderStreamConfiguration) async throws {
        startCount += 1
        lastConfiguration = configuration
        self.writer = writer
        if startFails { throw Failure() }
        guard let delay = firstFrameAfterSeconds, let clock else { return }
        clock.value += delay
        (writer as? FakeWriter)?.frames += 1
        onFirstFrame?(clock.value)
    }

    func stop() async throws { stopCount += 1 }

    /// A first frame that lands after `start` returned — the late picture the
    /// first-frame wait no longer tears the clip down for.
    func deliverFirstFrame(atUptime uptime: TimeInterval) {
        (writer as? FakeWriter)?.frames += 1
        onFirstFrame?(uptime)
    }

    /// The shared window closed, or the display went away.
    func die(message: String?) { onStopped?(message) }
}

/// A gate the test opens by hand, so "the file is still closing" is a state the
/// test controls rather than a race between two sleeps.
private final class FinishLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiting: CheckedContinuation<Void, Never>?

    func wait() async {
        lock.lock()
        if opened {
            lock.unlock()
            return
        }
        await withCheckedContinuation { continuation in
            waiting = continuation
            lock.unlock()
        }
    }

    func open() {
        lock.lock()
        opened = true
        let continuation = waiting
        waiting = nil
        lock.unlock()
        continuation?.resume()
    }
}

private final class FakeWriter: ScreenRecorderVideoWriting, @unchecked Sendable {
    let outputURL: URL
    var frames = 0
    var firstFrameUptime: TimeInterval?
    var bytes: Int64?
    var failureMessage: String?
    /// Held open while the file is "still closing" — the window the gate covers.
    var finishLatch: FinishLatch?
    /// True from the moment `finish()` is entered until it returns.
    private(set) var isFinishing = false
    private(set) var finished = false
    private(set) var cancelled = false

    init(url: URL, bytes: Int64?, failureMessage: String?, finishLatch: FinishLatch?) {
        outputURL = url
        self.bytes = bytes
        self.failureMessage = failureMessage
        self.finishLatch = finishLatch
    }

    var hasMedia: Bool { frames > 0 }

    @discardableResult
    func append(_ sampleBuffer: CMSampleBuffer) -> Bool { frames += 1; return true }

    func finish() async -> ScreenRecorderWriterResult {
        isFinishing = true
        if let finishLatch { await finishLatch.wait() }
        isFinishing = false
        finished = true
        return ScreenRecorderWriterResult(bytes: bytes, failureMessage: failureMessage)
    }

    func cancel() { cancelled = true }
}

private final class FakeWriterFactory: ScreenRecorderWriterMaking, @unchecked Sendable {
    var bytes: Int64? = 1_000
    var failureMessage: String?
    var finishLatch: FinishLatch?
    private(set) var madeURLs: [URL] = []
    private(set) var writers: [FakeWriter] = []
    /// The size each clip is reported as, so the pixel size the presets worked
    /// out is observable without an encoder.
    private(set) var pixelSizes: [CGSize] = []

    func makeWriter(url: URL, pixelSize: CGSize,
                    settings: ScreenClipSettings) throws -> ScreenRecorderVideoWriting {
        let writer = FakeWriter(url: url, bytes: bytes, failureMessage: failureMessage,
                                finishLatch: finishLatch)
        madeURLs.append(url)
        writers.append(writer)
        pixelSizes.append(pixelSize)
        return writer
    }
}
