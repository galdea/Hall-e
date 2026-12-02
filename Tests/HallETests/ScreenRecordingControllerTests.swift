import Testing
import Foundation
@testable import HallE

/// ADR 0011 D2, D3 and D4, slice CORE. The controller is driven by a fake
/// backend, so the whole state machine and both availability rules are checked
/// without a screen, a picker or a running recorder.
@Suite("Screen recording controller")
@MainActor
struct ScreenRecordingControllerTests {

    // MARK: - Availability

    /// D2: the feature is gated off entirely in the Mac App Store build, and
    /// the Mac App Store answer wins even while a meeting is being recorded.
    @Test func theMacAppStoreBuildHasNoScreenRecording() {
        #expect(ScreenRecordingAvailability.reason(isMacAppStore: true, isMeetingRecording: true) != nil)
        #expect(ScreenRecordingAvailability.reason(isMacAppStore: true, isMeetingRecording: false)
                == ScreenRecordingAvailability.macAppStoreReason)
    }

    /// D3: no screen-only sessions. Without a meeting recording the control
    /// explains what to do first rather than simply being dead.
    @Test func withoutAMeetingRecordingTheReasonTellsTheUserWhatToDo() {
        let reason = ScreenRecordingAvailability.reason(isMacAppStore: false, isMeetingRecording: false)
        #expect(reason == ScreenRecordingAvailability.noMeetingReason)
        #expect(ScreenRecordingAvailability.reason(isMacAppStore: false, isMeetingRecording: true) == nil)
    }

    /// Both reasons are bilingual, like the rest of the app's copy.
    @Test func bothReasonsAreBilingual() {
        let english = PublicUICopy.$languageOverride.withValue("en") {
            [ScreenRecordingAvailability.macAppStoreReason, ScreenRecordingAvailability.noMeetingReason]
        }
        let spanish = PublicUICopy.$languageOverride.withValue("es") {
            [ScreenRecordingAvailability.macAppStoreReason, ScreenRecordingAvailability.noMeetingReason]
        }
        #expect(english[0].contains("Mac App Store"))
        #expect(english[1] == "Start the meeting recording first, then record the screen.")
        #expect(spanish[0].contains("Mac App Store"))
        #expect(spanish[1] == "Primero inicia la grabación de la reunión y después graba la pantalla.")
        #expect(english != spanish)
    }

    @Test func aContextWithoutASessionFolderIsNotAvailable() {
        var context = ScreenRecordingContext(isMacAppStore: false, isMeetingRecording: true)
        #expect(context.unavailableReason == ScreenRecordingAvailability.noMeetingReason)
        context.sessionFolder = URL(fileURLWithPath: "/tmp/does-not-matter")
        #expect(context.unavailableReason == nil)
    }

    // MARK: - The state machine

    @Test func aControllerWithNoMeetingStartsUnavailableAndRefusesToStart() async {
        let world = World(isMeetingRecording: false)
        let controller = world.controller()
        #expect(controller.state == .unavailable(reason: ScreenRecordingAvailability.noMeetingReason))

        await controller.start()
        #expect(world.backend.startCount == 0)
        #expect(controller.clips.isEmpty)
    }

    @Test func aMacAppStoreBuildNeverReachesTheBackend() async {
        let world = World(isMacAppStore: true)
        let controller = world.controller()
        await controller.start(quality: .highDefinition)
        #expect(world.backend.startCount == 0)
        #expect(controller.state == .unavailable(reason: ScreenRecordingAvailability.macAppStoreReason))
    }

    /// The happy path, and D4's default: `start()` with no argument asks for
    /// Light, and the name it hands the backend is the next free clip number.
    @Test func startingAndStoppingProducesAClip() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        #expect(controller.state == .idle)
        #expect(controller.preselectedQuality == .light)

        await controller.start()
        let request = try #require(world.backend.lastRequest)
        #expect(request.quality == .light)
        #expect(request.fileName == "screen-01-light.mp4")
        #expect(controller.state.isRecording)

        await controller.stop()
        #expect(controller.clips.map(\.fileName) == ["screen-01-light.mp4"])
        #expect(controller.clips.first?.surfaceKind == .window)
        #expect(controller.clips.first?.durationSeconds == 42)
        #expect(controller.state == .idle)
        #expect(world.finished.map(\.fileName) == ["screen-01-light.mp4"])
        #expect(controller.activeClip == nil)
    }

    /// The clip is published the moment capture begins, with its offset and no
    /// duration. That entry is what a crash leaves behind, and it is the only
    /// thing that distinguishes "the app was quit mid-clip" from "a video was
    /// found in the folder" at the next launch.
    @Test func theClipIsPublishedAtStartWithNoDuration() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()

        await controller.start()
        let active = try #require(controller.activeClip)
        #expect(active.fileName == "screen-01-light.mp4")
        #expect(active.startOffsetSeconds != nil)
        #expect(active.durationSeconds == nil)
        #expect(!active.isFinalized)
        #expect(world.started.map(\.fileName) == ["screen-01-light.mp4"])
    }

    /// The offset has to be measured at the first captured frame. Stamping it
    /// when the request is built would add however long the user spent in the
    /// picker, and that offset is what an AI uses to line the video up with
    /// the transcript.
    @Test func theOffsetIsMeasuredAfterThePickerNotBeforeIt() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        world.backend.pickerDelaySeconds = 30
        let controller = world.controller()

        await controller.start()
        let offset = try #require(controller.activeClip?.startOffsetSeconds)
        #expect(offset >= 30)

        await controller.stop()
        #expect(controller.clips.first?.startOffsetSeconds == offset)
    }

    /// The meeting can end while the picker is up. D3 has no screen-only
    /// sessions, so the clip that just began is ended again rather than left
    /// running against no audio.
    @Test func aMeetingThatEndsWhileThePickerIsUpStopsTheClip() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        world.backend.whileChoosing = { [unowned world] in world.isMeetingRecording = false }

        await controller.start()
        #expect(world.backend.stopCount == 1)
        #expect(controller.state == .unavailable(reason: ScreenRecordingAvailability.noMeetingReason))
        #expect(controller.activeClip == nil)
        #expect(controller.clips.isEmpty)
        // Nothing published that clip, so the few seconds the engine wrote
        // must not be left to surface later as a recovered clip.
        let orphan = try #require(world.folder).appendingPathComponent("screen-01-light.mp4")
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
    }

    /// One controller outlives a meeting. The next meeting starts its own
    /// numbering and shows its own clips, not the previous meeting's.
    @Test func asecondMeetingStartsItsOwnNumbering() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()

        await controller.start()
        await controller.stop()
        #expect(controller.clips.count == 1)

        let second = try #require(world.root).appendingPathComponent("session-2", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        world.folder = second

        await controller.start()
        #expect(world.backend.lastRequest?.fileName == "screen-01-light.mp4")
        await controller.stop()
        #expect(controller.clips.map(\.fileName) == ["screen-01-light.mp4"])
    }

    /// High definition is chosen at the moment of recording and never sticks:
    /// the next offer is Light again, because nothing wrote the choice down.
    @Test func highDefinitionIsNeverRemembered() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()

        await controller.start(quality: .highDefinition)
        #expect(world.backend.lastRequest?.fileName == "screen-01-hd.mp4")
        await controller.stop()

        #expect(controller.preselectedQuality == .light)
        await controller.start()
        #expect(world.backend.lastRequest?.quality == .light)
        // Numbering continues across qualities.
        #expect(world.backend.lastRequest?.fileName == "screen-02-light.mp4")
    }

    /// Dismissing the picker is not a failure: nothing was written, so there
    /// is no clip, no orphan and no error message.
    @Test func dismissingThePickerLeavesNoTrace() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        world.backend.startResult = .cancelled
        let controller = world.controller()

        await controller.start()
        #expect(controller.state == .idle)
        #expect(controller.clips.isEmpty)
    }

    @Test func aBackendFailureSurfacesAsAMessageAndStopsNothingElse() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        world.backend.startResult = .failure
        let controller = world.controller()

        await controller.start()
        #expect(controller.state == .failed(message: FakeBackend.failureMessage))
        #expect(controller.clips.isEmpty)
        // The meeting's audio is untouched: the controller never had a handle
        // on it, which is the point of injecting the context.
        #expect(world.isMeetingRecording)
    }

    /// A stream that dies on its own — the shared window was closed — reaches
    /// the in-app banner through `state`, and never a notification.
    @Test func aStreamFailureEndsTheClipWithoutEndingTheMeeting() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        await controller.start()

        world.backend.onStreamFailure?("The shared window closed.")
        await Task.yield()
        #expect(controller.state == .failed(message: "The shared window closed."))
        #expect(world.isMeetingRecording)
        #expect(controller.activeClip == nil)
        // The entry published at start stays behind with no duration, which is
        // how the half-written file is recognised as unfinalized at launch.
        #expect(world.started.count == 1)
        #expect(world.started.first?.durationSeconds == nil)
        #expect(world.finished.isEmpty)
    }

    /// D2, from the capability side: the Mac App Store build turns the whole
    /// feature off, exactly as it does process-tap system-audio capture.
    @Test func theCapabilityFlagMirrorsTheBuildFlavour() {
        #expect(DistributionCapabilities.supportsScreenRecording == !DistributionCapabilities.isMacAppStore)
        #expect(ScreenRecordingContext(isMeetingRecording: true,
                                       sessionFolder: URL(fileURLWithPath: "/tmp/x")).unavailableReason
                == (DistributionCapabilities.supportsScreenRecording
                    ? nil : ScreenRecordingAvailability.macAppStoreReason))
    }

    /// D3 again, from the other side: when the meeting's audio stops, a clip
    /// that is still running is finalized rather than abandoned.
    @Test func stoppingTheMeetingFinalizesARunningClip() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        await controller.start()
        #expect(controller.state.isRecording)

        world.isMeetingRecording = false
        await controller.meetingRecordingDidStop()
        #expect(world.backend.stopCount == 1)
        #expect(controller.clips.count == 1)
        #expect(controller.state == .unavailable(reason: ScreenRecordingAvailability.noMeetingReason))
    }

    /// The hook the UI must use: the clip is finalized *before* the audio
    /// stops, because once `RecordingService` hands the finished session to
    /// the pipeline a clip recorded afterwards is dropped or overwritten.
    @Test func finalizingBeforeTheAudioStopsIsWhatTheUIShouldCall() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        await controller.start()

        await controller.meetingRecordingWillStop()
        #expect(world.backend.stopCount == 1)
        #expect(world.finished.count == 1)
        // The meeting is still running at this point — that is the whole point.
        #expect(world.isMeetingRecording)
        #expect(controller.state == .idle)
    }

    /// A refresh must never abandon a half-written file, so it leaves a busy
    /// controller alone.
    @Test func refreshingAvailabilityNeverInterruptsAClip() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        await controller.start()

        world.isMeetingRecording = false
        controller.refreshAvailability()
        #expect(controller.state.isRecording)
        #expect(world.backend.stopCount == 0)
    }

    /// The stand-in used until the engine slice lands fails cleanly rather
    /// than pretending to record.
    @Test func theUnavailableBackendRefusesWithAMessage() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = ScreenRecordingController(backend: UnavailableScreenCaptureBackend(),
                                                   context: { world.context() })
        await controller.start()
        if case .failed(let message) = controller.state {
            #expect(!message.isEmpty)
        } else {
            Issue.record("expected a failure, got \(controller.state)")
        }
        #expect(controller.clips.isEmpty)
    }
}

// MARK: - Fakes

/// A meeting the controller is told about, rather than one it goes looking for.
@MainActor
private final class World {
    let backend = FakeBackend()
    var isMacAppStore: Bool
    var isMeetingRecording: Bool
    var folder: URL?
    var root: URL?
    var started: [ScreenClip] = []
    var finished: [ScreenClip] = []
    /// One origin for the whole fake meeting, like a real capture has.
    let timeline = ScreenClipTimeline.startingNow()

    init(isMacAppStore: Bool = false, isMeetingRecording: Bool = true, folder: URL? = nil, root: URL? = nil) {
        self.isMacAppStore = isMacAppStore
        self.isMeetingRecording = isMeetingRecording
        self.folder = folder
        self.root = root
    }

    static func withFolder() throws -> World {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-screen-controller-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return World(folder: folder, root: root)
    }

    func cleanUp() { if let root { try? FileManager.default.removeItem(at: root) } }

    func context() -> ScreenRecordingContext {
        ScreenRecordingContext(isMacAppStore: isMacAppStore,
                               isMeetingRecording: isMeetingRecording,
                               sessionFolder: folder,
                               recordedClips: [],
                               timeline: timeline)
    }

    func controller() -> ScreenRecordingController {
        let controller = ScreenRecordingController(backend: backend, context: { [unowned self] in self.context() })
        controller.onClipStarted = { [unowned self] clip in self.started.append(clip) }
        controller.onClipFinished = { [unowned self] clip in self.finished.append(clip) }
        return controller
    }
}

@MainActor
private final class FakeBackend: ScreenCaptureBackend {
    enum StartResult { case started, cancelled, failure }
    static let failureMessage = "The picker could not be opened."

    struct Failure: LocalizedError {
        var errorDescription: String? { FakeBackend.failureMessage }
    }

    var onStreamFailure: ((String) -> Void)?
    var startResult: StartResult = .started
    /// How long the user spends in the picker, on the monotonic clock. The
    /// offset the controller stores must be measured from *after* this.
    var pickerDelaySeconds: TimeInterval = 0
    /// Run just before `start` returns — the seam for "the meeting ended while
    /// the picker was up".
    var whileChoosing: (() -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var lastRequest: ScreenCaptureRequest?
    private(set) var startedAtUptime: TimeInterval = 0

    func start(_ request: ScreenCaptureRequest) async throws -> ScreenCaptureStarted? {
        startCount += 1
        lastRequest = request
        whileChoosing?()
        switch startResult {
        case .started:
            // A real engine starts writing straight away, so the file exists
            // from here on — that is what makes the orphan case meaningful.
            try? Data(repeating: 0, count: 64)
                .write(to: request.folder.appendingPathComponent(request.fileName))
            startedAtUptime = ScreenClipTimeline.currentUptime + pickerDelaySeconds
            return ScreenCaptureStarted(startedAtUptime: startedAtUptime,
                                        surfaceKind: .window, owningAppName: "Google Chrome")
        case .cancelled: return nil
        case .failure: throw Failure()
        }
    }

    /// Returns only what the engine really knows: the file it wrote and how big
    /// it is. The offset is the controller's to carry.
    func stop() async throws -> ScreenClip {
        stopCount += 1
        guard let request = lastRequest else { throw Failure() }
        return ScreenClip(fileName: request.fileName,
                          quality: request.quality,
                          durationSeconds: 42,
                          bytes: 1_234_567)
    }
}
