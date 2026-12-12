import Testing
import Foundation
import CoreMedia
@testable import HallE

// Slice LIFECYCLE — ADR 0011 D3, D5 and D8. The integration pass over the
// merged core/engine/notice/ui slices, pinning the five defects the independent
// reviews found that no slice could fix from inside itself:
//
//   1. a clip is indexed against the meeting it was *written into*, never
//      against whichever session happens to be live when it finishes;
//   2. the picker can outlive its meeting, so the surface the user finally
//      chose is checked against the same session folder the clip was started
//      for, not merely against "some meeting is recording";
//   3. a clip whose start was never published — the stream died before the
//      first frame — still reaches `session.json` with an offset, derived from
//      its own measured length rather than guessed or silently zeroed;
//   4. a malformed `screenClips` entry can never take a whole `session.json`
//      down with it, because `RecordingStore` drops a session it cannot decode;
//   5. a crafted clip name can never trap `nextFileName` on overflow.
//
// Nothing here opens a screen, a picker or a recorder, and nothing reaches
// `AppPaths.recordingsDir`: the engine is driven through its own fakes under a
// temporary folder, and everything else is a pure value.

// MARK: - 4. A malformed entry never costs the session

@Suite("Screen clips · a bad entry never fails the session decode")
struct ScreenClipLenientDecodingTests {

    /// The shape the reviewer named: `RecordingSession`'s conformance is
    /// compiler-synthesized, so it decodes `screenClips` with a plain
    /// `decodeIfPresent([ScreenClip].self, …)` that does not catch a
    /// per-element failure. One element that is not an object at all used to
    /// throw out of `container(keyedBy:)` and take the array — and with it the
    /// whole session — down.
    @Test func anEntryThatIsNotAnObjectDecodesAsAClipThatNamesNothing() throws {
        let json = Data("""
        [
          {"fileName":"screen-01-light.mp4","quality":"light","durationSeconds":12.5},
          "screen-02-hd.mp4",
          {"fileName":"screen-03-hd.mp4","quality":"hd"}
        ]
        """.utf8)

        let clips = try JSONDecoder().decode([ScreenClip].self, from: json)

        #expect(clips.count == 3)
        #expect(clips[0].fileName == "screen-01-light.mp4")
        #expect(clips[0].durationSeconds == 12.5)
        // The stray string names nothing, which is the state every consumer
        // already drops.
        #expect(clips[1].fileName.isEmpty)
        #expect(!ScreenClipStore.isClipFileName(clips[1].fileName))
        // And the good clip *after* it still arrives, which is the whole point:
        // the failure is contained to its own element.
        #expect(clips[2].fileName == "screen-03-hd.mp4")
        #expect(clips[2].quality == .highDefinition)
    }

    /// Numbers, nulls and nested arrays go the same way rather than throwing.
    @Test func everyNonObjectShapeIsContained() throws {
        for bad in ["42", "null", "[1,2]", "true", "\"\""] {
            let json = Data("[\(bad),{\"fileName\":\"screen-01-light.mp4\",\"quality\":\"light\"}]".utf8)
            let clips = try JSONDecoder().decode([ScreenClip].self, from: json)
            #expect(clips.count == 2, "threw or dropped on \(bad)")
            #expect(clips[0].fileName.isEmpty)
            #expect(clips[1].fileName == "screen-01-light.mp4")
        }
    }

    /// The real stake: the session around the clips survives, so the meeting
    /// keeps its transcript status instead of disappearing from the library.
    @Test func theSessionAroundAMalformedClipStillDecodes() throws {
        let meeting = LocalCaptureEvent(adHocTitle: "Cliente", startedAt: Date())
        let session = RecordingSession(event: AdHocMeeting.recordingEvent(for: meeting),
                                       notePath: nil, sourceKind: .manual)
        var object = try JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(session)) as! [String: Any]
        object["screenClips"] = ["screen-01-light.mp4"]
        let data = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(RecordingSession.self, from: data)

        #expect(decoded.id == session.id)
        #expect(decoded.eventTitle == session.eventTitle)
        #expect(decoded.screenClips?.count == 1)
        #expect(decoded.screenClips?.first?.fileName.isEmpty == true)
    }

    /// Leniency is not laxity: a well-formed entry still round-trips whole.
    @Test func awellFormedEntryIsUnaffected() throws {
        let clip = ScreenClip(fileName: "screen-07-hd.mp4", quality: .highDefinition,
                              startOffsetSeconds: 91.5, durationSeconds: 44,
                              bytes: 1_234, surfaceKind: .display, owningAppName: "Chrome")
        let decoded = try JSONDecoder().decode(ScreenClip.self,
                                               from: try JSONEncoder().encode(clip))
        #expect(decoded == clip)
    }
}

// MARK: - 5. Naming cannot trap

@Suite("Screen clips · clip numbering cannot overflow")
struct ScreenClipNamingOverflowTests {

    /// `nextFileName` takes `max() + 1` of every index it can parse, so a name
    /// that parses to `Int.max` used to trap. Bounding the digit run is what
    /// keeps such a name from being one of ours in the first place.
    @Test func aNameWhoseNumberWouldOverflowIsNotOneOfOurs() {
        for crafted in ["screen-9223372036854775807-light.mp4",
                        "screen-9223372036854775808-hd.mp4",
                        "screen-0000000000000000001-light.mp4"] {
            #expect(!ScreenClipStore.isClipFileName(crafted), "accepted \(crafted)")
            #expect(ScreenClipStore.index(ofClipFileName: crafted) == nil)
        }
    }

    /// And such a file on disk, or such an entry in the metadata, does not
    /// derail the numbering: it is simply not counted.
    @Test func aCraftedNameNeitherTrapsNorStealsTheNextNumber() {
        let crafted = "screen-9223372036854775807-light.mp4"
        #expect(ScreenClipStore.nextFileName(quality: .light, existingFileNames: [crafted])
                == "screen-01-light.mp4")
        #expect(ScreenClipStore.nextFileName(
            quality: .highDefinition,
            existingFileNames: [crafted, "screen-04-light.mp4"]) == "screen-05-hd.mp4")
        #expect(ScreenClipStore.nextFileName(
            quality: .light, existingFileNames: [],
            recorded: [ScreenClip(fileName: crafted, quality: .light)]) == "screen-01-light.mp4")
    }

    /// The bound is where it was put, not lower: a number right at the limit is
    /// still a clip.
    @Test func theLongestAllowedNumberIsStillAClip() {
        let longest = ScreenClipStore.fileName(index: ScreenClipStore.maximumIndex, quality: .light)
        #expect(longest == "screen-999999999-light.mp4")
        #expect(ScreenClipStore.isClipFileName(longest))
        #expect(ScreenClipStore.index(ofClipFileName: longest) == ScreenClipStore.maximumIndex)
    }

    /// The invariant the bound must not break: a name this type *generates* is
    /// always a name it accepts. One it made but refused would be invisible to
    /// `rebuild`, `audit`, the deletion guard and every notice — the same
    /// failure the bound exists to prevent, arrived at from the other side.
    @Test func everyGeneratedNameIsANameWeAccept() {
        for index in [1, 2, 9, 10, 99, 100, 1_000, ScreenClipStore.maximumIndex,
                      ScreenClipStore.maximumIndex + 1, Int.max] {
            for quality in ScreenClipQuality.allCases {
                let name = ScreenClipStore.fileName(index: index, quality: quality)
                #expect(ScreenClipStore.isClipFileName(name), "generated but refused: \(name)")
                #expect(ScreenClipStore.quality(ofClipFileName: name) == quality)
            }
        }
        // And the same holds for the name chosen after a clip at the cap.
        let next = ScreenClipStore.nextFileName(quality: .light,
                                                existingFileNames: ["screen-999999999-light.mp4"])
        #expect(next == "screen-01-light.mp4")
        #expect(ScreenClipStore.nextFileName(quality: .light,
                    existingFileNames: ["screen-01-hd.mp4", "screen-999999999-light.mp4"],
                    recorded: [ScreenClip(fileName: "screen-02-light.mp4", quality: .light)])
                    == "screen-03-light.mp4")
    }

    /// Ordinary names are untouched by the bound.
    @Test func ordinaryNamesAreUnaffected() {
        #expect(ScreenClipStore.isClipFileName("screen-01-light.mp4"))
        #expect(ScreenClipStore.isClipFileName("screen-100-hd.mp4"))
        #expect(ScreenClipStore.nextFileName(quality: .light,
                                             existingFileNames: ["screen-01-light.mp4",
                                                                 "screen-02-hd.mp4"])
                == "screen-03-light.mp4")
    }
}

// MARK: - 2. The picker can outlive its meeting

@Suite("Screen recording · the surface is checked against the clip's own meeting")
@MainActor
struct ScreenRecordingPickerIdentityTests {

    /// The defect: the post-picker recheck asked only whether *some* meeting
    /// was recording with *a* session folder. A meeting that stopped and was
    /// replaced while the picker was up therefore passed, and the clip — whose
    /// file is in the first meeting's folder — was published against the
    /// second, whose notice would then name a file that is not in its folder.
    @Test func aMeetingReplacedWhileThePickerWasUpKeepsNoClip() async throws {
        let world = try PickerWorld()
        defer { world.cleanUp() }
        let next = world.root.appendingPathComponent("second-meeting", isDirectory: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        // Still recording when the picker returns — but a different meeting.
        world.backend.whileChoosing = { world.folder = next }

        let controller = world.controller()
        await controller.start()

        #expect(controller.state == .unavailable(reason: ScreenRecordingAvailability.meetingChangedReason))
        #expect(controller.clips.isEmpty)
        #expect(controller.activeClip == nil)
        #expect(world.started.isEmpty, "a clip was published against the wrong meeting")
        // The clip is ended, not left running, and its seconds of video go with
        // it — otherwise they would surface later as a clip recovered from disk.
        #expect(world.backend.stopCount == 1)
        #expect(!FileManager.default.fileExists(
            atPath: world.firstFolder.appendingPathComponent(world.backend.lastFileName ?? "x").path))
    }

    /// The meeting ending outright keeps the answer it already had, so the
    /// control still says what to do rather than reporting a changed meeting.
    @Test func aMeetingThatSimplyEndedStillSaysWhatToDo() async throws {
        let world = try PickerWorld()
        defer { world.cleanUp() }
        world.backend.whileChoosing = { world.isMeetingRecording = false }

        let controller = world.controller()
        await controller.start()

        #expect(controller.state == .unavailable(reason: ScreenRecordingAvailability.noMeetingReason))
        #expect(world.started.isEmpty)
    }

    /// The same meeting throughout is the ordinary case and must be untouched.
    @Test func theSameMeetingThroughoutPublishesTheClip() async throws {
        let world = try PickerWorld()
        defer { world.cleanUp() }

        let controller = world.controller()
        await controller.start()

        #expect(controller.state.isRecording)
        #expect(world.started.count == 1)
        #expect(world.backend.stopCount == 0)
    }

    /// Every string this pass added exists in both languages, like the rest of
    /// the app's copy, and says something different from "start the meeting".
    @Test func theChangedMeetingReasonIsBilingual() {
        let english = PublicUICopy.$languageOverride.withValue("en") {
            [ScreenRecordingAvailability.meetingChangedReason,
             ScreenRecordingAvailability.noMeetingReason]
        }
        let spanish = PublicUICopy.$languageOverride.withValue("es") {
            [ScreenRecordingAvailability.meetingChangedReason,
             ScreenRecordingAvailability.noMeetingReason]
        }
        #expect(english[0] != spanish[0])
        #expect(!english[0].isEmpty && !spanish[0].isEmpty)
        #expect(english[0] != english[1])
        #expect(spanish[0] != spanish[1])
    }
}

// MARK: - 1 and 3. What the engine hands back, and where it is filed

@Suite("Screen recording · a clip is filed against the folder it was written into")
@MainActor
struct ScreenClipFilingTests {

    /// The reviewer's P3, reproduced through the engine: the stream dies after
    /// a frame was appended but before `onFirstFrame` was delivered, so
    /// `start()` returns nil, the controller never publishes a start, and the
    /// Center has no measured offset to merge back. The clip used to reach
    /// `session.json` with no offset at all and no flag saying so.
    @Test func aClipWhoseStartWasNeverPublishedStillGetsAnOffset() async throws {
        let rig = try EngineRig()
        defer { rig.cleanUp() }
        rig.timeline = ScreenClipTimeline(audioStartUptime: 10, audioStartWallClock: Date())
        rig.clock.value = 80
        rig.streamer.appendsAFrameThenDies = true
        rig.streamer.advanceOnStopSeconds = 30
        // The close may finish well after the last frame.
        rig.writerFactory.onFinish = { rig.clock.value += 200 }

        let center = rig.center()
        await center.controller.start()
        // The engine returned nil: the clip was closed from under `start`, so
        // the controller never published it and never went to `.recording`.
        #expect(!center.controller.state.isRecording)
        #expect(center.controller.activeClip == nil)
        try await rig.settle()

        let clip = try #require(rig.recorded.last)
        #expect(clip.durationSeconds == 30)
        #expect(clip.startOffsetSeconds == 70)
        #expect(rig.clock.value == 310)
        // And it is filed against the folder the file is actually in.
        #expect(rig.recordedFolders.last??.standardizedFileURL.path
                == rig.folder.standardizedFileURL.path)
    }

    /// The clip keeps the timeline captured with its own folder, even if a
    /// different meeting becomes current before the writer completes.
    @Test func aReplacementMeetingCannotChangeTheFirstFrameOffset() async throws {
        let rig = try EngineRig()
        defer { rig.cleanUp() }
        rig.timeline = ScreenClipTimeline(audioStartUptime: 10, audioStartWallClock: Date())
        rig.clock.value = 80
        rig.streamer.appendsAFrameThenDies = true
        rig.streamer.advanceOnStopSeconds = 30
        // A different meeting takes over *after* the clip's file was opened in
        // this one, which is the only order that can really happen.
        rig.streamer.beforeDying = { [unowned rig] in
            rig.liveFolder = rig.root.appendingPathComponent("another", isDirectory: true)
            rig.timeline = ScreenClipTimeline(audioStartUptime: 75, audioStartWallClock: Date())
        }

        let center = rig.center()
        await center.controller.start()
        try await rig.settle()

        let clip = try #require(rig.recorded.last)
        #expect(clip.startOffsetSeconds == 70)
        // The folder is still the clip's own, which is what stops the entry
        // being written into the other meeting's session.json.
        #expect(rig.recordedFolders.last??.standardizedFileURL.path
                == rig.folder.standardizedFileURL.path)
    }

    /// The ordinary path keeps the offset the controller measured, and the
    /// merge happens before the started clip is cleared — which it did not.
    @Test func anOrdinaryClipKeepsItsMeasuredOffset() async throws {
        let rig = try EngineRig()
        defer { rig.cleanUp() }
        // The measured path reads the engine's own clock — the one the capture
        // stamps its first frame on — so the meeting's origin is anchored on
        // that clock here, fifty seconds before the clip begins.
        rig.clock.value = 100
        rig.timeline = ScreenClipTimeline(audioStartUptime: 50, audioStartWallClock: Date())

        let center = rig.center()
        await center.controller.start()
        #expect(center.controller.state.isRecording)
        await center.controller.stop()
        try await rig.settle()

        // Two writes: the entry published at start, then the finished clip.
        #expect(rig.recorded.count == 2)
        let finished = try #require(rig.recorded.last)
        #expect(finished.durationSeconds != nil)
        let offset = try #require(finished.startOffsetSeconds)
        #expect(abs(offset - 50) < 2)
        #expect(rig.recordedFolders.allSatisfy {
            $0?.standardizedFileURL.path == rig.folder.standardizedFileURL.path
        }, "a clip was filed without the folder it belongs to")
    }

    /// A clip that never got a frame is abandoned, and the removal carries the
    /// folder too — otherwise it would strip an entry out of whichever session
    /// happened to be live.
    @Test func anAbandonedClipIsRemovedFromItsOwnFolder() async throws {
        let rig = try EngineRig()
        defer { rig.cleanUp() }
        rig.streamer.diesWithoutEverCapturing = true

        let center = rig.center()
        await center.controller.start()
        try await rig.settle()

        #expect(rig.recorded.isEmpty)
        #expect(rig.removedFolders.last??.standardizedFileURL.path
                == rig.folder.standardizedFileURL.path)
    }
}

// MARK: - The quit decision

@Suite("Screen recording · the terminate guard waits, never cancels")
struct ScreenRecordingTerminationTests {

    /// ADR 0011 D8. A clip being written is a reason to wait in every
    /// combination, and the audio case subsumes the screen one because
    /// `RecordingService`'s finalize path awaits the screen gate itself.
    @Test func everyBusyCombinationWaits() {
        #expect(ScreenRecorderCenter.terminationPlan(audioBusy: false, screenBusy: false) == .now)
        #expect(ScreenRecorderCenter.terminationPlan(audioBusy: true, screenBusy: false) == .waitForAudio)
        #expect(ScreenRecorderCenter.terminationPlan(audioBusy: true, screenBusy: true) == .waitForAudio)
        #expect(ScreenRecorderCenter.terminationPlan(audioBusy: false, screenBusy: true) == .waitForScreen)
        // There is no plan that abandons a clip: the only non-waiting answer is
        // the one where nothing is being written.
        #expect(ScreenRecorderCenter.terminationPlan(audioBusy: false, screenBusy: false) != .waitForScreen)
    }
}

// MARK: - Fakes

/// A meeting the controller is told about, with a backend that can change the
/// world while the picker is "up".
@MainActor
private final class PickerWorld {
    let backend = ChoosingBackend()
    let root: URL
    let firstFolder: URL
    var folder: URL
    var isMeetingRecording = true
    var started: [ScreenClip] = []
    let timeline = ScreenClipTimeline.startingNow()

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-screen-lifecycle-\(UUID().uuidString)", isDirectory: true)
        firstFolder = root.appendingPathComponent("first-meeting", isDirectory: true)
        try FileManager.default.createDirectory(at: firstFolder, withIntermediateDirectories: true)
        folder = firstFolder
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func controller() -> ScreenRecordingController {
        let controller = ScreenRecordingController(backend: backend) { [unowned self] in
            ScreenRecordingContext(isMacAppStore: false,
                                   isMeetingRecording: self.isMeetingRecording,
                                   sessionFolder: self.isMeetingRecording ? self.folder : nil,
                                   recordedClips: [],
                                   timeline: self.timeline)
        }
        controller.onClipStarted = { [unowned self] in self.started.append($0) }
        return controller
    }
}

/// Writes the clip's file the moment the picker "returns", so the test can see
/// whether the abandoned seconds of video are taken away with the clip.
@MainActor
private final class ChoosingBackend: ScreenCaptureBackend {
    var onStreamFailure: ((String) -> Void)?
    /// Run between the picker going up and the surface coming back.
    var whileChoosing: (() -> Void)?
    private(set) var stopCount = 0
    private(set) var lastFileName: String?

    func start(_ request: ScreenCaptureRequest) async throws -> ScreenCaptureStarted? {
        lastFileName = request.fileName
        try? Data().write(to: request.folder.appendingPathComponent(request.fileName))
        await Task.yield()
        whileChoosing?()
        return ScreenCaptureStarted(surfaceKind: .window)
    }

    func stop() async throws -> ScreenClip {
        stopCount += 1
        return ScreenClip(fileName: lastFileName ?? "screen-01-light.mp4", quality: .light,
                          durationSeconds: 1)
    }
}

/// The engine, driven by fakes, wired to a Center whose `session.json` writes
/// are captured rather than performed — nothing here may reach the real library.
@MainActor
private final class EngineRig {
    final class Clock { var value: TimeInterval = 0 }

    let root: URL
    let folder: URL
    let clock = Clock()
    let picker = StubPicker()
    let streamer = DyingStreamer()
    let writerFactory = StubWriterFactory()
    let session: ScreenRecorderSession
    /// The meeting origin the Center derives a lost offset against.
    var timeline: ScreenClipTimeline = .startingNow()
    /// The folder the *live* meeting reports, which is `folder` unless a test
    /// says another meeting took over.
    var liveFolder: URL?

    var recorded: [ScreenClip] = []
    var recordedFolders: [URL?] = []
    var removedFolders: [URL?] = []

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-screen-filing-\(UUID().uuidString)", isDirectory: true)
        folder = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        streamer.clock = clock
        session = ScreenRecorderSession(picker: picker, streamer: streamer,
                                        writerFactory: writerFactory,
                                        excludedBundleIDs: ["cl.gabriel.hall-e"],
                                        excludedWindowIDs: { [] },
                                        availableBytes: { _ in 50_000_000_000 },
                                        now: { [clock] in clock.value },
                                        // Generous on purpose: every case in this rig ends the
                                        // wait by an event (a first frame, or the stream dying),
                                        // never by the deadline. At 2 s a main actor starved by
                                        // the other suites let the deadline win, and the clip was
                                        // published as recording — four spurious failures.
                                        firstFrameTimeout: .seconds(60),
                                        diskPollInterval: .seconds(60))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func center() -> ScreenRecorderCenter {
        ScreenRecorderCenter(
            engine: session,
            context: { [unowned self] in
                ScreenRecordingContext(isMacAppStore: false, isMeetingRecording: true,
                                       sessionFolder: self.liveFolder ?? self.folder,
                                       recordedClips: [], timeline: self.timeline)
            },
            recordClip: { [unowned self] clip, folder in
                self.recorded.append(clip)
                self.recordedFolders.append(folder)
                return true
            },
            removeClip: { [unowned self] _, folder in
                self.removedFolders.append(folder)
            },
            // The two hooks the app points at `ScreenRecordingCenter.shared`
            // are swallowed here: this suite drives real starts and stops, and
            // suites run in parallel around the app's singleton.
            stateChanged: {},
            pictureStateChanged: { _ in })
    }

    /// Lets the engine's own `Task`s finish. Everything it does off the call
    /// stack runs on the main actor, so yielding is enough.
    func settle() async throws {
        for _ in 0..<400 {
            try await Task.sleep(for: .milliseconds(5))
            if !session.isBusy { return }
        }
        Issue.record("the engine never became idle")
    }
}

@MainActor
private final class StubPickedSurface: ScreenRecorderPickedSurface {
    let surface: ScreenRecorderSurface
    init(_ surface: ScreenRecorderSurface) { self.surface = surface }
}

@MainActor
private final class StubPicker: ScreenRecorderSurfacePicking {
    func pick(excludedBundleIDs: [String],
              excludedWindowIDs: [UInt32]) async throws -> ScreenRecorderPickedSurface? {
        StubPickedSurface(ScreenRecorderSurface(kind: .window,
                                                pointSize: CGSize(width: 1_440, height: 900),
                                                pointPixelScale: 2))
    }
    func cancelPicking() {}
}

/// A stream that can reproduce the two races the reviews named: a frame that
/// was appended to the writer but whose `onFirstFrame` lost the ordering race
/// against `onStopped`, and a surface that dies having captured nothing.
@MainActor
private final class DyingStreamer: ScreenRecorderStreaming {
    var onFirstFrame: ((TimeInterval) -> Void)?
    var onStopped: ((String?) -> Void)?
    var clock: EngineRig.Clock?
    /// Seconds the monotonic clock jumps when the stream is stopped, so a clip
    /// has a length without a real encoder.
    var advanceOnStopSeconds: TimeInterval = 5
    /// The frame reaches the writer; the callback never arrives before the stop.
    var appendsAFrameThenDies = false
    var diesWithoutEverCapturing = false
    /// Run once the clip's file is open, just before the stream dies — the only
    /// moment at which another meeting can plausibly take over.
    var beforeDying: (() -> Void)?

    func start(surface: ScreenRecorderPickedSurface, writer: ScreenRecorderVideoWriting,
               configuration: ScreenRecorderStreamConfiguration) async throws {
        if appendsAFrameThenDies || diesWithoutEverCapturing {
            if appendsAFrameThenDies, let writer = writer as? StubWriter {
                writer.frames += 1
                writer.firstFrameUptime = clock?.value
            }
            beforeDying?()
            // Scheduled, not called: this is exactly the unsynchronized sibling
            // dispatch the real SCStream delegate makes.
            Task { @MainActor [weak self] in self?.onStopped?("the shared window closed") }
            return
        }
        (writer as? StubWriter)?.frames += 1
        onFirstFrame?(clock?.value ?? 0)
    }

    func stop() async throws { clock?.value += advanceOnStopSeconds }
}

private final class StubWriter: ScreenRecorderVideoWriting, @unchecked Sendable {
    let outputURL: URL
    var frames = 0
    var firstFrameUptime: TimeInterval?
    var onFinish: (() -> Void)?
    init(url: URL) { outputURL = url }
    var hasMedia: Bool { frames > 0 }
    @discardableResult
    func append(_ sampleBuffer: CMSampleBuffer) -> Bool { frames += 1; return true }
    func finish() async -> ScreenRecorderWriterResult {
        onFinish?()
        return ScreenRecorderWriterResult(bytes: 2_048, failureMessage: nil)
    }
    func cancel() {}
}

private final class StubWriterFactory: ScreenRecorderWriterMaking, @unchecked Sendable {
    private(set) var writers: [StubWriter] = []
    var onFinish: (() -> Void)?
    func makeWriter(url: URL, pixelSize: CGSize,
                    settings: ScreenClipSettings) throws -> ScreenRecorderVideoWriting {
        let writer = StubWriter(url: url)
        writer.onFinish = onFinish
        writers.append(writer)
        return writer
    }
}
