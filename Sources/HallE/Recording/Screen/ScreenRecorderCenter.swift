import Foundation

// Public API of this file — the composition root the UI slice talks to, and the
// ordering gate ADR 0011 D8 asks for.
//
//   enum ScreenRecorderTerminationPlan                .now / .waitForAudio / .waitForScreen
//   @MainActor final class ScreenRecorderCenter
//       static var current: ScreenRecorderCenter?     nil until installed
//       static func installLive()                     called once from AppDelegate
//       static func install(_:)                       the seam tests use
//       static var isBusy: Bool
//       static func settleBeforeFinalizingAudio() async
//       static func settleBeforeRefiling(folder:) async
//       static func stopMeetingRecording(reason:)     clip first, then audio
//       static func terminationPlan(audioBusy:screenBusy:) -> …      pure
//       let controller: ScreenRecordingController     ← the UI slice's handle
//
// **The UI slice should use `ScreenRecorderCenter.current?.controller`.** It is
// one shared controller for the app: it holds the live clip, and two of them
// would race for the same clip numbers.
//
// Why a `current` that can be nil rather than a `shared` that builds itself: a
// `shared` would construct the real ScreenCaptureKit picker the first time any
// of the gate's callers ran — including inside a test that only wanted to refile
// a folder. Nothing is built until `installLive()` is called from the launch
// path, and every gate entry point below is a no-op before that.

enum ScreenRecorderTerminationPlan: Equatable, Sendable {
    /// Nothing is being written: reply straight away.
    case now
    /// The audio path is already waiting, and it now waits for the clip too
    /// (`RecordingService`'s finalize hook), so one reply covers both.
    case waitForAudio
    /// No audio capture, but a clip or a picker is still in flight.
    case waitForScreen
}

@MainActor
final class ScreenRecorderCenter {
    private(set) static var current: ScreenRecorderCenter?

    /// The one controller for the app. The UI slice reads its state and calls
    /// `start`/`stop` on it; everything else here is wiring.
    let controller: ScreenRecordingController
    /// `nil` in a Mac App Store build, where the feature is gated off entirely
    /// (ADR 0011 D2) and the controller keeps `UnavailableScreenCaptureBackend`.
    private let engine: ScreenRecorderSession?
    /// The clip published at `onClipStarted`, kept so a clip the engine closes
    /// by itself can be completed with the offset the controller computed —
    /// the engine has no view of the meeting's timeline.
    private var startedClip: ScreenClip?
    /// The folder the running clip is being written into, captured when it
    /// starts. A clip that finishes *after* `RecordingService` has let go of the
    /// session has nowhere else to be written, and the service's own
    /// `currentSession` is `nil` by then — so the fallback needs the folder it
    /// was told, not one it looks up afterwards.
    private var startedFolder: URL?
    private let recordClip: @MainActor (ScreenClip, URL?) -> Bool
    private let removeClip: @MainActor (String, URL?) -> Void
    /// Read again when a clip ends, not only when it starts: it is how the
    /// meeting's monotonic origin is recovered for a clip whose start was never
    /// published (see `completed`).
    private let context: @MainActor () -> ScreenRecordingContext

    /// `recordClip` is how a clip reaches `session.json`. In the app it is
    /// `RecordingService.recordScreenClip`, which is the only writer while a
    /// capture is running; it falls back to a read-modify-write of the file for
    /// a clip that lands after the session was released.
    init(engine: ScreenRecorderSession?,
         context: @escaping @MainActor () -> ScreenRecordingContext,
         recordClip: @escaping @MainActor (ScreenClip, URL?) -> Bool,
         removeClip: @escaping @MainActor (String, URL?) -> Void) {
        self.engine = engine
        self.recordClip = recordClip
        self.removeClip = removeClip
        self.context = context
        controller = ScreenRecordingController(backend: engine ?? UnavailableScreenCaptureBackend(),
                                               context: context)
        wire()
    }

    private func wire() {
        controller.onClipStarted = { [weak self] clip in
            guard let self else { return }
            self.startedClip = clip
            // The engine has a file open by now, so it can say where.
            self.startedFolder = self.engine?.activeFolder
            _ = self.recordClip(clip, self.startedFolder)
        }
        controller.onClipFinished = { [weak self] clip in
            guard let self else { return }
            let folder = self.startedFolder
            // `completed` reads `startedClip`, so the merge has to happen
            // before the clip is cleared, not after it.
            let finished = self.completed(clip, in: folder)
            self.startedClip = nil
            self.startedFolder = nil
            _ = self.recordClip(finished, folder)
        }
        // `ScreenRecordingController.handleStreamFailure` only clears its own
        // state, so a clip the engine closed by itself would otherwise be
        // reported as interrupted at the next launch although its file is
        // perfectly good. This is the one extra seam the engine slice adds, and
        // it is a property on `ScreenRecorderSession`, not on the CORE protocol.
        engine?.onClipSelfFinished = { [weak self] clip in
            guard let self else { return }
            // The engine can close a clip the controller never published: the
            // stream dies while `start` is still waiting for the first frame,
            // so `onClipStarted` never ran and `startedFolder` is nil. The
            // engine still knows where the file is — `activeFolder` reports the
            // closing folder across this callback — and without it the clip
            // would be indexed with no folder to check it against, which is
            // exactly how it lands in the wrong meeting.
            let folder = self.startedFolder ?? self.engine?.activeFolder
            _ = self.recordClip(self.completed(clip, in: folder), folder)
            self.startedClip = nil
            self.startedFolder = nil
        }
        engine?.onClipAbandoned = { [weak self] fileName in
            guard let self else { return }
            let folder = self.startedFolder ?? self.engine?.activeFolder
            self.startedClip = nil
            self.startedFolder = nil
            self.removeClip(fileName, folder)
        }
    }

    /// Puts back the one value the engine never knew: the offset into the
    /// meeting, which the controller measured against the audio's monotonic
    /// origin when the clip began.
    ///
    /// When the controller never got to publish the clip — the stream died
    /// before its first frame, so `start` returned nil — there is no measured
    /// offset to put back, and the clip would reach `session.json` with "start
    /// unknown" although the meeting it belongs to is still recording. The
    /// offset is then *derived*, not guessed: `durationSeconds` is a monotonic
    /// span the engine measured, and the meeting's monotonic origin is still
    /// live, so `now − duration` is the clip's start. It is late by however
    /// long `AVAssetWriter.finishWriting` took — tens to hundreds of
    /// milliseconds — and never by more, which is a far better artifact than
    /// "unknown". It is only done while the live meeting is still the clip's
    /// own meeting; against a different meeting's origin the arithmetic would
    /// be meaningless, so the offset stays unknown instead.
    private func completed(_ clip: ScreenClip, in folder: URL?) -> ScreenClip {
        var merged = clip
        if merged.startOffsetSeconds == nil, startedClip?.fileName == clip.fileName {
            merged.startOffsetSeconds = startedClip?.startOffsetSeconds
        }
        if merged.startOffsetSeconds == nil, let duration = merged.durationSeconds {
            let meeting = context()
            if let timeline = meeting.timeline, let folder,
               meeting.sessionFolder?.standardizedFileURL.path == folder.standardizedFileURL.path {
                merged.startOffsetSeconds =
                    max(0, timeline.offset(atUptime: ScreenClipTimeline.currentUptime) - duration)
                Log.rec.info("screen clip \(clip.fileName, privacy: .public) never published a start; its offset was derived from the clip's own length")
            }
        }
        return merged
    }

    // MARK: - Installation

    static func install(_ center: ScreenRecorderCenter?) { current = center }

    /// Builds the real backend and installs it. Called once, from the launch
    /// path. In a Mac App Store build the engine is `nil` and the controller
    /// keeps CORE's `UnavailableScreenCaptureBackend`, so the UI can still ask
    /// it why the feature is unavailable and get the bilingual answer.
    static func installLive() {
        guard current == nil else { return }
        let engine = DistributionCapabilities.supportsScreenRecording
            ? ScreenCaptureBackendLive.make() : nil
        current = ScreenRecorderCenter(engine: engine, context: liveContext,
                                       recordClip: liveRecordClip, removeClip: liveRemoveClip)
    }

    /// Everything the controller needs to know about the meeting being recorded
    /// right now. Read fresh each time, so a meeting that ended while the picker
    /// was up is noticed (ADR 0011 D3).
    static func liveContext() -> ScreenRecordingContext {
        let service = RecordingService.shared
        let session = service.isRecording ? service.currentSession : nil
        return ScreenRecordingContext(
            isMacAppStore: !DistributionCapabilities.supportsScreenRecording,
            isMeetingRecording: service.isRecording,
            sessionFolder: session?.folderURL,
            recordedClips: session?.screenClips ?? [],
            timeline: service.screenClipTimeline)
    }

    static func liveRecordClip(_ clip: ScreenClip, _ folder: URL?) -> Bool {
        // The folder is the clip's identity. `recordScreenClip` refuses to
        // index it on a session that is not the one the file was written into,
        // which is what keeps a clip still closing when its meeting ends out of
        // the *next* meeting's `session.json` — a notice there would claim a
        // file that is in another folder.
        if RecordingService.shared.recordScreenClip(clip, in: folder) { return true }
        // Either no live session holds this meeting any more — the capture
        // finished while the clip was closing — or the live session is somebody
        // else's. Either way the authority is the file the clip was told to
        // write into: edit that session.json, changing `screenClips` and
        // nothing else.
        guard let folder else { return false }
        return ScreenRecorderClipIndex.record(clip, inSessionIn: folder)
    }

    static func liveRemoveClip(_ fileName: String, _ folder: URL?) {
        if RecordingService.shared.forgetScreenClip(named: fileName, in: folder) { return }
        guard let folder else { return }
        _ = ScreenRecorderClipIndex.remove(fileName: fileName, inSessionIn: folder)
    }

    // MARK: - Stopping a meeting in the right order

    /// The D3/D8 ordering as one call: finalize a running clip, then stop the
    /// meeting's audio. The gate in `RecordingService`'s finalize path is what
    /// makes the ordering hold even for the stops nobody can interpose on, so
    /// this is not the only defence — but calling it means the clip ends at the
    /// moment the user asked for, instead of running on into `.stopping`.
    ///
    /// Fire-and-forget on purpose: every caller is a synchronous Stop, and
    /// `settle` is a wait, never a cancel (D8), so it must not be given a
    /// deadline by being made to block one.
    static func stopMeetingRecording(reason: RecordingStopReason = .manual) {
        Task { @MainActor in
            await settleBeforeFinalizingAudio()
            RecordingService.shared.stop(reason: reason)
        }
    }

    // MARK: - The ordering gate (ADR 0011 D8)

    /// A clip file is open, being closed, or a picker is up.
    static var isBusy: Bool { current?.isBusy ?? false }

    var isBusy: Bool { controller.state.isBusy || engine?.isBusy == true }

    /// Called from `RecordingService`'s finalize path, **before** the session is
    /// handed to the pipeline. `finalize` is the single body that calls
    /// `onFinish(session)` — whose downstream eventually renames and moves the
    /// folder — and then the stored termination completion, so gating it here
    /// gates both the refile and the quit reply.
    static func settleBeforeFinalizingAudio() async {
        await current?.settle()
    }

    /// Called at the top of `RecordingLibrary.fileByContent`, which moves the
    /// session folder. Scoped to that folder: a clip belonging to the *next*
    /// meeting must neither block this move nor be stopped by it.
    static func settleBeforeRefiling(folder: URL) async {
        await current?.settleBeforeRefiling(folder: folder)
    }

    /// The instance form, so the scoping rule can be exercised on a Center that
    /// was never installed. `activeFolder` keeps reporting the folder while the
    /// file is still being closed, which is exactly the window a refile must not
    /// slip through.
    func settleBeforeRefiling(folder: URL) async {
        // Compared as paths, not as URLs. `deletingLastPathComponent()` always
        // yields the trailing-slash form, while `RecordingSession.folderURL`
        // builds its own with `appendPathComponent`, which decides the directory
        // marker by asking the file system — and `file:///a/b/` != `file:///a/b`.
        // Matching on `.path` is the difference between this gate working and it
        // silently never matching in the app.
        guard let active = engine?.activeFolder?.standardizedFileURL.path,
              active == folder.standardizedFileURL.path else { return }
        await settle()
    }

    /// The quit decision, as a pure function of the two busy flags.
    /// `nonisolated` because it reads nothing: it is the rule, not the state.
    nonisolated static func terminationPlan(audioBusy: Bool,
                                            screenBusy: Bool) -> ScreenRecorderTerminationPlan {
        if audioBusy { return .waitForAudio }
        if screenBusy { return .waitForScreen }
        return .now
    }

    /// Waits for every clip file to be closed. A **wait, never a cancel**: the
    /// clip is finalized rather than abandoned, which is the whole point —
    /// abandoning it is what would leave a half-written file in a folder about
    /// to be renamed.
    func settle() async {
        guard isBusy else { return }
        engine?.cancelPicking()
        await controller.meetingRecordingWillStop()
        let start = ContinuousClock.now
        var warned = false
        while isBusy {
            try? await Task.sleep(for: .milliseconds(10))
            if !warned, ContinuousClock.now - start > .seconds(20) {
                warned = true
                Log.rec.error("still waiting for a screen clip to finish writing")
            }
        }
    }

    /// Stops a running clip without waiting for it. Used from the audio
    /// failure path, which is synchronous and must not be made to block.
    static func stopWithoutWaiting() {
        guard let center = current, center.isBusy else { return }
        Task { @MainActor in await center.settle() }
    }
}
