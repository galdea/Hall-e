import Foundation
import AVFoundation
import Observation
import AppKit

/// Always-visible mic recording, started manually or by the opt-in calendar scheduler.
@MainActor
@Observable
final class RecordingService: NSObject {
    static let shared = RecordingService()

    private(set) var state: RecordingState = .idle {
        didSet {
            NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
            if state.canProcessQueuedTranscriptions {
                Task { await RecordingCoordinator.resumeQueuedJobsWhenIdle() }
            }
        }
    }
    private(set) var currentSession: RecordingSession?
    private(set) var elapsed: TimeInterval = 0
    private(set) var noticeText: String?
    private(set) var silencePromptVisible = false
    private(set) var scheduledEndPromptVisible = false
    private(set) var activePromptID: UUID?
    private(set) var silenceSecondsRemaining: Int?

    private(set) var microphonePowerDB: Float?
    private(set) var outputPowerDB: Float?
    private var selectedOutput: MeetingAudioSource?
    var expectsOutputAudio: Bool { selectedOutput?.includesOutput == true }

    private var outputMonitor: RecordingOutputMonitor?
    private var preparationID: UUID?
    private var recorder: AVAudioRecorder?
    private var systemRecorder: AnyObject?   // SystemAudioRecorder (macOS 14.2+)
    private var timer: Timer?
    private var onFinish: ((RecordingSession) -> Void)?
    private var lifecycleState: RecordingLifecycleState?
    private var micVoiceMonitor: MicrophoneVoiceMonitor?
    private var inputDeviceMonitor = CoreAudioInputDeviceMonitor()
    private var initialInputDeviceID: AudioDeviceID = 0
    private var captureEpoch = Date()
    private var captureUptime: TimeInterval = 0
    private var accumulatedMicDuration: TimeInterval = 0
    private var lastSystemReattachUptime: TimeInterval = -.infinity
    private var lastSystemReattachRoute: RecordingOutputRoute?
    private var systemReattachFailuresOnRoute = 0
    private var lastMicStallReattachUptime: TimeInterval = -.infinity
    private var micStallReattachAttempts = 0
    private var priorSystemWroteFrames = false
    private var priorSystemHeardOutput = false
    private var speechMeter = SpeechActivityMeter()
    private var stallMonitor = RecordingInputStallMonitor()

    private static let micRecorderSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 1,
        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
    ]
    private var callCaptureIdentityVerified = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var terminationCompletion: (() -> Void)?
    private var lifecycleNow: Date { captureEpoch.addingTimeInterval(ProcessInfo.processInfo.systemUptime - captureUptime) }

    /// The meeting's monotonic time origin, for screen clips (ADR 0011 D5).
    /// `captureEpoch`/`captureUptime` are stamped in the same breath as
    /// `micStartedAt`, so this is the audio start measured on a clock that NTP
    /// cannot step. `nil` whenever no capture is running, which is also what
    /// makes a screen clip impossible then (D3).
    var screenClipTimeline: ScreenClipTimeline? {
        guard isRecording, currentSession?.micStartedAt != nil else { return nil }
        return ScreenClipTimeline(audioStartUptime: captureUptime, audioStartWallClock: captureEpoch)
    }

    /// Set the instant `finalize` hands the session to the pipeline. From then
    /// on `currentSession` is a copy nobody will read again — the pipeline
    /// writes its own — so a clip indexed against it would be lost at the
    /// coordinator's next save. Cleared when the next capture starts.
    private var sessionHandedOff = false

    /// Records a screen clip on the live session — once when it starts, with no
    /// duration, and again when it finishes. This has to go through here: while
    /// a capture is running `RecordingService` holds the authoritative session
    /// value and writes it whole, so a clip saved anywhere else would be
    /// overwritten at the next `save()`.
    ///
    /// **Ordering contract (ADR 0011 D8).** The contract is held by the gate in
    /// `audioRecorderDidFinishRecording`, which awaits every clip writer
    /// *before* `finalize(success:)` runs — that is the one place every stop
    /// passes through, including the three `RecordingService` triggers itself
    /// (silence auto-stop, scheduled end, shared-session end) that no caller
    /// could interpose on. `ScreenRecordingController.meetingRecordingWillStop()`
    /// remains the preferred pre-stop hook for the paths that can call it, but
    /// nothing depends on it any more.
    ///
    /// `expectedFolder` is the clip's identity. A clip that is still closing
    /// when its own meeting ends and the *next* one starts would otherwise be
    /// indexed into that next meeting's `session.json`, whose notice would then
    /// claim a file that is in another folder. Pass the folder the clip is
    /// actually being written into and the write is refused instead.
    ///
    /// `false` always means the write did not land, and it is logged as an
    /// error rather than swallowed: the caller must fall back to the file on
    /// disk (`ScreenRecorderClipIndex`) or surface the failure.
    @discardableResult
    func recordScreenClip(_ clip: ScreenClip, in expectedFolder: URL? = nil) -> Bool {
        guard var session = currentSession else { return false }
        if let expectedFolder,
           session.folderURL.standardizedFileURL.path != expectedFolder.standardizedFileURL.path {
            Log.rec.error("screen clip \(clip.fileName, privacy: .public) belongs to another meeting; not indexed on the live session")
            return false
        }
        guard !sessionHandedOff else {
            Log.rec.error("screen clip \(clip.fileName, privacy: .public) arrived after the session went to the pipeline; the ordering gate did not hold")
            return false
        }
        var clips = session.screenClips ?? []
        if let index = clips.firstIndex(where: { $0.fileName == clip.fileName }) {
            clips[index] = clip
        } else {
            clips.append(clip)
        }
        session.screenClips = clips
        session.save()
        currentSession = session
        return true
    }

    /// Takes a clip out of the live session's index — the companion to
    /// `recordScreenClip` for the one case that needs it: a clip that never
    /// received a frame, whose file was discarded. Leaving the entry behind
    /// would make every later notice name a file that is not there.
    /// `false` means there is no live session to edit, or the live session is
    /// not the one the clip belonged to — same identity rule as
    /// `recordScreenClip`, so a discarded clip can never strip an entry out of
    /// the next meeting's index.
    @discardableResult
    func forgetScreenClip(named fileName: String, in expectedFolder: URL? = nil) -> Bool {
        guard var session = currentSession else { return false }
        if let expectedFolder,
           session.folderURL.standardizedFileURL.path != expectedFolder.standardizedFileURL.path {
            Log.rec.error("discarded screen clip \(fileName, privacy: .public) belongs to another meeting; the live session was left alone")
            return false
        }
        guard !sessionHandedOff else { return false }
        let remaining = ScreenRecorderClipIndex.removing(fileName, from: session.screenClips)
        guard remaining != session.screenClips else { return true }
        session.screenClips = remaining
        session.save()
        currentSession = session
        return true
    }
    /// What `start` hands the state machine. Named rather than inlined so the
    /// wiring can be checked without a microphone: passing `nil` here is what
    /// silently took away the scheduled-end question and its *Extend 5 min*
    /// answer, while a separate timer check cut the capture mid-sentence (M7).
    static func lifecycleState(for session: RecordingSession, startedAt: Date) -> RecordingLifecycleState {
        RecordingLifecycleState(startedAt: startedAt, scheduledEndAt: session.scheduledEndAt)
    }

    /// The policy every tick is evaluated against, read from the user's
    /// preferences. Not private: the preference reaching the state machine is
    /// the whole of M7.
    var lifecyclePolicy: RecordingLifecyclePolicy {
        var policy = RecordingLifecyclePolicy()
        // Recording continuity invariant (docs/invariants/RECORDING_CONTINUITY.md):
        // never stop at the scheduled calendar end, ignoring any legacy
        // `stopRecordingAtScheduledEnd = true` UserDefaults value.
        policy.scheduledEndEnabled = false
        policy.silenceEnabled = AppPreferences.silenceDetectionEnabled
        // The sole automatic stop path: 20 s silence -> "¿Sigues en reunión?"
        // -> 20 s without response -> `.stop(.silencePrompt)` (which also closes
        // screen clips cleanly).
        policy.silenceAutoStop = true
        policy.silenceDuration = AppPreferences.recordingSilenceSeconds
        policy.silencePromptTimeout = AppPreferences.recordingConfirmationSeconds
        return policy
    }

    var isRecording: Bool { if case .recording = state { return true }; return false }

    var canProcessQueuedTranscriptions: Bool {
        state.canProcessQueuedTranscriptions
    }

    #if DEBUG
    /// Render seam for the offscreen snapshot harness: shows the UI a meeting
    /// that is being recorded without opening a microphone, a system-audio tap
    /// or a file. Nothing is prepared, nothing is written and `stop()` is never
    /// a valid follow-up — the only legal use is a process that renders views
    /// and exits. Deliberately one-way: moving back to `.idle` would let
    /// `RecordingCoordinator` pick up queued transcription jobs.
    func stageRecordingForRendering(_ session: RecordingSession, elapsed: TimeInterval = 0) {
        currentSession = session
        self.elapsed = elapsed
        state = .recording
    }
    #endif

    override init() {
        super.init()
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isRecording else { return }
                    self.lifecycleState?.resetSilenceObservation()
                    self.micVoiceMonitor?.invalidate()
                    if #available(macOS 14.2, *), let system = self.systemRecorder as? SystemAudioRecorder {
                        system.invalidateVoiceActivity()
                        self.outputMonitor?.recheck(route: SystemAudioRecorder.currentOutputRoute(),
                                                    now: ProcessInfo.processInfo.systemUptime)
                    }
                    // Sleep/wake resets the silence observation only. A
                    // scheduled-end question that is already up stays up: the
                    // state machine is still counting down to its stop.
                    guard !self.scheduledEndPromptVisible else { return }
                    self.clearPrompt()
                    self.noticeText = self.currentSession?.audioCaptureNotice
                }
            })
        }
    }

    /// Microphone TCC status.
    var micAuthorization: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    func requestMicAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Begin recording mic audio for `event`. `onFinish` fires after stop with the
    /// finalized session (e.g. to kick off transcription).
    func start(for event: UnifiedEvent, notePath: String?,
               sourceKind: RecordingSourceKind = .calendarMeeting,
               sharedSessionID: String? = nil,
               audioSource: MeetingAudioSource? = nil,
               onFinish: @escaping (RecordingSession) -> Void) async {
        let owner = AccountAgendaModel.shared.partition
        guard DebugFixtures.bypassSignIn || owner != nil else {
            WorkspaceWindowController.shared.show()
            return
        }
        if case .failed = state { currentSession = nil; state = .idle }
        // Deliberately still silent, and the only two left. This one is the
        // caller's own problem, not the owner's: every click path checks
        // `RecordingQuickStart.Refusal.current()` first and says which of
        // "already recording" or "starting or stopping" applies, with words.
        // An alert here would be the second one for the same click.
        guard case .idle = state else { return }
        MacOutputCheck.shared.cancel()
        let attempt = UUID()
        preparationID = attempt
        state = .preparing
        selectedOutput = audioSource
        microphonePowerDB = nil
        outputPowerDB = nil
        outputMonitor = nil
        accumulatedMicDuration = 0
        lastSystemReattachUptime = -.infinity
        lastSystemReattachRoute = nil
        systemReattachFailuresOnRoute = 0
        lastMicStallReattachUptime = -.infinity
        micStallReattachAttempts = 0
        priorSystemWroteFrames = false
        priorSystemHeardOutput = false
        speechMeter = SpeechActivityMeter()
        self.onFinish = onFinish
        sessionHandedOff = false

        let hasMicAccess = await requestMicAccess()
        // Also deliberately silent: a newer start has taken over this one, and
        // that newer attempt owns the state. Speaking here would report a
        // failure for an attempt that was superseded, on top of whatever the
        // live one goes on to say.
        guard preparationID == attempt else { return }
        guard hasMicAccess else {
            fail("Microphone access denied. Enable it in System Settings → Privacy → Microphone.")
            return
        }

        // The account changed while the microphone prompt was up. The three
        // later checks for the same thing already say so; this one used to
        // drop back to `.idle` in silence, which looks exactly like a Record
        // button that did nothing.
        guard owner == AccountAgendaModel.shared.partition else { fail(Self.startOwnerChanged); return }
        var session = RecordingSession(event: event, notePath: notePath, sourceKind: sourceKind)
        session.captureOwnerPartition = owner
        session.state = .preparing
        do {
            session.sharedSessionID = try await SharedMeetingCoordinator.shared.prepareLocalCapture(
                event: event, requestedSessionID: sharedSessionID)
            guard preparationID == attempt else {
                await SharedMeetingCoordinator.shared.releasePreparedCapture(session.sharedSessionID)
                return
            }
            guard owner == AccountAgendaModel.shared.partition else {
                fail(Self.startOwnerChanged)
                await SharedMeetingCoordinator.shared.releasePreparedCapture(session.sharedSessionID)
                return
            }
            if session.sharedSessionID != nil && !SharedMeetingCoordinator.shared.hasValidRecordingLease {
                throw SharedMeetingError.lostLease
            }
            try FileManager.default.createDirectory(at: session.folderURL, withIntermediateDirectories: true)
            let recorder = try AVAudioRecorder(url: session.micURL, settings: Self.micRecorderSettings)
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            // File and audio-device setup can take time; recheck immediately before capture.
            if session.sharedSessionID != nil && !SharedMeetingCoordinator.shared.hasValidRecordingLease {
                throw SharedMeetingError.lostLease
            }
            guard recorder.record() else {
                fail("Could not start the recorder.")
                await SharedMeetingCoordinator.shared.releasePreparedCapture(session.sharedSessionID)
                return
            }
            self.recorder = recorder
            session.micStartedAt = Date()
            session.state = .preparing
            currentSession = session
            try session.persist()
            captureEpoch = Date()
            captureUptime = ProcessInfo.processInfo.systemUptime
            stallMonitor = RecordingInputStallMonitor()
            // The capture's own scheduled end drives the state machine, which
            // is what raises the "the meeting ended" question and its
            // *Extend 5 min* answer. Whether it acts on it at all is the
            // per-tick `scheduledEndEnabled` policy flag.
            lifecycleState = Self.lifecycleState(for: session, startedAt: captureEpoch)
            let voiceMonitor = MicrophoneVoiceMonitor()
            do { try voiceMonitor.start(); micVoiceMonitor = voiceMonitor }
            catch { voiceMonitor.stop(); micVoiceMonitor = nil }
            initialInputDeviceID = CoreAudioInputDeviceMonitor.currentDefaultInputDevice()
            inputDeviceMonitor.start { [weak self] newDevice in
                self?.handleDefaultInputDeviceChanged(to: newDevice)
            }
            activePromptID = nil
            silenceSecondsRemaining = nil
            noticeText = nil
            silencePromptVisible = false
            scheduledEndPromptVisible = false
            if let audioSource, audioSource.includesOutput {
                do {
                    try beginOutputCapture(audioSource, session: session)
                    // A constructed tap is not evidence of a working writer.
                    // Stay in Preparing until the first successful callback.
                    if #available(macOS 14.2, *), let output = systemRecorder as? SystemAudioRecorder {
                        let deadline = ProcessInfo.processInfo.systemUptime + 4
                        while !output.captureHealth.wroteFrames && !output.captureHealth.writeFailed
                            && ProcessInfo.processInfo.systemUptime < deadline {
                            try await Task.sleep(nanoseconds: 50_000_000)
                            guard preparationID == attempt, currentSession?.id == session.id else { return }
                            guard owner == AccountAgendaModel.shared.partition else {
                                fail(Self.startOwnerChanged)
                                return
                            }
                            if session.sharedSessionID != nil && !SharedMeetingCoordinator.shared.hasValidRecordingLease {
                                throw SharedMeetingError.lostLease
                            }
                        }
                        guard output.captureHealth.wroteFrames && !output.captureHealth.writeFailed else {
                            throw SystemAudioRecorder.CaptureError.badFormat
                        }
                        markOutputStart(output.captureHealth.firstFrameUptime)
                    }
                } catch {
                    guard preparationID == attempt else { return }
                    if let leaseError = error as? SharedMeetingError, case .lostLease = leaseError {
                        fail(error.localizedDescription)
                        return
                    }
                    Log.rec.error("requested meeting audio could not start: \(error.localizedDescription, privacy: .public)")
                    fail(RecordingService.outputStartError)
                    return
                }
                guard owner == AccountAgendaModel.shared.partition else {
                    fail(Self.startOwnerChanged)
                    return
                }
            }
            if session.sharedSessionID != nil && !SharedMeetingCoordinator.shared.hasValidRecordingLease {
                throw SharedMeetingError.lostLease
            }
            guard var active = currentSession, preparationID == attempt else { return }
            active.state = .recording
            try active.persist()
            currentSession = active
            preparationID = nil
            state = .recording
            SharedMeetingCoordinator.shared.captureStarted(active)
            callCaptureIdentityVerified = audioSource != nil || (sourceKind == .manual && sharedSessionID == nil)
            if audioSource == nil && sourceKind == .calendarMeeting {
                if event.meetingURL != nil, let identity = CallDetectionCoordinator.shared.browserIdentity(for: event) {
                    confirmBrowserCall(identity: identity)
                } else {
                    setMicOnlyNotice(RecordingNoticeCopy.meetingAudioUnverified)
                }
            }
            startTimer()
            Log.rec.info("recording started for \(event.title, privacy: .private)")
        } catch {
            guard preparationID == attempt else { return }
            fail(error.localizedDescription)
            await SharedMeetingCoordinator.shared.releasePreparedCapture(session.sharedSessionID)
        }
    }

    private static var startOwnerChanged: String {
        PublicUICopy.text("The Imba-Context account changed while starting the recording.",
                          "La cuenta de Imba-Context cambió al iniciar la grabación.")
    }

    /// Start the selected sources together. An explicit choice of app or Mac
    /// output must never quietly start a microphone-only meeting.
    @discardableResult
    func startCall(for event: UnifiedEvent, notePath: String?,
                   sourceKind: RecordingSourceKind,
                   targetBundleID: String? = nil,
                   audioSource: MeetingAudioSource? = nil,
                   onFinish: @escaping (RecordingSession) -> Void) async -> UUID? {
        switch state { case .idle, .failed: break; default: return nil }
        // Older call detectors authorized only their selected app. They never
        // fall back to whole-computer capture when a process disappears.
        let source = audioSource ?? (targetBundleID ?? Self.targetBundleID(for: sourceKind)).map { .application($0) }
        let availableSource = DistributionCapabilities.supportsSystemAudioCapture ? source : audioSource
        await start(for: event, notePath: notePath, sourceKind: sourceKind, audioSource: availableSource, onFinish: onFinish)
        return isRecording ? currentSession?.id : nil
    }

    var canRetryMeetingAudio: Bool {
        guard isRecording, DistributionCapabilities.supportsSystemAudioCapture, systemRecorder == nil,
              let session = currentSession, selectedOutput?.includesOutput == true else { return false }
        // A retry may create the first system track; it can never truncate an
        // already captured portion of the call.
        return session.systemAudioFileName == nil
    }

    func retryMeetingAudio() {
        guard canRetryMeetingAudio, let session = currentSession, let source = selectedOutput else { return }
        startVerifiedAppOutput(source, session: session)
    }

    private func startVerifiedAppOutput(_ source: MeetingAudioSource, session: RecordingSession) {
        do {
            try beginOutputCapture(source, session: session)
            callCaptureIdentityVerified = true
            noticeText = nil
        } catch {
            callCaptureIdentityVerified = false
            setMicOnlyNotice(RecordingNoticeCopy.meetingAudioUnavailable)
            Log.rec.error("verified app audio unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func beginOutputCapture(_ source: MeetingAudioSource, session: RecordingSession) throws {
        guard DistributionCapabilities.supportsSystemAudioCapture else {
            throw CocoaError(.featureUnsupported)
        }
        selectedOutput = source
        if case .application(let bundleID) = source { currentSession?.capturedAppBundleID = bundleID }
        guard #available(macOS 14.2, *) else { throw CocoaError(.featureUnsupported) }
        guard session.systemAudioFileName == nil else { throw CocoaError(.fileWriteFileExists) }
        // A failed initialization can leave a partial container. Keep it on
        // disk and allocate a fresh name rather than opening it for write.
        let url = FileManager.default.fileExists(atPath: session.systemAudioURL.path)
            ? session.folderURL.appendingPathComponent("system-\(UUID().uuidString).m4a") : session.systemAudioURL
        let route = SystemAudioRecorder.currentOutputRoute()
        let rec = SystemAudioRecorder()
        try rec.start(source: source, to: url)
        systemRecorder = rec
        currentSession?.systemAudioFileName = url.lastPathComponent
        currentSession?.systemAudioStartedAt = nil
        currentSession?.audioCaptureNotice = nil
        currentSession?.save()
        outputMonitor = RecordingOutputMonitor(route: route,
                                               now: ProcessInfo.processInfo.systemUptime)
    }

    private func markOutputStart(_ uptime: TimeInterval?) {
        guard let uptime, var session = currentSession, session.systemAudioStartedAt == nil else { return }
        // Permission dialogs and HAL setup can take seconds. Align playback
        // to the first written sample, not the beginning of the permission UI.
        session.systemAudioStartedAt = captureEpoch.addingTimeInterval(uptime - captureUptime)
        session.save()
        currentSession = session
    }

    static var outputStartError: String {
        PublicUICopy.text(
            "Meeting recording could not start with the selected audio. Join the call, check System Settings → Privacy & Security → Screen & System Audio Recording and available disk space, then start again.",
            "No se pudo iniciar la grabación con el audio elegido. Entra a la llamada, revisa Ajustes del Sistema → Privacidad y seguridad → Grabación de pantalla y audio del sistema y el espacio libre, y vuelve a iniciar.")
    }

    private static var missingOutput: String {
        PublicUICopy.text("Imba-Context lost the Mac audio stream. Audio already saved is kept. Check your audio device and disk space, then stop and start a new recording.",
                          "Imba-Context dejó de recibir o guardar el audio del Mac. Se conserva lo grabado. Revisa el dispositivo y el espacio libre, detén la grabación y vuelve a iniciarla.")
    }

    private static var unconfirmedOutput: String {
        PublicUICopy.text("No sound has been detected from the selected output. Play meeting audio and check the Mac audio meter and recording permission.",
                          "Aún no se detecta sonido en la salida elegida. Reproduce audio de la reunión y revisa el indicador del Mac y el permiso de grabación.")
    }

    private static var silentOutputAtEnd: String {
        PublicUICopy.text("No audible Mac output was detected in this recording. The microphone audio was kept.",
                          "No se detectó sonido de salida del Mac en esta grabación. Se conservó la pista del micrófono.")
    }

    /// Compatibility entry point used by the existing WhatsApp menu action.
    func startCall(for event: UnifiedEvent, notePath: String?, onFinish: @escaping (RecordingSession) -> Void) async {
        await startCall(for: event, notePath: notePath, sourceKind: .whatsAppCall, onFinish: onFinish)
    }

    /// An ad hoc meeting is named while its recording runs, so the live session
    /// — which is re-saved at stop and would otherwise overwrite the new title
    /// with the placeholder — has to learn the name too.
    func renameCurrentSession(dedupKey: String, to title: String) {
        guard var session = currentSession, session.eventDedupKey == dedupKey else { return }
        session = AdHocMeeting.renamed(session: session, to: title)
        session.save()
        currentSession = session
    }

    /// Links the meeting note to a capture that is already running. The note is
    /// found or created behind the microphone rather than in front of it
    /// (M10), so the session learns its path a moment after Record.
    ///
    /// Only while the capture is still running, as `attachCall` has it: once it
    /// stops, the pipeline owns the session — it reloads it from the store,
    /// saves playback and job state and moves the folder — and writing this
    /// in-memory copy back over that would undo the work and could leave a
    /// second folder behind. A capture that finished before its note was found
    /// gets one from the finish pipeline instead.
    func attachNote(sessionID: UUID, notePath: String) {
        guard isRecording, var session = currentSession, session.id == sessionID,
              session.notePath == nil else { return }
        session.notePath = notePath
        session.save()
        currentSession = session
    }

    func attachCall(sessionID: UUID, identityKey: String, localCaptureEventID: String?) {
        guard var session = currentSession, session.id == sessionID, isRecording else { return }
        session.callIdentityKey = identityKey
        session.localCaptureEventID = localCaptureEventID
        session.save()
        currentSession = session
    }

    @discardableResult
    func confirmBrowserCall(identity: CallIdentity) -> Bool {
        guard isRecording, let session = currentSession, session.sourceKind == .calendarMeeting,
              let link = session.eventSnapshot?.meetingURL, let url = URL(string: link),
              CallIdentity.make(url: url) == identity else { return false }
        // A browser identity can annotate a manual global or mic-only
        // selection, but cannot change the audio scope the person chose.
        if selectedOutput == nil { startVerifiedAppOutput(.application("com.google.Chrome"), session: session) }
        if systemRecorder != nil {
            attachCall(sessionID: session.id, identityKey: identity.key, localCaptureEventID: nil)
        }
        return true
    }

    func stop() {
        stop(reason: .manual)
    }

    func stop(reason: RecordingStopReason) {
        if state == .preparing {
            fail(PublicUICopy.text("Recording was canceled while starting. Any audio already saved stays on this Mac.",
                                   "Se canceló el inicio de la grabación. Se conserva en este Mac el audio que se haya guardado."))
            return
        }
        guard isRecording else { return }
        // Before anything suspends: from this instant the session belongs to
        // the pipeline, and a name typed into the ad hoc panel is queued rather
        // than written underneath it (ADR 0009 §9).
        if let key = currentSession?.eventDedupKey,
           AdHocMeetingRenameService.localEventID(forDedupKey: key) != nil {
            AdHocMeetingRenameService.beginHandoff(dedupKey: key)
        }
        currentSession?.stopReason = reason
        currentSession?.save()
        state = .stopping
        clearPrompt()
        timer?.invalidate(); timer = nil
        let stoppingSessionID = currentSession?.id
        ScreenRecorderCenter.afterClosingClips(in: ScreenRecorderCenter.current) { [weak self] in
            guard let self, self.state == .stopping, self.currentSession?.id == stoppingSessionID else { return }
            self.inputDeviceMonitor.stop()
            self.micVoiceMonitor?.stop(); self.micVoiceMonitor = nil
            self.stopSystemRecorder()
            if let activeRecorder = self.recorder {
                activeRecorder.stop()
            } else {
                self.finalize(success: true)
            }
        }
    }

    func extendScheduledEnd(by interval: TimeInterval = 5 * 60) {
        guard isRecording else { return }
        lifecycleState?.extend(by: interval, now: lifecycleNow)
        currentSession?.scheduledEndAt = lifecycleState?.scheduledEndAt
        currentSession?.save()
        clearPrompt()
        noticeText = RecordingNoticeCopy.recordingExtended
    }

    func keepRecordingAfterSilence() {
        guard isRecording else { return }
        lifecycleState?.keepAfterSilence()
        clearPrompt()
        noticeText = nil
    }

    private func clearPrompt() {
        activePromptID = nil
        silenceSecondsRemaining = nil
        silencePromptVisible = false
        scheduledEndPromptVisible = false
        NotificationScheduler.shared.clearRecordingPrompts()
    }

    /// Set while the app is quitting, so a capture that stops for that reason
    /// does not try to put a question in front of a departing user.
    private(set) var isTerminating = false

    /// App termination waits for the recorder's file-finalization callback.
    func finishBeforeTermination(_ completion: @escaping () -> Void) {
        isTerminating = true
        guard isRecording || state == .preparing || state == .stopping else { completion(); return }
        terminationCompletion = completion
        if state != .stopping { stop(reason: .manual) }
    }

    /// Lets a capture that has already finished be discarded right at Stop,
    /// before anything processes it (ADR 0009 §9, *Mistaken Record*). The
    /// deletion service refuses to touch `currentSession`, which lingers for
    /// half a second after the recorder finalizes; this releases it, and only
    /// it — a running or stopping recorder is never released.
    @discardableResult
    func releaseFinishedSession(id: UUID) -> Bool {
        guard !isRecording, state != .stopping,
              let session = currentSession, session.id == id, session.isFinished else { return false }
        currentSession = nil
        state = .idle
        return true
    }

    private func stopSystemRecorder() {
        if #available(macOS 14.2, *), let output = systemRecorder as? SystemAudioRecorder {
            output.stop()
            let health = output.captureHealth
            markOutputStart(health.firstFrameUptime)
            let anyWroteFrames = priorSystemWroteFrames || health.wroteFrames
            let anyHeardOutput = priorSystemHeardOutput || health.heardOutput
            if (health.writeFailed && !priorSystemWroteFrames) || !anyWroteFrames {
                setMicOnlyNotice(Self.missingOutput)
            } else if currentSession?.audioCaptureNotice == nil {
                if !anyHeardOutput {
                    setMicOnlyNotice(Self.silentOutputAtEnd)
                } else if outputMonitor?.confirmed(on: SystemAudioRecorder.currentOutputRoute(), lastAudibleFrame: health.lastAudibleFrameUptime) == false {
                    setMicOnlyNotice(PublicUICopy.text("Imba-Context could not confirm Mac audio after the output changed or was interrupted. Earlier audio was kept.",
                                                     "Imba-Context no pudo confirmar el audio del Mac después de un cambio o corte en la salida. Se conservó el audio anterior."))
                }
            }
        }
        systemRecorder = nil
    }

    @available(macOS 14.2, *)
    @discardableResult
    private func attemptSystemAudioReattach(route: RecordingOutputRoute?, now: TimeInterval, reason: String) -> Bool {
        guard isRecording,
              DistributionCapabilities.supportsSystemAudioCapture,
              let source = selectedOutput, source.includesOutput,
              var session = currentSession,
              session.systemAudioFileName != nil else { return false }

        let isNewRoute = route != lastSystemReattachRoute
        if isNewRoute {
            systemReattachFailuresOnRoute = 0
        } else {
            guard now - lastSystemReattachUptime >= 3.0,
                  systemReattachFailuresOnRoute < 5 else { return false }
        }

        lastSystemReattachUptime = now
        lastSystemReattachRoute = route

        if let existing = systemRecorder as? SystemAudioRecorder {
            existing.stop()
            let health = existing.captureHealth
            markOutputStart(health.firstFrameUptime)
            if health.wroteFrames { priorSystemWroteFrames = true }
            if health.heardOutput { priorSystemHeardOutput = true }
            systemRecorder = nil
        }

        let segmentName = session.nextSystemAudioSegmentFileName()
        let url = session.folderURL.appendingPathComponent(segmentName)
        let fresh = SystemAudioRecorder()
        do {
            try fresh.start(source: source, to: url)
            systemRecorder = fresh
            systemReattachFailuresOnRoute = 0
            var segments = session.additionalSystemAudioSegments ?? []
            segments.append(AudioTrackSegment(fileName: segmentName, startedAt: Date()))
            session.additionalSystemAudioSegments = segments
            session.save()
            currentSession = session
            outputMonitor?.didReattach(route: route ?? SystemAudioRecorder.currentOutputRoute(), now: now)
            lifecycleState?.resetSilenceObservation()
            if silencePromptVisible && !scheduledEndPromptVisible { clearPrompt() }
            Log.rec.info("re-attached system audio tap to \(segmentName, privacy: .public) after \(reason, privacy: .public)")
            return true
        } catch {
            systemReattachFailuresOnRoute += 1
            Log.rec.error("system audio re-attach failed (\(reason, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    @discardableResult
    private func reattachMicrophone(reason: String) -> Bool {
        guard isRecording, var session = currentSession else { return false }
        let segmentName = session.nextMicSegmentFileName()
        let segmentURL = session.folderURL.appendingPathComponent(segmentName)

        if let oldRecorder = recorder {
            oldRecorder.delegate = nil
            accumulatedMicDuration += max(0, oldRecorder.currentTime)
            recorder = nil
            oldRecorder.stop()
        }
        micVoiceMonitor?.stop()
        micVoiceMonitor = nil

        do {
            let nextRecorder = try AVAudioRecorder(url: segmentURL, settings: Self.micRecorderSettings)
            nextRecorder.delegate = self
            nextRecorder.isMeteringEnabled = true
            guard nextRecorder.record() else {
                Log.rec.error("microphone re-attach could not start recorder (\(reason, privacy: .public))")
                return false
            }
            recorder = nextRecorder
            stallMonitor = RecordingInputStallMonitor()
            var segments = session.additionalMicSegments ?? []
            segments.append(AudioTrackSegment(fileName: segmentName, startedAt: Date()))
            session.additionalMicSegments = segments
            session.save()
            currentSession = session

            let voiceMonitor = MicrophoneVoiceMonitor()
            do { try voiceMonitor.start(); micVoiceMonitor = voiceMonitor }
            catch { voiceMonitor.stop(); micVoiceMonitor = nil }

            Log.rec.info("re-attached microphone to \(segmentName, privacy: .public) after \(reason, privacy: .public)")
            return true
        } catch {
            Log.rec.error("microphone re-attach failed (\(reason, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Internals

    private func startTimer() {
        elapsed = 0
        speechMeter = SpeechActivityMeter()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording else { return }
                if self.currentSession?.sharedSessionID != nil && !SharedMeetingCoordinator.shared.hasValidRecordingLease {
                    self.stop(reason: .sharedSessionEnded)
                    return
                }
                let uptimeNow = ProcessInfo.processInfo.systemUptime
                if self.recorder == nil,
                   CoreAudioInputDeviceMonitor.currentDefaultInputDevice() != AudioDeviceID(kAudioObjectUnknown),
                   uptimeNow - self.lastMicStallReattachUptime >= 3.0 {
                    self.lastMicStallReattachUptime = uptimeNow
                    _ = self.reattachMicrophone(reason: "retry-after-input-change")
                }
                let r = self.recorder
                self.elapsed = self.accumulatedMicDuration + (r?.currentTime ?? 0)
                r?.updateMeters()
                let micPower: Float = r?.averagePower(forChannel: 0) ?? .nan
                let micClassified = self.micVoiceMonitor?.hasVoice
                var voice = RecordingAudioActivity.voice(classified: micClassified,
                                                         powerDB: micPower)
                var strongAudio = (r?.peakPower(forChannel: 0) ?? -160) > -35
                var outputNotice: String?
                self.outputPowerDB = nil
                if #available(macOS 14.2, *), let system = self.systemRecorder as? SystemAudioRecorder {
                    let level = system.currentPowerDB()
                    let health = system.captureHealth
                    self.markOutputStart(health.firstFrameUptime)
                    let currentRoute = SystemAudioRecorder.currentOutputRoute()
                    let observation = self.outputMonitor?.observe(route: currentRoute,
                        now: uptimeNow, framesAreFresh: level.isFinite,
                        lastAudibleFrame: health.lastAudibleFrameUptime, writeFailed: health.writeFailed)
                    if observation?.resetSilence == true {
                        self.lifecycleState?.resetSilenceObservation()
                        system.invalidateVoiceActivity()
                        if self.silencePromptVisible && !self.scheduledEndPromptVisible { self.clearPrompt() }
                    }
                    var reattachedThisTick = false
                    if observation?.needsReattach == true {
                        let reason = observation?.routeChanged == true ? "route-change"
                            : (health.writeFailed ? "write-failed" : "stalled")
                        reattachedThisTick = self.attemptSystemAudioReattach(route: currentRoute, now: uptimeNow, reason: reason)
                    }
                    self.outputPowerDB = !reattachedThisTick && level.isFinite && !health.writeFailed ? level : nil
                    if !reattachedThisTick {
                        switch observation?.warning {
                        case .stalled: outputNotice = Self.missingOutput
                        case .quiet: outputNotice = Self.unconfirmedOutput
                        case nil: break
                        }
                        if observation?.notify == true, let notice = outputNotice, let session = self.currentSession {
                            if observation?.warning == .stalled { self.setMicOnlyNotice(Self.missingOutput) }
                            NotificationScheduler.shared.postRecordingAudioFault(sessionID: session.id, message: notice)
                        }
                    }
                    if observation?.recovered == true {
                        self.setMicOnlyNotice(PublicUICopy.text("Mac audio resumed. Part of the meeting audio may be missing during the interruption.",
                                                             "Se reanudó el audio del Mac. Puede faltar parte de la reunión durante la interrupción."))
                    }
                    let systemClassified = reattachedThisTick ? nil : system.currentVoiceActivity()
                    let remote = RecordingAudioActivity.voice(classified: systemClassified,
                                                               powerDB: self.outputPowerDB ?? .nan)
                    voice = RecordingAudioActivity.combined(microphone: voice, system: remote)
                    strongAudio = strongAudio || (!reattachedThisTick && level > -35)
                    // Count speech before silence-auto-stop guards clear `voice`.
                    // Classifier-first: a loud ring/beep above -45 dB is not speech
                    // when SoundAnalysis says so (EmptyRecordingGuard double lock).
                    self.speechMeter.observe(micClassified: micClassified, micPowerDB: micPower,
                                             systemClassified: systemClassified,
                                             systemPowerDB: self.outputPowerDB)
                    // A silent or stalled computer track may mean denied audio
                    // access. Never stop a meeting on its quiet microphone alone.
                    if reattachedThisTick || observation?.confirmsOutput != true { voice = nil }
                } else if #available(macOS 14.2, *),
                          self.selectedOutput?.includesOutput == true,
                          self.currentSession?.systemAudioFileName != nil,
                          self.outputMonitor != nil {
                    let currentRoute = SystemAudioRecorder.currentOutputRoute()
                    let observation = self.outputMonitor?.observe(route: currentRoute,
                        now: uptimeNow, framesAreFresh: false,
                        lastAudibleFrame: nil, writeFailed: false)
                    let reattached = observation?.needsReattach == true
                        ? self.attemptSystemAudioReattach(route: currentRoute, now: uptimeNow, reason: "retry-after-disconnect")
                        : false
                    if !reattached, observation?.warning == .stalled {
                        outputNotice = Self.missingOutput
                    }
                    self.speechMeter.observe(micClassified: micClassified, micPowerDB: micPower)
                    voice = nil
                } else {
                    self.speechMeter.observe(micClassified: micClassified, micPowerDB: micPower)
                }
                // Classification uses a multi-second window. New audible input
                // cancels an imminent stop while that window catches up, so a
                // person speaking at the deadline is not cut off.
                if self.silencePromptVisible && strongAudio { voice = true }
                if let r {
                    self.stallMonitor.observe(recorderTime: r.currentTime)
                    self.microphonePowerDB = self.stallMonitor.isAdvancing && r.isRecording ? r.averagePower(forChannel: 0) : nil
                } else {
                    self.microphonePowerDB = nil
                }
                if r == nil || !self.stallMonitor.isAdvancing { voice = nil }
                if !self.callCaptureIdentityVerified { voice = nil }
                if self.stallMonitor.isStalled {
                    let canAttemptMicReattach = CoreAudioInputDeviceMonitor.currentDefaultInputDevice() != AudioDeviceID(kAudioObjectUnknown)
                        && uptimeNow - self.lastMicStallReattachUptime >= 5.0
                        && self.micStallReattachAttempts < 3
                    if canAttemptMicReattach {
                        self.lastMicStallReattachUptime = uptimeNow
                        self.micStallReattachAttempts += 1
                        if !self.reattachMicrophone(reason: "input-stall") {
                            self.noteInputStall()
                        }
                    } else {
                        self.noteInputStall()
                    }
                }
                // The scheduled end lives in the state machine — including the
                // opt-in stop — so there is one code path and the question is
                // always asked before the capture is cut.
                let power: Float = voice.map { $0 ? -20 : -80 } ?? .nan
                let actions = self.lifecycleState?.observe(now: self.lifecycleNow, audioPowerDB: power,
                                                           sourceActive: nil,
                                                           policy: self.lifecyclePolicy) ?? []
                self.handle(actions)
                guard self.isRecording else { return }
                if self.scheduledEndPromptVisible {
                    // The question owns the banner until it is answered.
                    self.noticeText = Self.scheduledEndNotice
                } else if let outputNotice {
                    self.noticeText = outputNotice
                } else if self.stallMonitor.isStalled {
                    self.noticeText = Self.inputStallNotice
                } else if !self.silencePromptVisible && AppPreferences.silenceDetectionEnabled && self.elapsed > 5 {
                    self.noticeText = voice == nil
                        ? (self.currentSession?.audioCaptureNotice ?? RecordingNoticeCopy.voiceDetectionUnavailable)
                        : self.currentSession?.audioCaptureNotice
                }
                if outputNotice == nil && self.noticeText == Self.unconfirmedOutput {
                    self.noticeText = self.currentSession?.audioCaptureNotice
                }
                if self.silencePromptVisible {
                    if self.lifecyclePolicy.silenceAutoStop, let prompted = self.lifecycleState?.silencePromptedAt {
                        let remaining = max(0, Int(ceil(self.lifecyclePolicy.silencePromptTimeout - self.lifecycleNow.timeIntervalSince(prompted))))
                        self.silenceSecondsRemaining = remaining
                        self.noticeText = RecordingNoticeCopy.silenceCountdown(seconds: remaining)
                    } else {
                        self.silenceSecondsRemaining = nil
                        self.noticeText = RecordingNoticeCopy.silenceKeepGoing
                    }
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func finalize(success recorderSucceeded: Bool) {
        timer?.invalidate(); timer = nil
        inputDeviceMonitor.stop()
        stopSystemRecorder()
        micVoiceMonitor?.stop(); micVoiceMonitor = nil
        guard var session = currentSession else { state = .idle; return }
        let (hasMicrophone, hasOutput) = session.checkClosedAudioTracks()
        // A partial file remains playable, but microphone failure must not start
        // the ordinary completion/transcription pipeline with the other side alone.
        let success = recorderSucceeded && hasMicrophone
        var failure = PublicUICopy.text("The recorder stopped unexpectedly.", "La grabadora se detuvo de forma inesperada.")
        if !hasMicrophone && !hasOutput {
            failure = PublicUICopy.text("Neither track contains playable audio. Check recording permissions, the input device and free disk space.",
                                        "Ninguna pista contiene audio reproducible. Revisa los permisos de grabación, el micrófono y el espacio libre.")
            session.audioCaptureNotice = failure
        } else if !hasMicrophone {
            failure = PublicUICopy.text("The microphone track could not be read. Play the saved Mac audio below.",
                                        "No se pudo leer la pista del micrófono. Puedes reproducir el audio del Mac que se guardó.")
        } else if session.systemAudioFileName != nil && !hasOutput {
            session.audioCaptureNotice = Self.missingOutput
        }
        let endedAt = Date()
        session.endedAt = endedAt
        let wallDuration = max(0, endedAt.timeIntervalSince(session.micStartedAt ?? session.startedAt))
        session.recordingDurationSeconds = max(elapsed, wallDuration)
        session.detectedSpeechSeconds = speechMeter.detectedSpeechSeconds
        speechMeter = SpeechActivityMeter()
        if session.stopReason == nil { session.stopReason = success ? .recorderFinished : .recorderFailed }
        session.state = success ? .completed : .failed(failure)
        session.save()
        currentSession = session
        state = success ? .completed : .failed(failure)
        recorder = nil
        lifecycleState = nil
        noticeText = nil
        silencePromptVisible = false
        scheduledEndPromptVisible = false
        clearPrompt()
        if success, let handler = onFinish {
            // From here the pipeline owns the session and writes its own copy
            // of `session.json`. A screen clip indexed after this point would
            // be overwritten, so `recordScreenClip` refuses it loudly and the
            // caller falls back to editing the file in the clip's own folder.
            sessionHandedOff = true
            handler(session)
        } else {
            // Nothing will process this capture, so nothing will release the
            // Stop mark: a later rename must not be queued behind a pipeline
            // that is never going to run.
            AdHocMeetingRenameService.endHandoff(dedupKey: session.eventDedupKey)
        }
        onFinish = nil
        if session.sharedSessionID != nil {
            Task { await SharedMeetingCoordinator.shared.captureFinished(session) }
        }
        let completedSessionID = session.id
        let completion = terminationCompletion
        terminationCompletion = nil
        completion?()
        // Return to idle so the next recording can start.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard self.currentSession?.id == completedSessionID else { return }
            switch self.state {
            case .completed, .failed:
                self.currentSession = nil
                self.state = .idle
            default: break
            }
        }
    }

    private func fail(_ message: String) {
        preparationID = nil
        // A clip belongs to a meeting's audio (ADR 0011 D3), so a capture that
        // failed ends the clip too. This one does not block: the failure path
        // is synchronous and the clip is finalized behind it rather than
        // holding up the message the user is waiting for.
        ScreenRecorderCenter.stopWithoutWaiting()
        if let key = currentSession?.eventDedupKey { AdHocMeetingRenameService.endHandoff(dedupKey: key) }
        inputDeviceMonitor.stop()
        micVoiceMonitor?.stop(); micVoiceMonitor = nil
        clearPrompt()
        stopSystemRecorder()
        let abandoned = recorder
        recorder = nil
        abandoned?.delegate = nil
        abandoned?.stop()
        timer?.invalidate(); timer = nil
        if var session = currentSession {
            _ = session.checkClosedAudioTracks()
            session.endedAt = Date()
            session.stopReason = .recorderFailed
            session.state = .failed(message)
            session.save()
            currentSession = session
        }
        lifecycleState = nil
        speechMeter = SpeechActivityMeter()
        onFinish = nil
        noticeText = nil
        silencePromptVisible = false
        scheduledEndPromptVisible = false
        state = .failed(message)
        if let session = currentSession, session.sharedSessionID != nil {
            Task { await SharedMeetingCoordinator.shared.captureFinished(session) }
        }
        let failedSessionID = currentSession?.id
        let completion = terminationCompletion
        terminationCompletion = nil
        // ADR 0011 D8, the one path `finalize`'s gate does not cover: an audio
        // failure while the app is quitting would otherwise reply to
        // `applicationShouldTerminate` with a clip's file still being closed.
        // The user-facing failure above is already set, so only the quit reply
        // waits — and it is a wait, never a cancel.
        if let completion {
            ScreenRecorderCenter.afterClosingClips(in: ScreenRecorderCenter.current, completion)
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard self.currentSession?.id == failedSessionID else { return }
            if case .failed = self.state { self.state = .idle; self.currentSession = nil }
        }
    }

    private func handle(_ actions: [RecordingLifecycleAction]) {
        for action in RecordingPromptArbiter.resolve(actions, scheduledEndVisible: scheduledEndPromptVisible) {
            switch action {
            case .promptForSilence:
                guard let session = currentSession else { continue }
                let promptID = UUID()
                activePromptID = promptID
                silencePromptVisible = true
                noticeText = RecordingNoticeCopy.silenceStopPrompt
                NotificationScheduler.shared.postRecordingPrompt(.silence, sessionID: session.id, promptID: promptID)
            case .cancelSilencePrompt:
                guard RecordingPromptArbiter.silenceCancelClearsBanner(scheduledEndVisible: scheduledEndPromptVisible) else {
                    silencePromptVisible = false
                    silenceSecondsRemaining = nil
                    continue
                }
                clearPrompt()
                noticeText = currentSession?.audioCaptureNotice
            case .promptForScheduledEnd:
                // Recording continuity invariant: calendar end never prompts or stops capture.
                continue
            case .stop(.scheduledEnd), .stop(.sourceEnded):
                // Recording continuity invariant: never auto-stop on calendar end or tab/call close.
                continue
            case .stop(let reason):
                stop(reason: reason)
            }
        }
    }

    /// The scheduled meeting is over and the user opted into stopping there.
    nonisolated static var scheduledEndNotice: String { RecordingNoticeCopy.scheduledEndReached }

    /// Honest about what a frozen recorder clock means while it is happening:
    /// this part of the meeting is not being captured. It never claims
    /// "recording continues".
    nonisolated static var inputStallNotice: String {
        PublicUICopy.text("Imba-Context is no longer receiving audio from the microphone, so this part of the meeting is not being recorded. Check the microphone, or stop and start a new recording.",
                          "Imba-Context ya no recibe audio del micrófono, así que esta parte de la reunión no se está grabando. Revisa el micrófono, o detén e inicia una grabación nueva.")
    }

    /// What the finished recording says about the same stall, in the past
    /// tense: it outlives the capture, so it must not tell the user to go and
    /// check a microphone for a meeting that is already over.
    nonisolated static var inputStallRecordNotice: String {
        PublicUICopy.text("The microphone stopped sending audio during this recording, so part of the meeting is missing from the audio.",
                          "El micrófono dejó de enviar audio durante esta grabación, así que falta una parte de la reunión en el audio.")
    }

    /// CoreAudio notified us that the system's default input device changed
    /// while a recording is running (for example, Bluetooth headphones
    /// disconnected or a USB mic was unplugged). Reset silence observation so
    /// the transition is never mistaken for silence, re-arm the voice monitor,
    /// and warn if no default input device remains.
    func handleDefaultInputDeviceChanged(to newDevice: AudioDeviceID) {
        guard isRecording else { return }
        guard newDevice != initialInputDeviceID else { return }
        initialInputDeviceID = newDevice
        lifecycleState?.resetSilenceObservation()
        micVoiceMonitor?.invalidate()
        if silencePromptVisible && !scheduledEndPromptVisible {
            clearPrompt()
        }
        if newDevice == AudioDeviceID(kAudioObjectUnknown) {
            noticeText = Self.inputStallNotice
            noteInputStall()
            if let session = currentSession {
                NotificationScheduler.shared.postRecordingAudioFault(sessionID: session.id, message: Self.inputStallNotice)
            }
            Log.rec.error("default microphone input disappeared mid-recording")
        } else {
            micStallReattachAttempts = 0
            let reattached = reattachMicrophone(reason: "default-input-changed")
            let notice = Self.inputDeviceChangedNotice
            noticeText = notice
            if !reattached {
                noteInputStall()
            }
            Log.rec.info("default microphone input changed mid-recording (reattached=\(reattached, privacy: .public))")
        }
    }

    nonisolated static var inputDeviceChangedNotice: String {
        PublicUICopy.text(
            "Your Mac’s microphone input changed during this recording. Check the microphone level above; if audio stopped, stop and start a new recording.",
            "Cambió el micrófono de tu Mac durante esta grabación. Revisa el nivel del micrófono arriba; si el audio se detuvo, detén e inicia una grabación nueva.")
    }

    /// A frozen recorder is a capture limitation like a missing system-audio
    /// tap, so it is recorded on the session and survives into the finished
    /// recording. An earlier notice is more specific and is left alone.
    private func noteInputStall() {
        guard var session = currentSession, session.audioCaptureNotice == nil else { return }
        session.audioCaptureNotice = Self.inputStallRecordNotice
        session.save()
        currentSession = session
        Log.rec.error("microphone capture stalled: recorder clock stopped advancing")
    }

    /// A one-click start that could not open the Mac-audio tap and started the
    /// microphone alone instead. The notice is the one the live paths already
    /// use when the tap is lost mid-meeting, so the meeting carries the same
    /// sentence whichever way it lost the other voices.
    func noteMicrophoneOnlyFallback() {
        setMicOnlyNotice(RecordingNoticeCopy.meetingAudioUnavailable)
    }

    private func setMicOnlyNotice(_ notice: String) {
        guard var session = currentSession else { return }
        session.audioCaptureNotice = notice
        session.save()
        currentSession = session
        noticeText = notice
    }

    static func targetBundleID(for source: RecordingSourceKind) -> String? {
        switch source {
        case .whatsAppCall: "net.whatsapp.WhatsApp"
        case .chromeCall: "com.google.Chrome"
        case .zoomCall: "us.zoom.xos"
        case .calendarMeeting, .manual: nil
        }
    }
}

extension Notification.Name {
    static let halleTranscriptFinalized = Notification.Name("cl.gabriel.hall-e.transcriptFinalized")
    static let halleRecordingChanged = Notification.Name("cl.gabriel.hall-e.recordingChanged")
}

extension RecordingService: AVAudioRecorderDelegate {
    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            guard self.recorder === recorder else { return }
            if self.state == .preparing {
                self.fail(PublicUICopy.text("The microphone stopped while starting this recording. Check the selected input and try again.",
                                            "El micrófono se detuvo al iniciar la grabación. Revisa la entrada elegida e inténtalo de nuevo."))
                return
            }
            // ADR 0011 D8. `finalize` is the single body that hands the session
            // to the pipeline — whose downstream renames and moves the folder —
            // and then sends the termination reply. A screen clip writes a file
            // into that same folder, so it has to be closed first: one gate,
            // both orderings. It is a wait, never a cancel.
            await ScreenRecorderCenter.settleBeforeFinalizingAudio()
            guard self.recorder === recorder else { return }
            self.finalize(success: flag)
        }
    }
    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in
            guard self.recorder === recorder else { return }
            self.fail(error?.localizedDescription ?? "encode error")
        }
    }
}
