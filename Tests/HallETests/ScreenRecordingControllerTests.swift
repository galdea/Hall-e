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

    /// Rewritten on purpose. This used to assert `state == .idle` under the
    /// comment "no error message": nothing was written, so from the file
    /// system's point of view nothing failed. From the owner's seat a Record
    /// button went back to looking ready and the meeting was never recorded,
    /// which is the whole of the reported bug. Still no clip and no orphan —
    /// but now it says so, and keeps saying so until the next start.
    @Test func dismissingThePickerSaysNothingWasRecorded() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        world.backend.startResult = .cancelled
        let controller = world.controller()

        await controller.start()
        #expect(controller.state == .failed(message: ScreenRecordingAvailability.pickerDismissedReason,
                                            problem: .pickerDismissed))
        #expect(controller.clips.isEmpty)
        let model = ScreenRecordingControlModel.make(state: controller.state, hasConsent: true)
        #expect(model.problem == .pickerDismissed)
        #expect(model.problem?.offersRetry == true)
    }

    /// `ScreenRecorderCenter.settle()` cancels the picker when the meeting
    /// stops or the app quits, and that resolves `nil` the same way a dismissal
    /// does. The owner did not walk away from the picker, so the meeting's own
    /// reason has to win — otherwise every stop with a picker open would claim
    /// "no window chosen" and post a notification about it.
    @Test func aPickerCancelledBecauseTheMeetingEndedSaysSoInstead() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        world.backend.startResult = .cancelled
        world.backend.whileChoosing = { [unowned world] in world.isMeetingRecording = false }
        let controller = world.controller()

        await controller.start()
        #expect(controller.state == .unavailable(reason: ScreenRecordingAvailability.noMeetingReason))
    }

    @Test func aBackendFailureSurfacesAsAMessageAndStopsNothingElse() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        world.backend.startResult = .failure
        let controller = world.controller()

        await controller.start()
        // An unclassified failure still reaches the banner as the backend's own
        // sentence: `.other` is a raw passthrough.
        #expect(controller.state == .failed(message: FakeBackend.failureMessage))
        #expect(ScreenRecordingProblem(from: FakeBackend.Failure()) == .other)
        #expect(controller.clips.isEmpty)
        // The meeting's audio is untouched: the controller never had a handle
        // on it, which is the point of injecting the context.
        #expect(world.isMeetingRecording)
    }

    /// A refusal is the one failure the owner cannot retry their way out of,
    /// so it is classified and the control offers System Settings instead of
    /// *Try again*. Imba-Context still never asks macOS for the grant itself, so the
    /// moment capture is refused is the first it can know.
    @Test func arefusedCaptureIsClassifiedAndOffersSettingsRatherThanARetry() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        world.backend.startResult = .permissionDenied
        let controller = world.controller()

        await controller.start()
        let model = ScreenRecordingControlModel.make(state: controller.state, hasConsent: true)
        #expect(model.problem == .permissionDenied)
        #expect(model.problem?.offersRetry == false)
        #expect(model.isProblem)
        #expect((model.message ?? "").isEmpty == false)
    }

    /// A stream that answered the picker and then produced nothing is a
    /// failure, not a recording. The control must never read "Recording
    /// screen" over a clip that does not exist.
    @Test func aStartThatNeverGotAPictureIsAFailureAndNotARecording() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        world.backend.startResult = .noPicture
        let controller = world.controller()

        await controller.start()
        #expect(!controller.state.isRecording)
        let model = ScreenRecordingControlModel.make(state: controller.state, hasConsent: true)
        #expect(model.problem == .noPicture)
        #expect(model.affordance == .start)
        #expect(controller.clips.isEmpty)
        #expect(controller.activeClip == nil)
    }

    /// The engine closes the file itself when the stream dies during the
    /// first-frame wait. It used to return `nil`, which the controller read as
    /// "picker dismissed" and answered with a mute `.idle`.
    @Test func aStreamThatDiesWhileStartingIsNotReadAsADismissedPicker() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        world.backend.startResult = .streamEndedWhileStarting
        let controller = world.controller()

        await controller.start()
        let model = ScreenRecordingControlModel.make(state: controller.state, hasConsent: true)
        #expect(model.problem == .streamEnded)
        #expect(model.problem != .pickerDismissed)
        #expect(model.isProblem)
    }

    /// The ordering production actually produces, which the previous version
    /// of this test did not: the writer fails **inside** `backend.stop()`, so
    /// the report lands while the state is `.finishing` and is dropped by the
    /// busy guard — and by then the meeting has ended, so the stop lands on
    /// `.unavailable`, whose reason used to take the message slot. The owner
    /// was left with a truncated file and the sentence "start the meeting
    /// recording first".
    @Test func aWriteFailureDuringTheStopOfAnEndedMeetingIsStillSaidOutLoud() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        let failure = ScreenRecordingCopy.clipWriteFailed
        await controller.start()
        world.backend.duringStop = { [unowned world] in
            world.isMeetingRecording = false
            controller.report(.writeFailed, message: failure)
        }

        await controller.stop()

        // The controller itself cannot carry it: it is busy when the report
        // arrives and unavailable when it is free again.
        #expect(controller.state == .unavailable(reason: ScreenRecordingAvailability.noMeetingReason))
        // The centre's durable copy is what the control shows, and it outranks
        // the unavailable reason.
        let model = ScreenRecordingCenter.applying(
            writeFailure: failure, problem: .writeFailed,
            to: .make(state: controller.state, hasConsent: true))
        #expect(model.message == failure)
        #expect(model.isProblem)
        #expect(model.problem == .writeFailed)
        #expect(ScreenRecordingProblem.writeFailed.offersRetry == false)
    }

    /// A clip the meeting refused to index is reported from inside
    /// `onClipFinished`. `refreshIdle()` used to run on the very next line and
    /// overwrite it, so the one message that says "the video is there but the
    /// meeting does not know about it" never reached a single surface.
    @Test func aClipTheMeetingRefusedToIndexSurvivesTheStop() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        await controller.start()
        controller.onClipFinished = { _ in
            controller.report(.clipNotRecorded, message: ScreenRecordingCopy.clipNotRecorded)
        }

        await controller.stop()

        #expect(controller.state == .failed(message: ScreenRecordingCopy.clipNotRecorded,
                                            problem: .clipNotRecorded))
    }

    /// Nothing else can announce `.choosingSurface`: `start` is suspended
    /// inside the picker for the whole of it, and the transient popover has
    /// closed behind that picker. The menu bar hangs off this hook.
    @Test func everyStateChangeIsAnnouncedIncludingChoosingASurface() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        var seen: [ScreenRecordingState] = []
        controller.onStateChanged = { seen.append(controller.state) }
        world.backend.whileChoosing = { seen.append(controller.state) }

        await controller.start()
        await controller.stop()

        #expect(seen.contains(.choosingSurface))
        // Announced *while* the picker is up, not after it closed.
        #expect(seen.first == .choosingSurface)
        #expect(seen.contains(.finishing))
        #expect(seen.last == .idle)
    }

    /// A failure that repeats itself is not announced twice, but the state
    /// passes through `.choosingSurface` in between — which is what gives the
    /// status item's "one notification per problem" rule its clean reset.
    @Test func aRepeatedFailurePassesThroughChoosingSoItCanBeNoticedAgain() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        world.backend.startResult = .cancelled
        let controller = world.controller()
        var seen: [ScreenRecordingState] = []
        controller.onStateChanged = { seen.append(controller.state) }

        await controller.start()
        await controller.start()

        let dismissed = ScreenRecordingState.failed(message: ScreenRecordingAvailability.pickerDismissedReason,
                                                    problem: .pickerDismissed)
        #expect(seen == [.choosingSurface, dismissed, .choosingSurface, dismissed])
    }

    /// The reminder's accept button is one press that ends in a running clip.
    /// It used to write the preference, collapse the row, and leave the owner
    /// looking at a Record button they still had to find and press.
    ///
    /// Driven through `ScreenRecordingCenter.acceptReminder`, which is the
    /// whole body of `grantConsentAndStart` with the preference and the live
    /// recorder lifted out — the suite may not write the app's real
    /// `UserDefaults`, which other suites read in parallel.
    @Test func answeringTheReminderStartsTheClipWithoutASecondPress() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        var granted = false
        var grantedBeforeStart: Bool?

        await ScreenRecordingCenter.acceptReminder(
            grant: { granted = true },
            start: {
                grantedBeforeStart = granted
                await controller.start()
            })

        #expect(granted)
        // The gate is checked inside `start`, so a grant that landed second
        // would be a start refused with the reminder still unanswered.
        #expect(grantedBeforeStart == true)
        #expect(controller.state.isRecording)
        #expect(world.backend.startCount == 1)
    }

    /// And it never overwrites a clip that is still being written.
    @Test func aReportIsIgnoredWhileAClipIsStillRunning() async throws {
        let world = try World.withFolder()
        defer { world.cleanUp() }
        let controller = world.controller()
        await controller.start()

        controller.report(.writeFailed, message: "not now")
        #expect(controller.state.isRecording)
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
        // The engine's own sentence, now classified: the status item and the
        // notification need the kind, and a stream that died is not a picker
        // the owner walked away from.
        #expect(controller.state == .failed(message: "The shared window closed.", problem: .streamEnded))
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
        if case .failed(let message, _) = controller.state {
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
    enum StartResult {
        case started, cancelled, failure
        /// The three failures the engine now distinguishes, so the controller's
        /// classification can be exercised without ScreenCaptureKit.
        case permissionDenied, noPicture, streamEndedWhileStarting
    }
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
    /// Run inside `stop`, where the engine's own write-failure callback fires:
    /// the controller is `.finishing` for all of it.
    var duringStop: (() -> Void)?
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
        case .permissionDenied: throw ScreenRecordingPermissionError()
        case .noPicture: throw ScreenRecorderSessionError.noPictureReceived
        case .streamEndedWhileStarting: throw ScreenRecorderSessionError.streamEndedWhileStarting
        }
    }

    /// Returns only what the engine really knows: the file it wrote and how big
    /// it is. The offset is the controller's to carry.
    func stop() async throws -> ScreenClip {
        stopCount += 1
        duringStop?()
        guard let request = lastRequest else { throw Failure() }
        return ScreenClip(fileName: request.fileName,
                          quality: request.quality,
                          durationSeconds: 42,
                          bytes: 1_234_567)
    }
}
