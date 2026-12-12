import Foundation
import CoreGraphics

// Public API of this file — the capture orchestration, with the picker, the
// stream and the writer all behind seams so the whole state machine runs on
// fakes without a display (ADR 0011 D2, D4, D8).
//
//   protocol ScreenRecorderPickedSurface              carries the opaque filter
//       var surface: ScreenRecorderSurface { get }
//   protocol ScreenRecorderSurfacePicking             the system picker
//   struct ScreenRecorderStreamConfiguration          what the stream is asked for
//   protocol ScreenRecorderStreaming                  SCStream behind a seam
//   enum ScreenRecorderSessionError
//   final class ScreenRecorderSession: ScreenCaptureBackend
//       var onStreamFailure / onClipSelfFinished / onClipAbandoned
//       var isBusy: Bool
//       func cancelPicking()
//
// Why `onClipSelfFinished` exists, since it is the one addition to CORE's seam:
// `ScreenRecordingController.handleStreamFailure` only clears its own state — it
// calls neither `backend.stop()` nor `onClipFinished`. So when the engine itself
// ends a clip (the shared window closed, the disk floor was reached), the engine
// has to close the file and publish the finished clip, or a perfectly good file
// would be reported as interrupted at the next launch. It is a property on this
// class, **not** on `ScreenCaptureBackend`: CORE's protocol is unchanged.

/// The picker's answer. The concrete type carries whatever the capture API needs
/// (an `SCContentFilter`); everything this file reads about it is the plain
/// `ScreenRecorderSurface`, which holds no window title (ADR 0011 D5).
@MainActor
protocol ScreenRecorderPickedSurface: AnyObject {
    var surface: ScreenRecorderSurface { get }
}

@MainActor
protocol ScreenRecorderSurfacePicking: AnyObject {
    /// Presents the system picker, window mode first, display allowed.
    /// `nil` means the user dismissed it without choosing — not an error.
    func pick(excludedBundleIDs: [String],
              excludedWindowIDs: [UInt32]) async throws -> ScreenRecorderPickedSurface?
    /// Takes a presented picker down and resolves a pending `pick` with `nil`.
    /// Called when the meeting ends or the app quits while the picker is up.
    func cancelPicking()
}

struct ScreenRecorderStreamConfiguration: Equatable, Sendable {
    var pixelSize: CGSize
    var framesPerSecond: Int
    /// ADR 0011 D4: the owner's own pointer is kept, because the owner points
    /// while talking. The client's pointer is not a cursor here at all — it
    /// arrives as pixels inside the call app's video.
    var showsCursor = true
    /// Always false. The meeting's audio recording is the transcript's source;
    /// a second copy of recorded voice inside the video buys nothing and would
    /// have to be disclosed separately.
    var capturesAudio = false
}

@MainActor
protocol ScreenRecorderStreaming: AnyObject {
    /// The monotonic uptime at which the first frame was actually captured —
    /// not when the request was made, because the picker was up in between.
    var onFirstFrame: ((TimeInterval) -> Void)? { get set }
    /// The stream ended on its own. The message is already user-facing and
    /// never names a file or a surface.
    var onStopped: ((String?) -> Void)? { get set }
    func start(surface: ScreenRecorderPickedSurface,
               writer: ScreenRecorderVideoWriting,
               configuration: ScreenRecorderStreamConfiguration) async throws
    func stop() async throws
}

enum ScreenRecorderSessionError: LocalizedError {
    case alreadyRecording
    case notEnoughDiskSpace
    case sessionFolderMissing
    case unusableSurface
    /// The picker was answered and the stream ran, but no frame ever arrived,
    /// so there is no file. Raised at **stop**, where it is known: a picture
    /// that is merely late still produces a recording, and tearing the clip
    /// down at the first-frame timeout would throw away a window that was
    /// occluded or on another Space for its first few seconds.
    case noPictureReceived
    /// The stream died while `start` was still waiting for the first frame.
    /// The clip, if any, is already closed and published by the engine; this
    /// only tells the controller that the start did not succeed.
    case streamEndedWhileStarting

    var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            PublicUICopy.text("A screen recording is already running.",
                              "Ya hay una grabación de pantalla en curso.")
        case .notEnoughDiskSpace:
            ScreenRecorderDisk.refuseToStartMessage
        case .sessionFolderMissing:
            PublicUICopy.text("This meeting's recording folder is not there any more.",
                              "La carpeta de grabación de esta reunión ya no está.")
        case .unusableSurface:
            PublicUICopy.text("That surface cannot be recorded.",
                              "Esa superficie no se puede grabar.")
        case .noPictureReceived:
            PublicUICopy.text("No picture arrived from the window or screen you chose, so nothing was recorded. Try again and pick it once more.",
                              "No llegó ninguna imagen de la ventana o pantalla que elegiste, así que no se grabó nada. Inténtalo de nuevo y vuelve a elegirla.")
        case .streamEndedWhileStarting:
            // Deliberately does not say "nothing was recorded": the engine may
            // already have closed and published a perfectly good short clip.
            PublicUICopy.text("The screen recording ended before it got going.",
                              "La grabación de pantalla terminó antes de empezar.")
        }
    }
}

@MainActor
final class ScreenRecorderSession: ScreenCaptureBackend {
    /// CORE's seam: a stream that died on its own. Reaches the in-app banner
    /// only — never a notification (ADR 0011 D7).
    var onStreamFailure: ((String) -> Void)?
    /// Engine-owned: a clip this object closed by itself. Fired **before**
    /// `onStreamFailure`, so the finished metadata is written before the
    /// controller forgets the clip.
    var onClipSelfFinished: ((ScreenClip) -> Void)?
    /// A clip that never received a frame. Its file was removed, so its index
    /// entry has to go too or every later notice names a file that is not there.
    var onClipAbandoned: ((String) -> Void)?
    /// The `AVAssetWriter` ended in `.failed`: the file on disk is truncated or
    /// empty although the clip itself finished normally. The raw message is for
    /// the log only — the caller turns this into one Imba-Context sentence, because a
    /// system error string is not copy and may travel to a notification.
    var onClipWriteFailure: ((String) -> Void)?
    /// Whether the chosen surface has sent a picture yet. `false` when the
    /// first-frame wait ran out with the stream still alive, `true` the moment
    /// a frame finally lands. Nothing else reports this, and without it a clip
    /// that is recording nothing looks exactly like one that is recording.
    var onPictureStateChanged: ((Bool) -> Void)?

    private let picker: ScreenRecorderSurfacePicking
    private let streamer: ScreenRecorderStreaming
    private let writerFactory: ScreenRecorderWriterMaking
    private let excludedBundleIDs: [String]
    private let excludedWindowIDs: @MainActor () -> [UInt32]
    private let availableBytes: (URL) -> Int64?
    private let now: () -> TimeInterval
    private let fileManager: FileManager
    /// How long `start` waits for the first frame before giving up on a precise
    /// offset. A clip is still recorded; the offset is simply stamped late, and
    /// `onPictureStateChanged(false)` tells the UI there is no picture so far.
    private let firstFrameTimeout: Duration
    private let diskPollInterval: Duration

    private var active: Active?
    private var isPicking = false
    /// The clip has been taken off `active` but its file is **not closed yet**.
    /// Without this the gate would go idle the instant `closeActiveClip` began,
    /// which is precisely the window in which the folder must not be renamed and
    /// the app must not quit (ADR 0011 D8).
    private var closingCount = 0
    private var isClosing: Bool { closingCount > 0 }
    /// The folder of the clip being closed, so `activeFolder` keeps naming it
    /// until the file is really shut.
    private var closingFolder: URL?
    private var diskWatchdog: Task<Void, Never>?

    private struct Active {
        var fileName: String
        var quality: ScreenClipQuality
        var surface: ScreenRecorderSurface
        var writer: ScreenRecorderVideoWriting
        let timeline: ScreenClipTimeline?
        var firstFrameUptime: TimeInterval?
    }

    init(picker: ScreenRecorderSurfacePicking,
         streamer: ScreenRecorderStreaming,
         writerFactory: ScreenRecorderWriterMaking = ScreenRecorderLiveWriterFactory(),
         excludedBundleIDs: [String] = [AppPaths.bundleID],
         excludedWindowIDs: @escaping @MainActor () -> [UInt32] = { [] },
         availableBytes: @escaping (URL) -> Int64? = { ScreenRecorderDisk.availableBytes(at: $0) },
         now: @escaping () -> TimeInterval = { ScreenClipTimeline.currentUptime },
         fileManager: FileManager = .default,
         firstFrameTimeout: Duration = .seconds(5),
         diskPollInterval: Duration = .seconds(2)) {
        self.picker = picker
        self.streamer = streamer
        self.writerFactory = writerFactory
        self.excludedBundleIDs = excludedBundleIDs
        self.excludedWindowIDs = excludedWindowIDs
        self.availableBytes = availableBytes
        self.now = now
        self.fileManager = fileManager
        self.firstFrameTimeout = firstFrameTimeout
        self.diskPollInterval = diskPollInterval
    }

    /// True while the picker is up, a clip is being written, or a clip is being
    /// closed. The termination guard and the refile gate key off this.
    var isBusy: Bool { isPicking || active != nil || isClosing }

    /// The session folder a clip is being written into right now, so the refile
    /// gate can wait for *this* meeting's clip without blocking on, or stopping,
    /// a clip that belongs to the meeting after it. `nil` while the picker is up,
    /// because no file has been opened yet.
    ///
    /// It survives the closing window on purpose: the file is still open while
    /// it is being finalized, and that is exactly when the folder must not be
    /// renamed out from under it.
    var activeFolder: URL? {
        active?.writer.outputURL.deletingLastPathComponent() ?? closingFolder
    }

    func cancelPicking() {
        guard isPicking else { return }
        picker.cancelPicking()
    }

    // MARK: - ScreenCaptureBackend

    func start(_ request: ScreenCaptureRequest) async throws -> ScreenCaptureStarted? {
        guard active == nil, !isPicking else { throw ScreenRecorderSessionError.alreadyRecording }
        // The folder belongs to the capture that is already running. The engine
        // never creates it: after a refile that would resurrect a ghost folder
        // at the old path.
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: request.folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw ScreenRecorderSessionError.sessionFolderMissing
        }
        guard ScreenRecorderDisk.mayStartClip(freeBytes: availableBytes(request.folder)) else {
            throw ScreenRecorderSessionError.notEnoughDiskSpace
        }

        isPicking = true
        let picked: ScreenRecorderPickedSurface?
        do {
            picked = try await picker.pick(excludedBundleIDs: excludedBundleIDs,
                                           excludedWindowIDs: excludedWindowIDs())
        } catch {
            isPicking = false
            throw error
        }
        isPicking = false
        guard let picked else { return nil }

        let surface = picked.surface
        guard let pixelSize = ScreenRecorderPresets.pixelSize(for: surface, quality: request.quality) else {
            throw ScreenRecorderSessionError.unusableSurface
        }
        let settings = request.quality.settings
        let url = request.folder.appendingPathComponent(request.fileName)
        let writer = try writerFactory.makeWriter(url: url, pixelSize: pixelSize, settings: settings)

        streamer.onFirstFrame = { [weak self] uptime in
            guard let self, self.active?.firstFrameUptime == nil else { return }
            self.active?.firstFrameUptime = uptime
            // Clears a "no picture yet" line the first-frame wait may have put
            // on screen. Fired once per clip: the guard above sees to that.
            self.onPictureStateChanged?(true)
        }
        streamer.onStopped = { [weak self] message in
            guard let self else { return }
            Task { @MainActor in
                await self.finalizeFromEngine(
                    reason: message ?? PublicUICopy.text(
                        "The screen recording stopped: the shared window or display is gone.",
                        "La grabación de pantalla se detuvo: la ventana o pantalla compartida ya no está."))
            }
        }

        active = Active(fileName: request.fileName, quality: request.quality, surface: surface,
                        writer: writer, timeline: request.timeline, firstFrameUptime: nil)
        do {
            try await streamer.start(surface: picked, writer: writer,
                                     configuration: ScreenRecorderStreamConfiguration(
                                        pixelSize: pixelSize,
                                        framesPerSecond: settings.framesPerSecond))
        } catch {
            writer.cancel()
            active = nil
            throw error
        }

        // Give the first frame a chance to arrive before publishing the clip.
        // A late first frame can still supply its exact offset when the file closes.
        let deadline = ContinuousClock.now + firstFrameTimeout
        while active != nil, active?.firstFrameUptime == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }

        guard let running = active else {
            // Stopped from under us while we waited. `finalizeFromEngine` has
            // already closed the file and published the clip — but `nil` means
            // "the user dismissed the picker" to the controller, which would
            // land on a mute idle after the engine really did fail.
            throw ScreenRecorderSessionError.streamEndedWhileStarting
        }
        // The stream is alive and only the picture is late. Only `.complete`
        // frames are appended (`ScreenCaptureBackendLive`), so a window on
        // another Space, an occluded one or a sleeping display can take far
        // longer than this timeout to produce its first one — and tearing the
        // clip down here would throw away a recording that was about to work.
        // The clip keeps running with **no offset yet**; the UI is told there
        // is no picture so far, and says so instead of claiming a running
        // recording. If none ever arrives, `closeActiveClip` discards the file
        // at stop and `stop()` reports it as "no picture".
        if !running.writer.hasMedia {
            Log.rec.error("screen clip \(request.fileName, privacy: .public) has no picture yet after the first-frame wait")
            onPictureStateChanged?(false)
        }
        startDiskWatchdog(folder: request.folder)
        Log.rec.info("screen clip started \(request.fileName, privacy: .public) at \(Int(pixelSize.width), privacy: .public)x\(Int(pixelSize.height), privacy: .public)")
        return ScreenCaptureStarted(startedAtUptime: running.writer.firstFrameUptime ?? running.firstFrameUptime,
                                    surfaceKind: surface.kind,
                                    readabilityHint: ScreenRecorderPresets.readabilityHint(for: surface, quality: request.quality),
                                    owningAppName: ScreenRecorderPresets.sanitizedAppName(surface.owningAppName))
    }

    func stop() async throws -> ScreenClip {
        guard active != nil else { throw ScreenRecordingError.notRecording }
        // A clip was running, so a `nil` here means exactly one thing: not a
        // single frame ever arrived, the file was cancelled and its index entry
        // withdrawn. Saying "there is no screen recording to stop" for that
        // would be the second lie after an hour of recording nothing.
        guard let clip = await closeActiveClip() else {
            throw ScreenRecorderSessionError.noPictureReceived
        }
        return clip
    }

    // MARK: - Internals

    /// The engine ended the clip itself. Order matters: the finished clip is
    /// published first so `session.json` gets its duration and size, and only
    /// then does the banner hear about it and the controller drop the clip.
    private func finalizeFromEngine(reason: String) async {
        guard active != nil else { return }
        // Held across the callbacks as well as the close, so the gate cannot go
        // idle in the instant between the file closing and the clip's metadata
        // being published.
        closingCount += 1
        defer { closingCount -= 1 }
        let clip = await closeActiveClip()
        if let clip { onClipSelfFinished?(clip) }
        onStreamFailure?(reason)
    }

    /// Stops the stream, closes the file and turns what the engine knows into a
    /// `ScreenClip`. The duration comes from the monotonic clock rather than the
    /// media timeline, because a static screen produces very few frames and the
    /// media timeline would then report a clip far shorter than it was.
    private func closeActiveClip() async -> ScreenClip? {
        guard let running = active else { return nil }
        active = nil
        // Stays busy until the file is genuinely closed, not merely until it
        // stopped being the active clip.
        closingCount += 1
        closingFolder = running.writer.outputURL.deletingLastPathComponent()
        defer {
            closingCount -= 1
            if closingCount == 0 { closingFolder = nil }
        }
        diskWatchdog?.cancel()
        diskWatchdog = nil
        streamer.onFirstFrame = nil
        streamer.onStopped = nil
        try? await streamer.stop()

        let firstFrame = running.writer.firstFrameUptime ?? running.firstFrameUptime
        let end = now()
        let duration = firstFrame.map { ScreenClipTimeline.duration(fromUptime: $0, toUptime: end) }
        guard running.writer.hasMedia else {
            // Nothing was ever captured, so there is no file worth keeping.
            running.writer.cancel()
            onClipAbandoned?(running.fileName)
            Log.rec.error("screen clip \(running.fileName, privacy: .public) captured no frames and was discarded")
            return nil
        }
        let result = await running.writer.finish()
        if let failure = result.failureMessage {
            Log.rec.error("screen clip writer finished with an error: \(failure, privacy: .public)")
            // Logging it was the whole of the old behaviour: the UI reported a
            // perfectly normal clip over a file that is truncated or empty.
            onClipWriteFailure?(failure)
        }
        return ScreenClip(fileName: running.fileName,
                          quality: running.quality,
                          startOffsetSeconds: firstFrame.flatMap { running.timeline?.offset(atUptime: $0) },
                          durationSeconds: duration,
                          bytes: result.bytes,
                          surfaceKind: running.surface.kind,
                          owningAppName: ScreenRecorderPresets.sanitizedAppName(running.surface.owningAppName))
    }

    /// ADR 0011 D8's running floor. It stops the **clip**, finalizing it, and
    /// never touches the meeting's audio.
    private func startDiskWatchdog(folder: URL) {
        diskWatchdog?.cancel()
        diskWatchdog = Task { @MainActor [weak self, diskPollInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: diskPollInterval)
                guard !Task.isCancelled, let self, self.active != nil else { return }
                guard ScreenRecorderDisk.mustStopClip(freeBytes: self.availableBytes(folder)) else { continue }
                Log.rec.error("screen clip stopped: free disk space below the floor")
                await self.finalizeFromEngine(reason: ScreenRecorderDisk.stoppedForDiskMessage)
                return
            }
        }
    }
}
