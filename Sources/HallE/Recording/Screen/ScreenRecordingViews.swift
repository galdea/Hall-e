import SwiftUI
import AppKit

// Public API of this file — slice UI of ADR 0011. Everything an owner sees and
// touches; the state machine itself stays in `ScreenRecordingController`.
//
//   enum ScreenRecordingCopy                     every string, bilingual, pure
//       static func qualityChoice(_:) -> String  name + approximate MB/minute
//       static func clipSummary(_:) -> String    offset · duration · quality · size
//
//   struct ScreenRecordingControlModel           state + consent -> what to show
//       static func make(state:hasConsent:)      pure; the UI tests pin this
//       enum Affordance                          .blocked / .consent / .start /
//                                                .choosing / .recording / .finishing
//
//   @MainActor @Observable final class ScreenRecordingCenter
//       static let shared
//       static var backendFactory                installed by the capture slice
//       static func stopMeetingRecording(reason:)  the ONLY manual Stop path
//       var model: ScreenRecordingControlModel
//       var elapsed / isRecordingClip / isBusy
//       func start(quality:) / stop() / grantConsent() / refreshAvailability()
//       func finishBeforeMeetingStops() async
//
//   struct ScreenRecordingControl: View          the menu-bar popover control
//   struct ScreenRecordingBannerRow: View        the indicator in the red banner
//   struct ScreenClipsSection: View              the meeting detail's list
//
// Two rules this slice is responsible for, both from CORE's own comments:
//   * a clip is finalized BEFORE `RecordingService.stop(reason:)` runs, or the
//     pipeline's stale copy of the session overwrites it — hence the single
//     `stopMeetingRecording` helper every Stop button calls;
//   * nothing here ever renders `owningAppName`, a window title or a path.

// MARK: - Copy

enum ScreenRecordingCopy {
    static var record: String { PublicUICopy.text("Record screen", "Grabar pantalla") }
    static var stop: String { PublicUICopy.text("Stop screen recording", "Detener grabación de pantalla") }
    static var recordingNow: String { PublicUICopy.text("Recording screen", "Grabando pantalla") }
    static var choosing: String {
        PublicUICopy.text("Choose the window or screen to record…",
                          "Elige la ventana o la pantalla que quieres grabar…")
    }
    static var finishing: String { PublicUICopy.text("Saving the clip…", "Guardando el clip…") }

    /// Said once, under the control, so nobody has to find out by trying.
    static var neverUploaded: String {
        PublicUICopy.text("Saved next to the meeting's audio. Never uploaded.",
                          "Se guarda junto al audio de la reunión. Nunca se sube.")
    }

    /// The write that failed is the session's, not the file's: the video is on
    /// disk either way, which is what the recovery pass at launch is for.
    static var clipNotRecorded: String {
        PublicUICopy.text("The video was saved, but the meeting could not be updated. Hall-e will find the file again at the next launch.",
                          "El video se guardó, pero no se pudo actualizar la reunión. Hall-e volverá a encontrar el archivo en el próximo inicio.")
    }

    // MARK: Quality

    /// ADR 0011 D4: the size is part of the choice, so an owner on a laptop can
    /// see what an hour of high definition costs before picking it.
    static func qualityChoice(_ quality: ScreenClipQuality) -> String {
        let megabytes = Int(quality.settings.estimatedMegabytesPerMinute.rounded())
        let name = capitalizedFirst(quality.displayName)
        return PublicUICopy.text("\(name) · about \(megabytes) MB per minute",
                                 "\(name) · unos \(megabytes) MB por minuto")
    }

    private static func capitalizedFirst(_ value: String) -> String {
        guard let first = value.first else { return value }
        // Not `localizedCapitalized`: that would also capitalize the second
        // word, and "Alta Definición" is wrong in Spanish.
        return String(first).uppercased() + value.dropFirst()
    }

    // MARK: The meeting detail

    static var sectionTitle: String { PublicUICopy.text("Screen recordings", "Grabaciones de pantalla") }
    static var play: String { PublicUICopy.text("Play", "Reproducir") }
    static var reveal: String { PublicUICopy.text("Reveal", "Mostrar") }
    static var deleteClip: String { PublicUICopy.text("Delete clip…", "Eliminar clip…") }
    static var deleteClipConfirm: String { PublicUICopy.text("Delete video", "Eliminar video") }
    static var cancel: String { PublicUICopy.text("Cancel", "Cancelar") }

    static var deleteClipTitle: String {
        PublicUICopy.text("Delete this screen recording?", "¿Eliminar esta grabación de pantalla?")
    }

    static var deleteClipMessage: String {
        PublicUICopy.text("This permanently deletes the video file from this Mac. The meeting's audio and transcript are kept.",
                          "Esto elimina permanentemente el archivo de video de este Mac. El audio y la transcripción de la reunión se conservan.")
    }

    /// Why Delete is off while the meeting is still being recorded: the live
    /// session belongs to `RecordingService`, which writes it whole.
    static var deleteBlockedWhileRecording: String {
        PublicUICopy.text("Stop the meeting recording before deleting a clip.",
                          "Detén la grabación de la reunión antes de eliminar un clip.")
    }

    /// Transcription holds its own copy of the session while it runs, so a
    /// delete now would be clobbered by whichever side saves last. Same rule
    /// `RecordingDeletionService` applies to deleting a whole meeting.
    static var deleteBlockedWhileProcessing: String {
        PublicUICopy.text("Wait for this meeting to finish processing before deleting a clip.",
                          "Espera a que esta reunión termine de procesarse antes de eliminar un clip.")
    }

    /// Appended to the meeting's own delete confirmation (ADR 0011 D7): the
    /// deletion takes the whole session folder, and the videos are inside it,
    /// so the copy has to say so. `nil` when there is no clip, which keeps the
    /// existing confirmation byte-identical for every meeting without video.
    static func sessionDeleteClipsSentence(count: Int) -> String? {
        guard count > 0 else { return nil }
        if count == 1 {
            return PublicUICopy.text("Its screen recording is deleted with it.",
                                     "Su grabación de pantalla también se elimina.")
        }
        return PublicUICopy.text("Its \(count) screen recordings are deleted with it.",
                                 "Sus \(count) grabaciones de pantalla también se eliminan.")
    }

    // MARK: The menu-bar menu

    /// ADR 0011 §4: the running clip's item carries its elapsed time, because
    /// the menu is what an owner opens to find out whether the thing is still
    /// running. The disabled item says why it is disabled in its own title —
    /// a menu has nowhere else to put the sentence the popover shows below the
    /// control.
    static func menuTitle(_ item: ScreenRecordingMenuState.Item) -> String {
        switch item {
        case .stop(let elapsed):
            return "\(stop) · \(ScreenRecordingNotice.timestamp(max(0, elapsed)))"
        case .record(let quality):
            return PublicUICopy.text("Record screen · \(quality.displayName)",
                                     "Grabar pantalla · \(quality.displayName)")
        case .unavailable:
            return PublicUICopy.text("Record screen — start the meeting recording first",
                                     "Grabar pantalla — primero inicia la grabación de la reunión")
        }
    }

    // MARK: Accessibility
    //
    // VoiceOver reads a label, then a value. The labels below name the action
    // and, for a per-clip control, the clip it acts on — by file name only.
    // Never an app name, never a window title, never a path (ADR 0011
    // *Security*), which is the same rule the rendered rows follow.

    /// The split button: its label has to say what pressing it does, because
    /// pressing it records Light without opening the menu (ADR 0011 D4).
    static var recordAccessibilityLabel: String {
        PublicUICopy.text("Record screen in \(ScreenClipQuality.default.displayName) quality",
                          "Grabar pantalla en calidad \(ScreenClipQuality.default.displayName)")
    }

    static func elapsedAccessibilityLabel(_ seconds: TimeInterval) -> String {
        let stamp = ScreenRecordingNotice.timestamp(max(0, seconds))
        return PublicUICopy.text("Recording for \(stamp)", "Grabando desde hace \(stamp)")
    }

    static func playAccessibilityLabel(_ clip: ScreenClip) -> String {
        PublicUICopy.text("Play \(clip.fileName)", "Reproducir \(clip.fileName)")
    }

    static func revealAccessibilityLabel(_ clip: ScreenClip) -> String {
        PublicUICopy.text("Reveal \(clip.fileName) in the Finder",
                          "Mostrar \(clip.fileName) en el Finder")
    }

    static func deleteAccessibilityLabel(_ clip: ScreenClip) -> String {
        PublicUICopy.text("Delete \(clip.fileName)", "Eliminar \(clip.fileName)")
    }

    /// One line per clip. Reuses the notice's formatters so the detail and the
    /// artifact an AI reads can never disagree about a clip's length.
    static func clipSummary(_ clip: ScreenClip) -> String {
        var parts: [String] = []
        if let offset = clip.startOffsetSeconds {
            let stamp = ScreenRecordingNotice.timestamp(offset)
            parts.append(PublicUICopy.text("starts at \(stamp)", "empieza en \(stamp)"))
        } else {
            parts.append(PublicUICopy.text("start unknown", "inicio desconocido"))
        }
        if let duration = clip.durationSeconds {
            parts.append(ScreenRecordingNotice.timestamp(duration))
        } else {
            parts.append(PublicUICopy.text("did not finish", "no terminó"))
        }
        parts.append(clip.quality.displayName)
        if let bytes = clip.bytes { parts.append(ScreenRecordingNotice.size(bytes)) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - What the control shows

/// The control, described without SwiftUI. A pure function of the controller's
/// state and the stored consent, so every branch an owner can land in is
/// checkable in a test that never opens a window.
struct ScreenRecordingControlModel: Equatable {
    enum Affordance: Equatable {
        /// The feature cannot run; `reason` is already in `message`.
        case blocked
        /// First use: the one-time confirmation stands in for the quality menu.
        case consent
        /// Offer the quality choice. Light is preselected (ADR 0011 D4).
        case start
        case choosing
        case recording
        case finishing
    }

    var affordance: Affordance
    /// The one line under the control: the unavailable reason, the last
    /// failure, or what the app is waiting for. `nil` when there is nothing
    /// worth saying — the ordinary idle state says nothing.
    var message: String?
    /// A failure reads differently from "choosing a window"; the view tints it.
    var isProblem: Bool = false

    var isRecording: Bool { affordance == .recording }
    /// A file is being written or closed. The terminate guard and the clip's
    /// Delete control both key off this (ADR 0011 D8).
    var isBusy: Bool {
        switch affordance {
        case .choosing, .recording, .finishing: true
        case .blocked, .consent, .start: false
        }
    }

    static func make(state: ScreenRecordingState, hasConsent: Bool) -> ScreenRecordingControlModel {
        // A reachable idle state is either the quality menu or the one-time
        // confirmation, never both: the confirmation replaces the menu until
        // it is answered.
        let idle: Affordance = ScreenRecordingConsent.gate(hasConsent: hasConsent) == .proceed ? .start : .consent
        switch state {
        case .unavailable(let reason):
            return ScreenRecordingControlModel(affordance: .blocked, message: reason)
        case .idle:
            return ScreenRecordingControlModel(affordance: idle, message: nil)
        case .choosingSurface:
            return ScreenRecordingControlModel(affordance: .choosing, message: ScreenRecordingCopy.choosing)
        case .recording:
            return ScreenRecordingControlModel(affordance: .recording, message: nil)
        case .finishing:
            return ScreenRecordingControlModel(affordance: .finishing, message: ScreenRecordingCopy.finishing)
        case .failed(let message):
            // The message stays until the next start, which is why `failed`
            // lands on the same affordance as `idle` rather than its own.
            return ScreenRecordingControlModel(affordance: idle, message: message, isProblem: true)
        }
    }
}

// MARK: - What the menu-bar menu shows

/// ADR 0011 §2 and §4 in the right-click menu, described without AppKit.
///
/// The popover is the rich surface, but it is transient and it closes the
/// moment the system picker takes focus; the menu is the one place that still
/// answers "is a screen being recorded, and how do I stop it?" afterwards. The
/// item set is a pure function of three booleans so `StatusItemController` only
/// has to turn it into `NSMenuItem`s — and so its copy is checkable without a
/// status bar, the way `StatusMenuCopy` already is.
struct ScreenRecordingMenuState: Equatable {
    /// One entry in the menu. `stop` and `record` are actionable; `unavailable`
    /// is the disabled item ADR 0011's *Consequences* promises a user who never
    /// records a screen ever sees.
    enum Item: Equatable {
        case stop(elapsed: TimeInterval)
        case record(ScreenClipQuality)
        case unavailable
    }

    /// False in the Mac App Store build, where the feature is gated off
    /// entirely (ADR 0011 D2) and the menu gains nothing at all.
    var isAvailable: Bool
    var isMeetingRecording: Bool
    var isRecordingClip: Bool
    var elapsed: TimeInterval

    /// Read from the live app. Kept separate from `items` so the rule can be
    /// exercised without a recorder.
    @MainActor
    static func live() -> ScreenRecordingMenuState {
        let center = ScreenRecordingCenter.shared
        return ScreenRecordingMenuState(isAvailable: DistributionCapabilities.supportsScreenRecording,
                                        isMeetingRecording: RecordingService.shared.isRecording,
                                        isRecordingClip: center.isRecordingClip,
                                        elapsed: center.elapsed)
    }

    var items: [Item] {
        guard isAvailable else { return [] }
        if isRecordingClip { return [.stop(elapsed: elapsed)] }
        // ADR 0011 D4: both qualities, Light first, rebuilt from `allCases`
        // every time the menu opens, so there is no remembered choice here
        // either.
        guard isMeetingRecording else { return [.unavailable] }
        return ScreenClipQuality.allCases.map(Item.record)
    }

    /// The titles, in the app's current language.
    var titles: [String] { items.map(ScreenRecordingCopy.menuTitle) }
}

// MARK: - The one controller the UI talks to

@MainActor
@Observable
final class ScreenRecordingCenter {
    static let shared = ScreenRecordingCenter()

    /// The backend of the *fallback* controller only — the one built when
    /// `ScreenRecorderCenter` was never installed (tests, and any moment before
    /// the launch path has run). In the app the backend is never taken from
    /// here: `ScreenRecorderCenter.installLive()` owns the real engine, and
    /// `controller` below adopts its controller.
    nonisolated(unsafe) static var backendFactory: @MainActor () -> ScreenCaptureBackend = {
        UnavailableScreenCaptureBackend()
    }

    /// Built only when no `ScreenRecorderCenter` is installed; dropped the
    /// moment one is.
    @ObservationIgnored private var fallbackController: ScreenRecordingController?

    /// The app's one screen-recording controller.
    ///
    /// `AppDelegate` calls `ScreenRecorderCenter.installLive()`, which builds
    /// the real capture engine and wires *its* controller to the clip index,
    /// the offset merge and ADR 0011 D8's settle gates. That controller is the
    /// only one the app may drive: a second one would write clips no gate can
    /// see — not the finalize gate, not the refile gate, not the terminate
    /// guard — and the two would race for the same clip numbers.
    ///
    /// Resolved on every read rather than captured at `init`, because this
    /// object is lazy and nothing guarantees it is first touched after the
    /// install. The installed controller always wins.
    var controller: ScreenRecordingController {
        if let installed = ScreenRecorderCenter.current?.controller {
            // Its `onClipStarted` / `onClipFinished` belong to
            // `ScreenRecorderCenter.wire()` and are deliberately left alone:
            // re-assigning them here would drop the folder fallback and the
            // offset merge the engine does on a clip's way to `session.json`.
            fallbackController = nil
            return installed
        }
        if let fallbackController { return fallbackController }
        // No engine: it records nothing, but it still answers "why not?" in the
        // owner's language instead of the control disappearing.
        let fallback = ScreenRecordingController(backend: Self.backendFactory()) {
            ScreenRecordingCenter.liveContext()
        }
        fallback.onClipStarted = { clip in
            // Published the moment capture begins, with no duration: that entry
            // is what makes a clip interrupted by a crash recognisable later.
            _ = RecordingService.shared.recordScreenClip(clip)
        }
        fallback.onClipFinished = { [weak self] clip in
            guard let self else { return }
            self.writeFailure = RecordingService.shared.recordScreenClip(clip)
                ? nil : ScreenRecordingCopy.clipNotRecorded
        }
        fallbackController = fallback
        return fallback
    }
    /// Seconds the running clip has been recording. Its own one-second task
    /// drives it, and only while a clip runs — `SharedClock` ticks every thirty
    /// seconds, which is right for an agenda and useless for a stopwatch.
    private(set) var elapsed: TimeInterval = 0
    /// Set when `RecordingService` refused the clip's metadata. The video is
    /// still on disk; this says the meeting did not learn about it.
    private(set) var writeFailure: String?
    /// Bumped whenever something a view renders changed, so `@Observable`
    /// re-renders views that read the controller's state through this object.
    private(set) var revision = 0

    private var ticker: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        // The controller reads availability once at init and again on start, so
        // without this the control would still say "start the meeting first"
        // after a meeting had started.
        observers.append(NotificationCenter.default.addObserver(
            forName: .halleRecordingChanged, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ScreenRecordingCenter.shared.meetingStateChanged() }
            })
    }

    /// Everything the controller is allowed to know about the live meeting.
    /// `sessionFolder` is nil unless a capture is actually running, so a
    /// finished session can never become a screen-only one (ADR 0011 D3).
    static func liveContext() -> ScreenRecordingContext {
        let recorder = RecordingService.shared
        let session = recorder.isRecording ? recorder.currentSession : nil
        return ScreenRecordingContext(isMacAppStore: !DistributionCapabilities.supportsScreenRecording,
                                      isMeetingRecording: recorder.isRecording,
                                      sessionFolder: session?.folderURL,
                                      recordedClips: session?.screenClips ?? [],
                                      timeline: recorder.screenClipTimeline)
    }

    // MARK: Reading

    var model: ScreenRecordingControlModel {
        // Read so a view re-renders when something changed that is not the
        // controller's own state: answering the consent reminder writes a
        // preference, which SwiftUI cannot observe on its own.
        _ = revision
        var model = ScreenRecordingControlModel.make(state: controller.state,
                                                     hasConsent: ScreenRecordingConsent.isGranted)
        // A refused write outranks "nothing to say": the owner should not have
        // to find the missing clip in a notice weeks later.
        if let writeFailure, model.message == nil {
            model.message = writeFailure
            model.isProblem = true
        }
        return model
    }

    var isRecordingClip: Bool { controller.state.isRecording }
    /// ADR 0011 D8: a file is still being written or closed.
    var isBusy: Bool { controller.state.isBusy }
    /// The banner stays as quiet as it is today: it takes a running clip or a
    /// problem to make it appear for screen recording's sake.
    var showsInBanner: Bool {
        if isBusy { return true }
        if case .failed = controller.state { return true }
        return writeFailure != nil
    }

    // MARK: Acting

    func refreshAvailability() {
        controller.refreshAvailability()
        publish()
    }

    func start(quality: ScreenClipQuality = .default) async {
        guard ScreenRecordingConsent.gate(hasConsent: ScreenRecordingConsent.isGranted) == .proceed else { return }
        writeFailure = nil
        publish()
        await controller.start(quality: quality)
        syncTicker()
        publish()
    }

    func stop() async {
        await controller.stop()
        syncTicker()
        publish()
    }

    /// Answering the one-time confirmation. The clip is not started here: the
    /// owner picks a quality next, with the reminder already read.
    func grantConsent() {
        ScreenRecordingConsent.isGranted = true
        publish()
    }

    /// CORE's ordering contract, as one call: finalize a running clip before
    /// the meeting's audio stops, because `RecordingService.finalize` hands a
    /// copy of the session to the pipeline and a clip recorded after that is
    /// dropped. Safe to call when nothing is running.
    func finishBeforeMeetingStops() async {
        await controller.meetingRecordingWillStop()
        // `meetingRecordingWillStop` acts only on a *recording* clip, so a Stop
        // that lands while the previous clip is still being written through
        // would race it: the audio would stop, `finalize` would hand the
        // pipeline its copy of the session, and the clip would be recorded into
        // a session nobody reads again. Wait the writer out instead.
        var waited = 0
        while case .finishing = controller.state, waited < Self.finishWaitLimit {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        syncTicker()
        publish()
    }

    /// Ten seconds. A writer still closing after that is not going to be
    /// rescued by waiting longer, and the meeting's audio must not be held
    /// hostage to it — the file keeps its fragments either way, and the launch
    /// pass reports the clip as unfinalized.
    private static let finishWaitLimit = 100

    /// The only manual Stop path in the app's UI: ordering first, audio second.
    /// Every Stop button this slice owns calls it instead of `RecordingService`.
    static func stopMeetingRecording(reason: RecordingStopReason = .manual) {
        Task { @MainActor in
            await shared.finishBeforeMeetingStops()
            RecordingService.shared.stop(reason: reason)
        }
    }

    // MARK: Private

    /// Re-renders the SwiftUI views that read this object and tells the status
    /// item, which is the only indicator left once the transient popover closes
    /// behind the system picker. A separate name from `.halleRecordingChanged`
    /// on purpose: a clip is not a meeting, and the library reloads that
    /// notification triggers have nothing to do here.
    private func publish() {
        revision += 1
        NotificationCenter.default.post(name: .halleScreenRecordingChanged, object: nil)
    }

    private func meetingStateChanged() {
        // A running clip is never abandoned by a refresh — the controller
        // leaves a busy state alone — so this only ever moves the control
        // between "start the meeting first" and ready.
        refreshAvailability()
        syncTicker()
    }

    private func syncTicker() {
        guard isRecordingClip else {
            ticker?.cancel()
            ticker = nil
            elapsed = 0
            return
        }
        guard ticker == nil else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, case .recording(let startedAt, _) = self.controller.state else { break }
                self.elapsed = max(0, Date().timeIntervalSince(startedAt))
                try? await Task.sleep(for: .seconds(1))
            }
            // The stream can die on its own, which changes the state without
            // anything calling back here; the loop above notices and lands.
            self?.ticker = nil
            self?.elapsed = 0
            self?.publish()
        }
    }
}

extension Notification.Name {
    /// A screen clip started, stopped or failed. Deliberately not
    /// `.halleRecordingChanged`: that one reloads the recording library.
    static let halleScreenRecordingChanged = Notification.Name("cl.gabriel.hall-e.screenRecordingChanged")
}

// MARK: - The control

/// Where the owner starts and stops a clip: the menu-bar popover, right under
/// the row that already starts and stops the meeting's audio. The popover is
/// the one surface reachable in a second from inside a call, without hunting
/// for a window — and it is the surface that already answers "am I recording?".
///
/// Hidden entirely in the Mac App Store build (ADR 0011 D2).
struct ScreenRecordingControl: View {
    @State private var center = ScreenRecordingCenter.shared

    private var model: ScreenRecordingControlModel { center.model }

    var body: some View {
        if DistributionCapabilities.supportsScreenRecording {
            VStack(alignment: .leading, spacing: 4) {
                control
                if let message = model.message {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(model.isProblem ? Color.orange : Color.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .onAppear { center.refreshAvailability() }
        }
    }

    @ViewBuilder
    private var control: some View {
        switch model.affordance {
        case .recording:
            HStack(spacing: 8) {
                Label(ScreenRecordingCopy.recordingNow, systemImage: "rectangle.on.rectangle")
                    .foregroundStyle(.purple).lineLimit(1)
                Text(center.elapsed.formattedDuration).monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel(ScreenRecordingCopy.elapsedAccessibilityLabel(center.elapsed))
                Spacer(minLength: 6)
                Button(ScreenRecordingCopy.stop) { Task { await center.stop() } }
                    .controlSize(.small)
                    .accessibilityLabel(ScreenRecordingCopy.stop)
            }.font(.caption)
        case .consent:
            ScreenRecordingConsentRow { center.grantConsent() }
        case .choosing, .finishing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text(ScreenRecordingCopy.record).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 6)
            }.font(.caption)
        case .start, .blocked:
            HStack(spacing: 8) {
                qualityMenu
                Spacer(minLength: 6)
                if model.affordance == .start {
                    Text(ScreenRecordingCopy.neverUploaded)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    /// ADR 0011 D4: Light is preselected *every time*. A split button is what
    /// makes that literally true — pressing it records Light, and the other
    /// quality is one step further in. Both are rebuilt from `allCases` on
    /// every open and neither is ever written back, so there is no "last used
    /// quality" to remember.
    private var qualityMenu: some View {
        Menu {
            ForEach(ScreenClipQuality.allCases, id: \.self) { quality in
                Button(ScreenRecordingCopy.qualityChoice(quality)) {
                    Task { await center.start(quality: quality) }
                }
            }
        } label: {
            Label(ScreenRecordingCopy.record, systemImage: "rectangle.on.rectangle")
                .font(.caption).lineLimit(1)
        } primaryAction: {
            Task { await center.start(quality: .default) }
        }
        .menuStyle(.button)
        .controlSize(.small)
        .fixedSize()
        .disabled(model.affordance == .blocked)
        .help(ScreenRecordingCopy.qualityChoice(.default))
        // The visible label is two words; VoiceOver gets the whole decision,
        // including which quality the primary action records in.
        .accessibilityLabel(ScreenRecordingCopy.recordAccessibilityLabel)
    }
}

/// The one-time confirmation, inline. Not a sheet and not an alert: the
/// popover it lives in is transient, and a panel opening over a call the owner
/// is mid-sentence in is exactly the interruption D7 is trying to avoid.
private struct ScreenRecordingConsentRow: View {
    let onAccept: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if expanded {
                Text(ScreenRecordingConsent.title).font(.caption.weight(.semibold))
                Text(ScreenRecordingConsent.body)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(ScreenRecordingConsent.accept) { expanded = false; onAccept() }
                        .controlSize(.small).buttonStyle(.borderedProminent)
                    Button(ScreenRecordingConsent.decline) { expanded = false }
                        .controlSize(.small)
                    Spacer(minLength: 0)
                }
            } else {
                HStack(spacing: 8) {
                    Button { expanded = true } label: {
                        Label(ScreenRecordingCopy.record, systemImage: "rectangle.on.rectangle")
                            .font(.caption).lineLimit(1)
                    }
                    .buttonStyle(.borderless)
                    Spacer(minLength: 6)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - The indicator

/// The visible "a screen is being recorded" state, in the banner the meeting
/// recording already uses. It appears only while a clip runs or a problem is
/// waiting to be read, so an ordinary meeting's banner is unchanged.
struct ScreenRecordingBannerRow: View {
    @State private var center = ScreenRecordingCenter.shared

    var body: some View {
        let model = center.model
        HStack(spacing: 8) {
            // Decorative: the text beside it already says a screen is being
            // recorded, and VoiceOver reading "rectangle on rectangle" first
            // would only get in the way.
            Image(systemName: "rectangle.on.rectangle").foregroundStyle(.purple)
                .accessibilityHidden(true)
            if model.isRecording {
                Text("\(ScreenRecordingCopy.recordingNow) · \(center.elapsed.formattedDuration)")
                    .monospacedDigit()
                    .accessibilityLabel(
                        "\(ScreenRecordingCopy.recordingNow) · \(ScreenRecordingCopy.elapsedAccessibilityLabel(center.elapsed))")
            } else if let message = model.message {
                Text(message).lineLimit(2)
            }
            Spacer(minLength: 6)
            if model.isRecording {
                Button(ScreenRecordingCopy.stop) { Task { await center.stop() } }
                    .controlSize(.small)
                    .accessibilityLabel(ScreenRecordingCopy.stop)
            }
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
}

// MARK: - The meeting detail

/// ADR 0011 D5 and D7 in the meeting detail: what was recorded, how long it
/// ran, how big it is, and the three things an owner can do with it. The list
/// comes from `ScreenClipStore.rebuild`, not from `session.screenClips`, so a
/// clip whose metadata was lost still appears.
struct ScreenClipsSection: View {
    /// What the meeting actually holds, files included — the same reconciliation
    /// the section itself lists from, so the delete confirmation can never
    /// promise fewer videos than the folder contains.
    static func clipCount(for session: RecordingSession) -> Int {
        ScreenRecordingNotice.count(for: ScreenClipStore.rebuild(recorded: session.screenClips,
                                                                 in: session.folderURL))
    }

    let session: RecordingSession
    /// True while this very meeting is still being recorded: the live session
    /// belongs to `RecordingService`, which writes it whole, so a delete here
    /// would be overwritten at the next save.
    let isLive: Bool

    @State private var reloads = 0
    @State private var pendingDeletion: ScreenClip?
    @State private var error: String?

    private var clips: [ScreenClip] {
        // `reloads` is read so a delete re-runs this; the value itself is not
        // used for anything.
        _ = reloads
        return ScreenClipStore.rebuild(recorded: session.screenClips, in: session.folderURL)
    }

    var body: some View {
        // The refresh is attached to a container that is always in the tree:
        // an empty section still has to notice the meeting's *first* clip.
        content
            // A clip recorded while this meeting's detail is open has to appear
            // without the owner reopening the row. The list is rebuilt from the
            // folder, so bumping `reloads` is the whole refresh.
            .onReceive(NotificationCenter.default.publisher(for: .halleScreenRecordingChanged)) { _ in
                reloads += 1
            }
    }

    @ViewBuilder
    private var content: some View {
        let items = clips
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label(ScreenRecordingCopy.sectionTitle, systemImage: "rectangle.on.rectangle").font(.headline)
                ForEach(items) { clip in row(clip) }
                if isLive {
                    Text(ScreenRecordingCopy.deleteBlockedWhileRecording)
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .confirmationDialog(ScreenRecordingCopy.deleteClipTitle,
                                isPresented: Binding(get: { pendingDeletion != nil },
                                                     set: { if !$0 { pendingDeletion = nil } }),
                                titleVisibility: .visible) {
                Button(ScreenRecordingCopy.deleteClipConfirm, role: .destructive) {
                    if let clip = pendingDeletion { delete(clip) }
                    pendingDeletion = nil
                }
                Button(ScreenRecordingCopy.cancel, role: .cancel) { pendingDeletion = nil }
            } message: {
                Text(ScreenRecordingCopy.deleteClipMessage)
            }
        }
    }

    /// Narrow-width safe: the name and its summary stack, and the three
    /// controls sit on their own line rather than being squeezed beside them.
    private func row(_ clip: ScreenClip) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            // The bare file name, never a path — the same name the notice an AI
            // reads uses, so the two can be matched up by eye.
            Text(clip.fileName).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
            Text(ScreenRecordingCopy.clipSummary(clip))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                // Three buttons whose visible labels repeat down the list, so
                // each carries the clip's own name for VoiceOver.
                Button(ScreenRecordingCopy.play) { open(clip) }.buttonStyle(.link)
                    .accessibilityLabel(ScreenRecordingCopy.playAccessibilityLabel(clip))
                Button(ScreenRecordingCopy.reveal) { reveal(clip) }.buttonStyle(.link)
                    .accessibilityLabel(ScreenRecordingCopy.revealAccessibilityLabel(clip))
                Button(ScreenRecordingCopy.deleteClip, role: .destructive) { pendingDeletion = clip }
                    .buttonStyle(.link).disabled(isLive)
                    .accessibilityLabel(ScreenRecordingCopy.deleteAccessibilityLabel(clip))
                    .accessibilityHint(isLive ? ScreenRecordingCopy.deleteBlockedWhileRecording : "")
                Spacer(minLength: 0)
            }.font(.caption)
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func url(_ clip: ScreenClip) -> URL {
        session.folderURL.appendingPathComponent(clip.fileName)
    }

    private func open(_ clip: ScreenClip) { NSWorkspace.shared.open(url(clip)) }
    private func reveal(_ clip: ScreenClip) { NSWorkspace.shared.activateFileViewerSelecting([url(clip)]) }

    /// The guarded helper from CORE does the work: it refuses a name that is
    /// not one of ours and refuses to leave the session's own folder. Saving
    /// the session afterwards is this caller's job — and because that save
    /// writes the session whole, nobody else may hold a copy of it meanwhile.
    private func delete(_ clip: ScreenClip) {
        guard !isLive else { return }
        guard !RecordingCoordinator.isProcessing(sessionID: session.id) else {
            error = ScreenRecordingCopy.deleteBlockedWhileProcessing
            return
        }
        // Start from what is on disk, not from this view's captured `session`:
        // `save()` writes the session whole, so a second delete made against a
        // struct from before the first one would write the first clip's entry
        // back into `screenClips`, naming a file that is gone.
        var updated = Self.onDisk(session)
        do {
            try ScreenClipStore.deleteClip(named: clip.fileName, from: &updated, in: AppPaths.recordingsDir)
            updated.save()
            error = nil
            reloads += 1
            // ADR 0011 D6: no artifact an AI reads may still name a deleted
            // file. This is the re-render entry point the notice slice left for
            // exactly this caller — it re-reads the session from disk itself.
            RecordingCoordinator.screenClipsChanged(sessionID: session.id)
            NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
            // The clip set changed, which is what this notification means. It is
            // what tells the meeting detail's delete confirmation to recount, so
            // it cannot promise a video that was just removed.
            NotificationCenter.default.post(name: .halleScreenRecordingChanged, object: nil)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The session as `session.json` currently holds it, falling back to the
    /// value this view was handed when the library cannot find it (a folder
    /// refiled out from under us, which the save below would recreate wrongly
    /// — so the fallback keeps today's behaviour rather than inventing one).
    private static func onDisk(_ session: RecordingSession) -> RecordingSession {
        RecordingStore.allSessions().first { $0.id == session.id } ?? session
    }
}
