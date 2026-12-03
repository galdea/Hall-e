import Foundation
import Observation

// Public API of this file — the seam between the UI slice and the capture
// slice. No ScreenCaptureKit, no AVFoundation, no `RecordingService.shared`:
// the controller is handed everything it needs, which is what makes its state
// machine and its availability rules testable without a screen.
//
//   enum ScreenRecordingState: Equatable
//       .unavailable(reason: String) / .idle / .choosingSurface
//       .recording(startedAt: Date, quality: ScreenClipQuality)
//       .finishing / .failed(message: String)
//
//   enum ScreenRecordingAvailability
//       static func reason(isMacAppStore:isMeetingRecording:) -> String?   nil = available
//       static var macAppStoreReason / noMeetingReason: String             (bilingual)
//
//   struct ScreenRecordingContext                   what the controller is given
//       isMacAppStore, isMeetingRecording, sessionFolder, recordedClips, timeline
//
//   struct ScreenCaptureRequest                     quality, folder, fileName
//   struct ScreenCaptureStarted                     startedAt, startedAtUptime,
//                                                   surfaceKind, owningAppName
//   protocol ScreenCaptureBackend: AnyObject        implemented by the engine slice
//       func start(_:) async throws -> ScreenCaptureStarted?   nil = picker dismissed
//       func stop() async throws -> ScreenClip
//       var onStreamFailure: ((String) -> Void)?
//   final class UnavailableScreenCaptureBackend     stands in until it lands
//   enum ScreenRecordingError                       .engineUnavailable / .notRecording
//
//   @MainActor @Observable final class ScreenRecordingController
//       init(backend:context:)
//       var state: ScreenRecordingState             observable
//       var clips: [ScreenClip]                     clips finished this session
//       var activeClip: ScreenClip?                 the clip being written now
//       var preselectedQuality: ScreenClipQuality   always `.light`
//       var onClipStarted: ((ScreenClip) -> Void)?  persist it: offset known,
//                                                   duration still nil
//       var onClipFinished: ((ScreenClip) -> Void)? persist the finished clip
//       func refreshAvailability()
//       func start(quality:) async                  defaults to `.light`
//       func stop() async
//       func meetingRecordingWillStop() async       call BEFORE the audio stops
//       func meetingRecordingDidStop() async        the after-the-fact fallback
//
// `ScreenRecordingState.isRecording` and `.isBusy` answer "a clip is running"
// and "a file is being written or closed" — the second is what the terminate
// guard and the delete control key off.
//
// ADR 0011 D4: `start` defaults to `.light` every single time and the choice is
// never written anywhere. There is deliberately no preference key.

enum ScreenRecordingState: Equatable {
    /// The feature cannot run at all right now; `reason` is shown to the user.
    case unavailable(reason: String)
    case idle
    /// The system picker is up. The user may still dismiss it without choosing.
    case choosingSurface
    case recording(startedAt: Date, quality: ScreenClipQuality)
    /// The writer is being finalized. The app must not terminate here
    /// (ADR 0011 D8) — the UI slice owns that guard.
    case finishing
    case failed(message: String)

    var isRecording: Bool { if case .recording = self { return true }; return false }
    /// True while a clip's file is still being written or closed.
    var isBusy: Bool {
        switch self {
        case .choosingSurface, .recording, .finishing: true
        case .unavailable, .idle, .failed: false
        }
    }
}

/// ADR 0011 D2 and D3, as a pure function of its inputs — the same shape as
/// `DistributionCapabilities.supportsSharedMeetingCoordinator(isStaging:)`, so
/// it can be checked without a build flavour or a running recorder.
enum ScreenRecordingAvailability {
    static var macAppStoreReason: String {
        PublicUICopy.text("Screen recording is not available in the Mac App Store version of Hall-e.",
                          "La grabación de pantalla no está disponible en la versión de Hall-e de la Mac App Store.")
    }

    /// ADR 0011 D3: there are no screen-only sessions. A clip belongs to a
    /// meeting's audio timeline or it does not exist.
    static var noMeetingReason: String {
        PublicUICopy.text("Start the meeting recording first, then record the screen.",
                          "Primero inicia la grabación de la reunión y después graba la pantalla.")
    }

    /// The meeting that was running when the picker went up is not the meeting
    /// running now. Separate from `noMeetingReason` because a meeting *is*
    /// recording — a different one — so "start the meeting recording first"
    /// would be a lie, and because filing the clip under that other meeting
    /// would make its notice claim a file that is in someone else's folder.
    static var meetingChangedReason: String {
        PublicUICopy.text("The meeting recording changed while you were choosing what to share, so no screen recording was kept.",
                          "La grabación de la reunión cambió mientras elegías qué compartir, así que no se guardó ninguna grabación de pantalla.")
    }

    /// `nil` when the feature can run. The Mac App Store answer wins, because
    /// it does not change when a recording starts.
    static func reason(isMacAppStore: Bool, isMeetingRecording: Bool) -> String? {
        if isMacAppStore { return macAppStoreReason }
        if !isMeetingRecording { return noMeetingReason }
        return nil
    }
}

/// Everything the controller reads about the world. Injected rather than
/// fetched, so a test can describe a meeting without starting one.
struct ScreenRecordingContext {
    var isMacAppStore: Bool
    /// A meeting's audio is being captured right now.
    var isMeetingRecording: Bool
    /// The folder the clip is written into. `nil` is treated as "no meeting".
    var sessionFolder: URL?
    /// The clips the session already knows about, so numbering never collides.
    var recordedClips: [ScreenClip]
    /// The monotonic origin captured when the audio started. `nil` means the
    /// offset cannot be established and the clip records none.
    var timeline: ScreenClipTimeline?

    init(isMacAppStore: Bool = !DistributionCapabilities.supportsScreenRecording,
         isMeetingRecording: Bool = false,
         sessionFolder: URL? = nil,
         recordedClips: [ScreenClip] = [],
         timeline: ScreenClipTimeline? = nil) {
        self.isMacAppStore = isMacAppStore
        self.isMeetingRecording = isMeetingRecording
        self.sessionFolder = sessionFolder
        self.recordedClips = recordedClips
        self.timeline = timeline
    }

    var unavailableReason: String? {
        ScreenRecordingAvailability.reason(isMacAppStore: isMacAppStore,
                                           isMeetingRecording: isMeetingRecording && sessionFolder != nil)
    }
}

/// What the engine is asked to record. Carries no ScreenCaptureKit type: the
/// surface is chosen by the system picker inside the backend.
struct ScreenCaptureRequest: Equatable, Sendable {
    var quality: ScreenClipQuality
    /// The session folder. The backend writes `fileName` inside it.
    var folder: URL
    var fileName: String
    var timeline: ScreenClipTimeline? = nil
}

/// The engine's answer once the user has picked a surface. It carries the
/// moment the *capture* began, not the moment the request was made: the picker
/// is up in between, and an offset stamped before it would send an AI to the
/// wrong place in the meeting.
struct ScreenCaptureStarted: Equatable, Sendable {
    var startedAt: Date
    /// `ProcessInfo.processInfo.systemUptime` at the first captured frame —
    /// what the clip's offset is measured from.
    var startedAtUptime: TimeInterval?
    var surfaceKind: ScreenSurfaceKind
    var readabilityHint: String?
    /// Stored on the clip for the owner's reference; never rendered into an
    /// artifact. A window *title* is never read at all.
    var owningAppName: String?

    init(startedAt: Date = Date(),
         startedAtUptime: TimeInterval? = ScreenClipTimeline.currentUptime,
         surfaceKind: ScreenSurfaceKind,
         readabilityHint: String? = nil,
         owningAppName: String? = nil) {
        self.startedAt = startedAt
        self.startedAtUptime = startedAtUptime
        self.surfaceKind = surfaceKind
        self.readabilityHint = readabilityHint
        self.owningAppName = owningAppName
    }
}

enum ScreenRecordingError: LocalizedError {
    case engineUnavailable
    case notRecording

    var errorDescription: String? {
        switch self {
        case .engineUnavailable:
            PublicUICopy.text("Screen recording is not available in this build.",
                              "La grabación de pantalla no está disponible en esta versión.")
        case .notRecording:
            PublicUICopy.text("There is no screen recording to stop.",
                              "No hay ninguna grabación de pantalla que detener.")
        }
    }
}

/// Implemented by the capture slice. `@MainActor` because the system picker is
/// a UI surface; the encoding it starts runs on its own queues.
@MainActor
protocol ScreenCaptureBackend: AnyObject {
    /// Shows the picker and begins writing. `nil` means the user dismissed the
    /// picker without choosing a surface — not an error.
    func start(_ request: ScreenCaptureRequest) async throws -> ScreenCaptureStarted?
    /// Finalizes the file and returns the finished clip.
    func stop() async throws -> ScreenClip
    /// Called when the stream dies on its own (the shared window closed, the
    /// display went away). The message reaches the in-app banner only — never
    /// a notification, which must not name a file (ADR 0011 D7).
    var onStreamFailure: ((String) -> Void)? { get set }
}

/// The stand-in until the engine slice lands, and the backend a Mac App Store
/// build keeps forever.
@MainActor
final class UnavailableScreenCaptureBackend: ScreenCaptureBackend {
    var onStreamFailure: ((String) -> Void)?
    /// `nonisolated` so it can stand as `ScreenRecordingController`'s default
    /// backend: a default argument is evaluated outside any actor.
    nonisolated init() {}
    func start(_ request: ScreenCaptureRequest) async throws -> ScreenCaptureStarted? {
        throw ScreenRecordingError.engineUnavailable
    }
    func stop() async throws -> ScreenClip { throw ScreenRecordingError.notRecording }
}

@MainActor
@Observable
final class ScreenRecordingController {
    private(set) var state: ScreenRecordingState = .idle
    /// Clips finished through this controller, newest last. The owner of the
    /// session merges them into `RecordingSession.screenClips` and persists —
    /// the controller never writes `session.json`, because during a live
    /// recording `RecordingService` holds the authoritative session value.
    private(set) var clips: [ScreenClip] = []
    /// The clip being written right now: its offset is already known, its
    /// duration is not. Published as soon as capture begins so the session can
    /// persist it — that is what makes a clip interrupted by a crash
    /// distinguishable from one merely found on disk without metadata, and it
    /// is also how the UI knows which file must not be deleted.
    private(set) var activeClip: ScreenClip?
    /// Called on the main actor the moment a clip starts, with no duration.
    var onClipStarted: ((ScreenClip) -> Void)?
    /// Called on the main actor as each clip finishes.
    var onClipFinished: ((ScreenClip) -> Void)?

    private let backend: ScreenCaptureBackend
    private let context: @MainActor () -> ScreenRecordingContext
    var readabilityHint: String? { activeStart?.readabilityHint }
    private var activeStart: ScreenCaptureStarted?
    private var activeTimeline: ScreenClipTimeline?
    private var activeQuality: ScreenClipQuality = .light
    /// The meeting `clips` belongs to. One controller outlives a meeting, so
    /// without this the next meeting would start numbering where the last one
    /// stopped and show the previous meeting's clips.
    private var clipsFolder: URL?

    init(backend: ScreenCaptureBackend = UnavailableScreenCaptureBackend(),
         context: @escaping @MainActor () -> ScreenRecordingContext) {
        self.backend = backend
        self.context = context
        self.backend.onStreamFailure = { [weak self] message in
            Task { @MainActor in self?.handleStreamFailure(message) }
        }
        refreshAvailability()
    }

    /// The quality the control offers. Always Light: never read from, and never
    /// written to, a preference (ADR 0011 D4).
    var preselectedQuality: ScreenClipQuality { .default }

    /// Recomputes `.unavailable` / `.idle`. A clip that is already running is
    /// left alone: stopping it is `meetingRecordingDidStop`'s job, so a
    /// refresh can never abandon a half-written file.
    func refreshAvailability() {
        guard !state.isBusy else { return }
        if let reason = context().unavailableReason {
            state = .unavailable(reason: reason)
        } else if case .failed = state {
            // Keep the message on screen until the next start.
        } else {
            state = .idle
        }
    }

    /// Shows the picker and starts a clip. Availability is rechecked here and
    /// not merely at render time, so a control left enabled by a stale view
    /// cannot start a screen-only capture.
    func start(quality: ScreenClipQuality = .default) async {
        guard !state.isBusy else { return }
        let meeting = context()
        if let reason = meeting.unavailableReason {
            state = .unavailable(reason: reason)
            return
        }
        guard let folder = meeting.sessionFolder else {
            state = .unavailable(reason: ScreenRecordingAvailability.noMeetingReason)
            return
        }
        if clipsFolder != folder {
            clips = []
            clipsFolder = folder
        }
        guard let fileName = ScreenClipStore.nextFileName(quality: quality, in: folder,
                                                           recorded: meeting.recordedClips + clips) else {
            state = .failed(message: PublicUICopy.text("This meeting has reached the screen clip limit.",
                                                       "Esta reunión alcanzó el límite de grabaciones de pantalla."))
            return
        }
        let request = ScreenCaptureRequest(quality: quality, folder: folder, fileName: fileName,
                                           timeline: meeting.timeline)
        activeQuality = quality
        activeTimeline = meeting.timeline
        state = .choosingSurface
        do {
            guard let started = try await backend.start(request) else {
                // The user dismissed the picker. Not a failure, and nothing was
                // written, so there is no clip and no orphan.
                clearActive()
                refreshIdle()
                return
            }
            // The picker was up while the user chose, and the meeting may have
            // ended — or been stopped and replaced by a different one —
            // meanwhile. ADR 0011 D3 has no screen-only sessions and a clip
            // belongs to exactly one meeting, so the clip that just began is
            // ended again rather than left running or filed under whichever
            // session happens to be live now. Identity is the session folder,
            // compared as a path: `sessionFolder` is nil unless a capture is
            // genuinely running, so this also catches "same meeting, already
            // refiled".
            let after = context()
            let sameMeeting = after.sessionFolder?.standardizedFileURL.path
                == folder.standardizedFileURL.path
            if let reason = after.unavailableReason
                ?? (sameMeeting ? nil : ScreenRecordingAvailability.meetingChangedReason) {
                _ = try? await backend.stop()
                // Nothing published this clip, so the seconds of video the
                // engine already wrote would surface in every notice later as
                // a clip recovered from disk. Take the file with it.
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(request.fileName))
                clearActive()
                state = .unavailable(reason: reason)
                return
            }
            activeStart = started
            // Offset measured at the first captured frame, not at the moment
            // the request was built: everything in between was picker time.
            var clip = ScreenClip(fileName: request.fileName, quality: quality,
                                  startOffsetSeconds: started.startedAtUptime.flatMap { activeTimeline?.offset(atUptime: $0) },
                                  surfaceKind: started.surfaceKind,
                                  owningAppName: started.owningAppName)
            clip.durationSeconds = nil
            activeClip = clip
            onClipStarted?(clip)
            state = .recording(startedAt: started.startedAt, quality: quality)
        } catch {
            clearActive()
            state = .failed(message: error.localizedDescription)
        }
    }

    /// Finalizes the clip. The audio recording is never touched by this path.
    func stop() async {
        guard state.isRecording else { return }
        state = .finishing
        let started = activeStart
        let pending = activeClip
        do {
            var clip = try await backend.stop()
            if let started {
                clip.surfaceKind = clip.surfaceKind ?? started.surfaceKind
                clip.owningAppName = clip.owningAppName ?? started.owningAppName
                if clip.durationSeconds == nil, let uptime = started.startedAtUptime {
                    clip.durationSeconds = ScreenClipTimeline.duration(fromUptime: uptime,
                                                                       toUptime: ScreenClipTimeline.currentUptime)
                }
            }
            clip.startOffsetSeconds = clip.startOffsetSeconds ?? pending?.startOffsetSeconds
            clip.quality = ScreenClipStore.quality(ofClipFileName: clip.fileName) ?? activeQuality
            clips.append(clip)
            clearActive()
            onClipFinished?(clip)
            refreshIdle()
        } catch {
            // The file may still be on disk, half written. The entry published
            // at start stays behind with no duration, which is exactly how an
            // unfinalized clip is recognised at the next launch.
            clearActive()
            state = .failed(message: error.localizedDescription)
        }
    }

    private func clearActive() {
        activeStart = nil
        activeClip = nil
        activeTimeline = nil
    }

    /// The hook to call **before** `RecordingService.stop(reason:)`.
    /// ADR 0011 D3: a clip exists only alongside a meeting's audio, so the clip
    /// is finalized first — and it has to be *first*, because once the service
    /// hands the finished session to the pipeline a clip recorded afterwards is
    /// either dropped or overwritten by the pipeline's stale copy.
    func meetingRecordingWillStop() async {
        if state.isRecording { await stop() }
    }

    /// The after-the-fact hook. It still finalizes a clip that is somehow
    /// running, so no file is left half written, but a clip finished here is
    /// racing `RecordingService.finalize`: prefer `meetingRecordingWillStop()`.
    /// Calling this when nothing is recording just re-evaluates availability.
    func meetingRecordingDidStop() async {
        if state.isRecording { await stop() }
        refreshAvailability()
    }

    /// The stream died on its own. The clip is dropped from the controller's
    /// state and the message goes to the in-app banner; the meeting's audio
    /// keeps running.
    private func handleStreamFailure(_ message: String) {
        guard state.isBusy else { return }
        clearActive()
        state = .failed(message: message)
    }

    /// Back to `.idle`, or straight to `.unavailable` if the meeting ended
    /// while the clip was finishing.
    private func refreshIdle() {
        state = context().unavailableReason.map(ScreenRecordingState.unavailable(reason:)) ?? .idle
    }
}
