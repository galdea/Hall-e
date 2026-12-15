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

    /// Said once, under the control, so nobody has to find out by trying. The
    /// consent sheet only appears the first time, so the privacy half stays.
    static var neverUploaded: String {
        PublicUICopy.text("Never uploaded.", "Nunca se sube.")
    }

    /// The write that failed is the session's, not the file's: the video is on
    /// disk either way, which is what the recovery pass at launch is for.
    static var clipNotRecorded: String {
        PublicUICopy.text("The video was saved, but the meeting could not be updated. Imba-Context will find the file again at the next launch.",
                          "El video se guardó, pero no se pudo actualizar la reunión. Imba-Context volverá a encontrar el archivo en el próximo inicio.")
    }

    /// The file is on disk but it is truncated or empty: the writer ended in
    /// `.failed` while the clip was closing. Never the system's own error text,
    /// which is not copy and could reach a notification.
    static var clipWriteFailed: String {
        PublicUICopy.text("The video file could not be finished, so this screen recording is incomplete.",
                          "No se pudo terminar el archivo de video, así que esta grabación de pantalla quedó incompleta.")
    }

    /// Offered beside a failure the owner can simply retry.
    static var tryAgain: String { PublicUICopy.text("Try again", "Reintentar") }

    /// Offered beside a refusal, which only System Settings can undo.
    static var openSystemSettings: String {
        PublicUICopy.text("Open System Settings", "Abrir Ajustes del Sistema")
    }

    /// A clip is running and the surface has sent no picture yet — a window on
    /// another Space, an occluded one, a display that has gone to sleep. The
    /// recording is kept: the picture may still arrive, and it is stamped with
    /// its real offset when it does. Says what to do if it never does.
    static var noPictureYet: String {
        PublicUICopy.text("No picture has arrived from what you chose yet. Bring that window to the front, or stop and choose again.",
                          "Todavía no llega ninguna imagen de lo que elegiste. Trae esa ventana al frente, o detén y vuelve a elegir.")
    }

    /// Shown in the meeting detail when a clip was tried in this session and
    /// produced nothing. Held in memory only: it never reaches `session.json`
    /// and never reaches the notice an AI reads (ADR 0011 D5, D6).
    static var attemptedWithoutAClip: String {
        PublicUICopy.text("A screen recording was attempted for this meeting and nothing was saved.",
                          "Se intentó grabar la pantalla de esta reunión y no se guardó nada.")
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
        case .recordDefault:
            return record
        case .record(let quality):
            return PublicUICopy.text("Record screen · \(quality.displayName)",
                                     "Grabar pantalla · \(quality.displayName)")
        case .needsConsent:
            return PublicUICopy.text("Record screen — read the reminder first…",
                                     "Grabar pantalla — primero lee el aviso…")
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

    /// The visible label of the pull-down beside the record button. A verb,
    /// because every item in it starts recording: as "Quality" it read as a
    /// setting, and picking a setting began a capture. The items complete the
    /// sentence — "Record in… · High definition · about 60 MB per minute".
    static var recordIn: String { PublicUICopy.text("Record in…", "Grabar en…") }

    /// The menu beside it. It is a separate control, so it needs its own
    /// label — the owner's bug was a single control that looked like one button
    /// and behaved like a menu.
    static var qualityMenuAccessibilityLabel: String {
        PublicUICopy.text("Record the screen in the quality you choose",
                          "Grabar la pantalla en la calidad que elijas")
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
    /// What went wrong, when something did. The view branches on this rather
    /// than on the sentence: *Open System Settings* for a refusal, *Try again*
    /// for everything the owner can simply retry.
    var problem: ScreenRecordingProblem?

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
        case .failed(let message, let problem):
            // The message stays until the next start, which is why `failed`
            // lands on the same affordance as `idle` rather than its own.
            return ScreenRecordingControlModel(affordance: idle, message: message,
                                               isProblem: true, problem: problem)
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
        /// The plain default. Clicking it records Light and asks nothing —
        /// ADR 0011 D4's "Light preselected every single time", made
        /// clickable. The menu used to offer two peer qualities and no
        /// default at all, which is where "it quietly asked me a question"
        /// was literally true.
        case recordDefault
        /// The other quality, as its own visible item under the default
        /// (ADR 0011's two-item control). It records too, so neither item is
        /// a question that has to be answered before anything happens.
        case record(ScreenClipQuality)
        /// The one-time reminder has not been answered yet. The item says so
        /// and opens the popover with the reminder already open, instead of
        /// looking like a record command that does nothing.
        case needsConsent
        case unavailable

    }

    /// False in the Mac App Store build, where the feature is gated off
    /// entirely (ADR 0011 D2) and the menu gains nothing at all.
    var isAvailable: Bool
    var isMeetingRecording: Bool
    var isRecordingClip: Bool
    var elapsed: TimeInterval
    /// The one-time confirmation (ADR 0011 D7) has been answered.
    var hasConsent: Bool = true

    /// Read from the live app. Kept separate from `items` so the rule can be
    /// exercised without a recorder.
    @MainActor
    static func live() -> ScreenRecordingMenuState {
        let center = ScreenRecordingCenter.shared
        return ScreenRecordingMenuState(isAvailable: DistributionCapabilities.supportsScreenRecording,
                                        isMeetingRecording: RecordingService.shared.isRecording,
                                        isRecordingClip: center.isRecordingClip,
                                        elapsed: center.elapsed,
                                        hasConsent: ScreenRecordingConsent.isGranted)
    }

    var items: [Item] {
        guard isAvailable else { return [] }
        if isRecordingClip { return [.stop(elapsed: elapsed)] }
        guard isMeetingRecording else { return [.unavailable] }
        guard hasConsent else { return [.needsConsent] }
        // One default item that records, with High definition visible below it.
        // Still rebuilt every time the menu opens and still never written
        // back, so there is no remembered choice here either (ADR 0011 D4).
        return [.recordDefault, .record(.highDefinition)]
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
        fallback.onStateChanged = { [weak self] in self?.controllerStateChanged() }
        fallback.onClipStarted = { clip in
            // Published the moment capture begins, with no duration: that entry
            // is what makes a clip interrupted by a crash recognisable later.
            _ = RecordingService.shared.recordScreenClip(clip)
        }
        fallback.onClipFinished = { [weak self] clip in
            guard let self else { return }
            if RecordingService.shared.recordScreenClip(clip) {
                // Only the refusal this very call would have raised. A blanket
                // clear would erase a `.writeFailed` set moments earlier in the
                // same close, which is about the file itself.
                self.clearClipProblem(.clipNotRecorded)
            } else {
                self.reportClipProblem(.clipNotRecorded, message: ScreenRecordingCopy.clipNotRecorded)
            }
        }
        fallbackController = fallback
        return fallback
    }
    /// Seconds the running clip has been recording. Its own one-second task
    /// drives it, and only while a clip runs — `SharedClock` ticks every thirty
    /// seconds, which is right for an agenda and useless for a stopwatch.
    private(set) var elapsed: TimeInterval = 0
    /// Set when a clip's file is on disk but something about it went wrong
    /// after the recording itself: the meeting could not be told, or the file
    /// could not be finished. Outranks "nothing to say" in `model`.
    private(set) var writeFailure: String?
    private(set) var writeFailureProblem: ScreenRecordingProblem?
    /// The surface chosen for the running clip has sent no picture yet. Set
    /// when the engine's first-frame wait runs out with the stream still
    /// alive, cleared when a frame finally arrives.
    private(set) var noPictureYet = false
    /// Meetings where a clip was attempted in this run of the app and produced
    /// nothing. Memory only: ADR 0011 D5/D6 keep `session.json` and the notice
    /// an AI reads to clips that exist, so a failed attempt may not be written
    /// to either — but a meeting somebody tried to record must not look
    /// identical to one nobody ever touched.
    ///
    /// Keyed by the meeting's id, not by its folder: `RecordingLibrary.refile`
    /// moves the folder after transcription, and the folder-keyed version of
    /// this set went quiet at exactly the moment the owner went looking.
    private var attemptedSessions: Set<UUID> = []
    /// The meeting the clip being attempted belongs to, captured at `start`,
    /// so a failure that arrives later — a stream that died, a stop that found
    /// no picture — is still filed under the right meeting.
    @ObservationIgnored private var attemptSessionID: UUID?
    /// Bumped whenever something a view renders changed, so `@Observable`
    /// re-renders views that read the controller's state through this object.
    private(set) var revision = 0
    /// Bumped when something asks for the one-time reminder to be opened.
    private(set) var consentReminderRequests = 0
    @ObservationIgnored private var pendingConsentReminder = false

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
        let base = ScreenRecordingControlModel.make(state: controller.state,
                                                    hasConsent: ScreenRecordingConsent.isGranted)
        var model = Self.applying(writeFailure: writeFailure, problem: writeFailureProblem, to: base)
        if model.affordance == .recording {
            // A clip that is running with nothing in the picture says so
            // rather than showing the readability hint, which would read as
            // "this is going well".
            model.message = noPictureYet ? ScreenRecordingCopy.noPictureYet : controller.readabilityHint
            model.isProblem = noPictureYet
        }
        return model
    }

    /// How a problem that outlives the controller's own state is folded into
    /// the control. Pure, so the precedence can be checked without the app's
    /// singleton, a recorder or a preference.
    ///
    /// The write failure **outranks** the state's sentence whenever nothing is
    /// being written. It used to apply only when the state had nothing at all
    /// to say, and the ordinary end of a meeting lands on `.unavailable`,
    /// whose reason is "start the meeting recording first" — so the one case
    /// the owner had to hear about, a truncated file at the end of a call, was
    /// also the one case that said nothing.
    static func applying(writeFailure: String?, problem: ScreenRecordingProblem?,
                         to model: ScreenRecordingControlModel) -> ScreenRecordingControlModel {
        guard let writeFailure, !model.isBusy else { return model }
        var model = model
        model.message = writeFailure
        model.isProblem = true
        model.problem = problem
        return model
    }

    var isRecordingClip: Bool { controller.state.isRecording }
    /// ADR 0011 D8: a file is still being written or closed.
    var isBusy: Bool { controller.state.isBusy }
    /// The system picker is up and the app is waiting on the owner. Separate
    /// from `isBusy`, which also covers a file being closed — nobody is being
    /// waited on for that.
    var isChoosingSurface: Bool { controller.state == .choosingSurface }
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
        // A second press while the picker is up, or while a file is being
        // closed, is refused by the controller anyway — but it used to clear
        // the live failure sentence on its way to being refused, leaving the
        // owner with no message and no recording.
        guard !controller.state.isBusy else { return }
        // Audit 2.13: this used to return silently, so any caller that forgot
        // to check the gate inherited a no-op. It now opens the reminder, which
        // is the one thing that can get past it — the same answer the status
        // menu's item gives.
        guard ScreenRecordingConsent.gate(hasConsent: ScreenRecordingConsent.isGranted) == .proceed else {
            requestConsentReminder()
            publish()
            return
        }
        writeFailure = nil
        writeFailureProblem = nil
        noPictureYet = false
        attemptSessionID = RecordingService.shared.currentSession?.id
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

    /// Answering the one-time confirmation. It continues straight into the
    /// recording its own button promises — the label is the verb *record*, and
    /// the owner who has just read the reminder should not have to find the
    /// control again and press it a third time.
    func grantConsentAndStart(quality: ScreenClipQuality = .default) async {
        await Self.acceptReminder(grant: {
            ScreenRecordingConsent.isGranted = true
            self.publish()
        }, start: { await self.start(quality: quality) })
    }

    /// The two steps the accept button is, in the order they have to happen,
    /// with neither the preference nor the recorder wired in — so a test can
    /// drive the button's whole behaviour against a fake recorder without
    /// writing the app's real `UserDefaults`, which other suites are reading in
    /// parallel. Granting comes first because `start` refuses while the gate
    /// still says `.ask`.
    static func acceptReminder(grant: () -> Void, start: () async -> Void) async {
        grant()
        await start()
    }

    /// Writes the preference without recording. The Settings pane's "ask me
    /// again" row is the only caller that wants this on its own.
    func grantConsent() {
        ScreenRecordingConsent.isGranted = true
        publish()
    }

    /// Something went wrong with a clip's file after the recording itself. The
    /// control shows it, the status item tints, and — if nothing is on screen
    /// to carry it — one notification is posted with fixed copy.
    func reportClipProblem(_ problem: ScreenRecordingProblem, message: String) {
        writeFailure = message
        writeFailureProblem = problem
        controller.report(problem, message: message)
        publish()
    }

    /// Drops a problem of exactly this kind, because the thing it described
    /// has since succeeded. Narrow on purpose: one clip's close can raise a
    /// write failure and then index perfectly well, and the file is still
    /// truncated.
    func clearClipProblem(_ problem: ScreenRecordingProblem) {
        guard writeFailureProblem == problem else { return }
        writeFailure = nil
        writeFailureProblem = nil
        publish()
    }

    /// The controller's own state moved. Called for `.choosingSurface` too,
    /// which nothing else could announce: `start` spends the whole of it
    /// suspended in the system picker, with the popover already closed behind
    /// it, so without this the menu bar kept saying what it said before.
    func controllerStateChanged() {
        if case .failed = controller.state, let id = attemptSessionID {
            attemptedSessions.insert(id)
        } else if controller.state.isRecording, let id = attemptSessionID {
            attemptedSessions.remove(id)
        }
        publish()
    }

    /// The running clip's surface started, or stopped, sending pictures.
    func pictureStateChanged(_ hasPicture: Bool) {
        noPictureYet = !hasPicture
        publish()
    }

    /// True when a clip was attempted for this meeting during this run of the
    /// app and nothing was saved. Keyed by the meeting, so it survives the
    /// refile that moves the folder after transcription.
    func attemptedWithoutAClip(sessionID: UUID) -> Bool {
        attemptedSessions.contains(sessionID)
    }

    /// Asks the popover's control to open the one-time reminder. Observable
    /// state rather than a notification: the status menu's item shows the
    /// popover and asks in the same turn, and on the first ever show the row's
    /// subscription may not exist yet — a dropped notification left the owner
    /// looking at the collapsed row the item promised to open.
    func requestConsentReminder() {
        pendingConsentReminder = true
        consentReminderRequests += 1
    }

    /// Takes the pending request, if there is one. The row calls it when it
    /// appears and whenever the counter moves, so neither order can lose it.
    func takeConsentReminderRequest() -> Bool {
        guard pendingConsentReminder else { return false }
        pendingConsentReminder = false
        return true
    }

    static func stopMeetingRecording(reason: RecordingStopReason = .manual) {
        RecordingService.shared.stop(reason: reason)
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
        // A failure belongs to the clip that raised it. Once a *different*
        // meeting is being recorded, a sentence about the last meeting's file
        // has nothing to do with what this control is offering, and it would
        // otherwise sit there — tool tip included — until the next clip start.
        // Deliberately not cleared when a meeting merely stops: that is
        // precisely when a write failure arrives.
        if let live = RecordingService.shared.currentSession?.id, live != attemptSessionID {
            writeFailure = nil
            writeFailureProblem = nil
        }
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
    /// Render seam: `nil` everywhere in the app, where the live centre is the
    /// only source of truth. The offscreen snapshot harness hands in one
    /// affordance at a time so every state can be seen without a capture
    /// backend, a picker or a running meeting.
    private let injectedModel: ScreenRecordingControlModel?

    init(injectedModel: ScreenRecordingControlModel? = nil) {
        self.injectedModel = injectedModel
    }

    private var model: ScreenRecordingControlModel { injectedModel ?? center.model }

    var body: some View {
        if DistributionCapabilities.supportsScreenRecording {
            VStack(alignment: .leading, spacing: 4) {
                control
                if let message = model.message {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(model.isProblem ? HalleUI.warningText : Grafito.muted)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                problemAction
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
                    .foregroundStyle(Grafito.accent).lineLimit(1)
                Text(center.elapsed.formattedDuration).monospacedDigit().foregroundStyle(Grafito.muted)
                    .accessibilityLabel(ScreenRecordingCopy.elapsedAccessibilityLabel(center.elapsed))
                Spacer(minLength: 6)
                Button(ScreenRecordingCopy.stop) { Task { await center.stop() } }
                    .controlSize(.small)
                    .accessibilityLabel(ScreenRecordingCopy.stop)
            }.font(.caption)
        case .consent:
            ScreenRecordingConsentRow(onAccept: { Task { await center.grantConsentAndStart() } })
        case .choosing, .finishing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text(ScreenRecordingCopy.record).foregroundStyle(Grafito.muted).lineLimit(1)
                Spacer(minLength: 6)
            }.font(.caption)
        case .start, .blocked:
            HStack(spacing: 8) {
                recordButton
                qualityMenu
                Spacer(minLength: 6)
                if model.affordance == .start {
                    Text(ScreenRecordingCopy.neverUploaded)
                        .font(.caption2).foregroundStyle(Grafito.muted).lineLimit(1)
                }
            }
        }
    }

    /// A plain `Button`, on purpose. This used to be
    /// `Menu(…, primaryAction:)` with `.menuStyle(.button)`: a split button,
    /// and `docs/design/mac-ux/evidence/before/screen-control-start-light-en.png`
    /// shows that it did render as one — so the owner's report (pressed Record
    /// screen, was asked a quality, recorded nothing) is a press that landed on
    /// its disclosure half, not a style that degraded. A `Button` cannot take
    /// that press at all. Going back to a native split control is an owner
    /// question in `docs/design/mac-ux/notes/slice2-calendar.md`; ADR 0011 D4
    /// is unchanged either way: this records Light every time and nothing is
    /// ever written back.
    private var recordButton: some View {
        Button { Task { await center.start(quality: .default) } } label: {
            Label(ScreenRecordingCopy.record, systemImage: "rectangle.on.rectangle")
                .lineLimit(1)
                .foregroundStyle(model.affordance == .blocked ? Grafito.secondaryMuted : Grafito.text)
        }
        .controlSize(.small)
        .fixedSize()
        .disabled(model.affordance == .blocked)
        .help(ScreenRecordingCopy.qualityChoice(.default))
        // The visible label is two words; VoiceOver gets the whole decision,
        // including which quality pressing it records in.
        .accessibilityLabel(ScreenRecordingCopy.recordAccessibilityLabel)
    }

    /// The other quality, one step further in — a separate control so the
    /// record action never opens a menu, and a *labelled* one: it was a bare
    /// chevron, which read as part of the button beside it. Its label is a
    /// verb ("Record in…"), since each item starts the capture flow. A
    /// standard pull-down button, same size as its neighbour. Rebuilt from
    /// `allCases` on every open and never written back (ADR 0011 D4).
    private var qualityMenu: some View {
        Menu {
            ForEach(ScreenClipQuality.allCases, id: \.self) { quality in
                Button(ScreenRecordingCopy.qualityChoice(quality)) {
                    Task { await center.start(quality: quality) }
                }
            }
        } label: {
            Text(ScreenRecordingCopy.recordIn)
                .foregroundStyle(model.affordance == .blocked ? Grafito.secondaryMuted : Grafito.text)
        }
        .menuStyle(.button)
        .controlSize(.small)
        .fixedSize()
        .disabled(model.affordance == .blocked)
        .help(ScreenRecordingCopy.qualityMenuAccessibilityLabel)
        .accessibilityLabel(ScreenRecordingCopy.qualityMenuAccessibilityLabel)
    }

    /// The one control that turns "nothing was recorded" into something the
    /// owner can act on without leaving the popover. A refusal can only be
    /// undone in System Settings; everything else is a retry.
    @ViewBuilder
    private var problemAction: some View {
        switch model.affordance {
        case .blocked:
            // Nothing. ADR 0011: with no capture running the action is
            // "visible but disabled, with one line of explanation" — which the
            // line above already is. The *Start the meeting recording* link
            // that stood here began an audio capture from inside the screen
            // control, two rows under the popover's own Start recording
            // button, and starting the meeting is not this control's job.
            EmptyView()
        case .consent:
            // The reminder's own row is the only control here, so a failure
            // the owner could retry needs a way to be retried.
            if model.problem == .permissionDenied {
                openSettingsLink
            } else if let problem = model.problem, problem.offersRetry {
                Button(ScreenRecordingCopy.tryAgain) {
                    Task { await center.start(quality: .default) }
                }.buttonStyle(.link).font(.caption2)
            }
        case .start:
            // No *Try again* here: the *Record screen* button directly above
            // is the same action, with a label that says what it does.
            if model.problem == .permissionDenied { openSettingsLink }
        case .choosing, .recording, .finishing:
            EmptyView()
        }
    }

    private var openSettingsLink: some View {
        Button(ScreenRecordingCopy.openSystemSettings) {
            SystemSettingsOpener.openScreenRecordingPrivacy()
        }.buttonStyle(.link).font(.caption2)
    }
}

/// The one-time confirmation, inline. Not a sheet and not an alert: the
/// popover it lives in is transient, and a panel opening over a call the owner
/// is mid-sentence in is exactly the interruption D7 is trying to avoid.
struct ScreenRecordingConsentRow: View {
    let onAccept: () -> Void
    @State private var center = ScreenRecordingCenter.shared
    @State private var expanded: Bool

    /// `expanded` is the collapsed/opened state of the reminder. Only the
    /// snapshot harness passes `true`, so a design review can read the
    /// confirmation without clicking it open; the app always starts collapsed.
    init(expanded: Bool = false, onAccept: @escaping () -> Void) {
        self.onAccept = onAccept
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if expanded {
                Text(ScreenRecordingConsent.title).font(.caption.weight(.semibold))
                Text(ScreenRecordingConsent.body)
                    .font(.caption2).foregroundStyle(Grafito.muted)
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
                    // Not "Record screen". This button opens the one-time
                    // reminder; it has never recorded anything, and a bare
                    // verb here is the same promise the status menu's item
                    // used to make. The ellipsis and the clause say what the
                    // press actually does — and the reminder's own button
                    // then records, so it is still one more press, not two.
                    Button { expanded = true } label: {
                        Label(ScreenRecordingCopy.menuTitle(.needsConsent),
                              systemImage: "rectangle.on.rectangle")
                            .font(.caption).lineLimit(1)
                    }
                    .controlSize(.small)
                    Spacer(minLength: 6)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The status menu's own record item opens the popover when the
        // reminder has never been answered, and says so in its title. Without
        // this it would open on the collapsed row and the owner would be back
        // to pressing a button called "Record screen" that does not record.
        //
        // Read from the centre rather than from a notification: the menu item
        // shows the popover and asks in the same turn, and on the first ever
        // show this view may not be subscribed to anything yet.
        //
        // A row already on screen opens on the change itself — two of these
        // rows can be alive at once, the popover's and the meeting detail's,
        // and a one-shot taken by one would leave the other collapsed. The
        // one-shot is only for a row that was not there yet when the request
        // was made, which is the case the notification used to lose.
        .onAppear { if center.takeConsentReminderRequest() { expanded = true } }
        .onChange(of: center.consentReminderRequests) { expanded = true }
        // The popover keeps one hosting controller for the app's lifetime, so
        // this `@State` would otherwise still be open days later.
        .onReceive(NotificationCenter.default.publisher(for: .hallePopoverWillShow)) { _ in
            expanded = false
        }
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

    /// A clip was tried for this meeting during this run of the app and nothing
    /// was saved. Without this line a meeting somebody tried and failed to
    /// record is byte-identical to one nobody ever touched — which is the
    /// moment the owner's lost meeting was actually discovered.
    private var attemptedWithoutAClip: Bool {
        _ = reloads
        return ScreenRecordingCenter.shared.attemptedWithoutAClip(sessionID: session.id)
    }

    @ViewBuilder
    private var content: some View {
        let items = clips
        // Only when the meeting really has nothing: one good clip and one
        // later dismissed picker used to render the clip **and** the line
        // saying nothing was saved, directly beneath it.
        let attemptedAndEmpty = items.isEmpty && attemptedWithoutAClip
        if !items.isEmpty || attemptedAndEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label(ScreenRecordingCopy.sectionTitle, systemImage: "rectangle.on.rectangle").font(.headline)
                ForEach(items) { clip in row(clip) }
                if attemptedAndEmpty {
                    Text(ScreenRecordingCopy.attemptedWithoutAClip)
                        .font(.caption).foregroundStyle(HalleUI.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isLive, !items.isEmpty {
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
