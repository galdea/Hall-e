import AppKit

/// Starting a meeting recording without a form.
///
/// The ordering ADR 0009 §9 asks for — capture first, meeting row second, name
/// last — already lived inside `NewRecordingView.start()`, reachable only from
/// a 560×510 window. Every button in the app that says *Start recording* or
/// *Record now* merely opened that window, so the app's single most important
/// action cost one more click than it had any decision to justify. This is the
/// same body, lifted out of the view, so the popover, the status menu, the
/// Workspace toolbar and onboarding can all call it.
///
/// The consent notice moves with it: the window's *Tell everyone before
/// recording* line stays where it is, and `AdHocNameView` — the panel that
/// opens the moment capture begins on this path — carries the same sentence.
@MainActor
enum RecordingQuickStart {

    /// Why a start was refused before it reached `RecordingService`. Every one
    /// of these used to be a button that did nothing, or a different window
    /// appearing with no explanation.
    enum Refusal: Equatable {
        case signedOut
        case alreadyRecording
        case busy

        /// Read from the live app. `nil` means a recording can start.
        @MainActor
        static func current() -> Refusal? {
            let signedIn = DebugFixtures.bypassSignIn
                || AccountAgendaModel.shared.account.map({ !$0.expired }) == true
            guard signedIn else { return .signedOut }
            if RecordingService.shared.isRecording { return .alreadyRecording }
            return accepts(RecordingService.shared.state) ? nil : .busy
        }

        /// Which recorder states a start is allowed from. `.failed` is one of
        /// them, because `RecordingService.start` clears it itself — refusing
        /// here told the owner "another recording is already starting or
        /// stopping" for the press that most naturally follows a failure
        /// alert, which is both wrong and unactionable.
        static func accepts(_ state: RecordingState) -> Bool {
            switch state {
            case .idle, .failed: true
            default: false
            }
        }

        var message: String {
            switch self {
            case .signedOut:
                PublicUICopy.text("Sign in to Imba-Context before recording.",
                                  "Inicia sesión en Imba-Context antes de grabar.")
            case .alreadyRecording:
                PublicUICopy.text("Imba-Context is already recording. Stop that recording first.",
                                  "Imba-Context ya está grabando. Detén esa grabación primero.")
            case .busy:
                PublicUICopy.text("Another recording is already starting or stopping. Try again after it finishes.",
                                  "Ya hay otra grabación iniciándose o deteniéndose. Intenta cuando termine.")
            }
        }
    }

    struct Outcome {
        var sessionID: UUID?
        /// Why nothing is recording. `nil` only when `sessionID` is set.
        var failure: String?
    }

    /// Starts a recording with `source`, naming it `enteredName` if that is not
    /// blank. An empty name is the one-click path: the capture runs and the
    /// floating panel asks for a name afterwards, without taking focus.
    static func start(enteredName: String, source: MeetingAudioSource) async -> Outcome {
        if let refusal = Refusal.current() { return Outcome(failure: refusal.message) }
        let recorder = RecordingService.shared
        var sessionID: UUID?
        let outcome = await AdHocMeeting.start(
            enteredName: enteredName,
            startCapture: { meeting, event in
                sessionID = await recorder.startCall(for: event, notePath: nil, sourceKind: .manual,
                                                      audioSource: source) { session in
                    // Synchronously, before the capture can be picked up by
                    // a queued-job sweep: a recording whose Stop question is
                    // still open belongs to the question, not to the queue.
                    let asking = AdHocMeeting.shouldAskToDiscard(session) && !recorder.isTerminating
                    if asking { RecordingCoordinator.holdForStopAnswer(sessionID: session.id) }
                    Task { @MainActor in
                        defer { RecordingCoordinator.releaseStopAnswerHold(sessionID: session.id) }
                        // Transcription takes the session from here, so the
                        // name panel retires; a name answered in between is
                        // queued by the rename service, never dropped.
                        AdHocNamePanelController.shared.dismissIfAsking(dedupKey: event.dedupKey)
                        await AdHocMeeting.stop(
                            meetingID: meeting.id, stoppedAt: session.endedAt ?? Date(),
                            askToDiscard: asking,
                            // Stop replaces the placeholder hour with the real end.
                            finishMeeting: { id, endedAt in
                                await LocalCaptureEventStore.shared.finish(
                                    id: id, at: endedAt, minimumDuration: AdHocMeeting.minimumDuration)
                            },
                            confirmDiscard: { AdHocDiscardPrompt.askToDiscard() },
                            discard: { try await RecordingDeletionService.discardAtStop(session) },
                            // The snapshot carries a name typed into the
                            // prompt while this capture was running.
                            process: {
                                await RecordingCoordinator.finishCall(session: session,
                                                                      event: session.eventSnapshot ?? event)
                            },
                            reportDiscardFailure: { AdHocDiscardPrompt.reportFailure($0) })
                    }
                }
                return sessionID
            },
            persist: { meeting in
                // Before the write, not after it: `attachCall` only works
                // while the capture is running, and a Stop during the write
                // would otherwise leave the session without the meeting id
                // its note update and its resumed retry are routed by.
                if let id = sessionID {
                    recorder.attachCall(sessionID: id, identityKey: meeting.identityKey,
                                        localCaptureEventID: meeting.id)
                }
                var scoped = meeting
                scoped.ownerPartition = recorder.currentSession?.captureOwnerPartition
                try await LocalCaptureEventStore.shared.persist(adHoc: scoped)
            },
            askForName: { meeting, placeholder in
                AdHocNamePanelController.shared.ask(placeholder: placeholder, eventID: meeting.id,
                                                    dedupKey: meeting.unifiedEvent.dedupKey)
            },
            isCapturing: { recorder.isRecording },
            // The capture is already running; a failed write only means the
            // meeting is missing from the agenda, never a lost recording.
            reportPersistFailure: { Log.rec.error("ad hoc meeting create failed: \($0, privacy: .public)") })
        guard let id = outcome.sessionID else {
            if case .failed(let message) = recorder.state { return Outcome(failure: message) }
            return Outcome(failure: Refusal.busy.message)
        }
        return Outcome(sessionID: id)
    }

    /// The one-click path: `defaultSource`, which is the widest capture the
    /// build can do, and never the remembered one.
    ///
    /// A source the owner picked by hand once is remembered for the *window*,
    /// where it is visible and changeable before Start. Here nothing names the
    /// source, so a remembered `.microphoneOnly` would silently drop every
    /// other voice in the meeting, and a remembered `.application(X)` would
    /// record X instead of the call — the same shape of bug this slice exists
    /// to remove, moved to the audio side.
    ///
    /// Nothing is brought to the front either: the name is asked for in the
    /// floating panel, which never takes focus. A start that opened the
    /// Workspace over whatever the owner was doing is the interruption the one
    /// click was supposed to end.
    static func startWithDefaults() {
        if let refusal = Refusal.current() {
            report(refusal)
            return
        }
        let source = MeetingAudioPresentation.defaultSource
        Task { @MainActor in
            var outcome = await start(enteredName: "", source: source)
            if outcome.sessionID == nil,
               let fallback = fallbackSource(after: outcome.failure, source: source) {
                outcome = await start(enteredName: "", source: fallback)
                // Never silently: the recording that is running captures this
                // Mac's microphone and nothing else, which is a different
                // meeting from the one the owner asked for.
                if outcome.sessionID != nil { RecordingService.shared.noteMicrophoneOnlyFallback() }
            }
            if outcome.sessionID == nil { presentFailure(outcome.failure, source: source) }
        }
    }

    /// What one click does when the Mac-audio tap refuses to start.
    ///
    /// The window this path replaced ran `MacOutputCheck` and left the owner a
    /// *Microphone only* option; one click has nowhere to show either, so it
    /// makes that choice itself rather than ending a meeting with no recording
    /// at all. Narrow on purpose: only the tap's own failure, and only from a
    /// source that wanted the Mac's output. A denied microphone, a lost lease
    /// or a changed owner are not retried, because the retry would fail the
    /// same way and cost the owner four more seconds.
    static func fallbackSource(after failure: String?, source: MeetingAudioSource) -> MeetingAudioSource? {
        guard source.includesOutput, failure == RecordingService.outputStartError else { return nil }
        return .microphoneOnly
    }

    /// A refusal the owner has to be told about. `NewRecordingWindowController`
    /// used to answer all three by opening a different window and saying
    /// nothing at all.
    static func report(_ refusal: Refusal) {
        // Imba-Context is a menu-bar accessory and is rarely frontmost; without this
        // the alert can be ordered behind whatever the owner is looking at
        // while the app sits in a modal loop.
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = PublicUICopy.text("Recording could not start", "No se pudo iniciar la grabación")
        alert.informativeText = refusal.message
        alert.addButton(withTitle: PublicUICopy.text("OK", "Aceptar"))
        alert.runModal()
        if refusal == .signedOut { WorkspaceWindowController.shared.show() }
    }

    private static func presentFailure(_ message: String?, source: MeetingAudioSource) {
        // The recorder's own failure alert carries the microphone and
        // system-audio settings buttons; it only speaks when the state is
        // `.failed`, so anything else gets the plain sentence.
        if case .failed = RecordingService.shared.state {
            MeetingAudioPresentation.presentFailureIfNeeded(for: source)
            return
        }
        guard let message else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = PublicUICopy.text("Recording could not start", "No se pudo iniciar la grabación")
        alert.informativeText = message
        alert.addButton(withTitle: PublicUICopy.text("OK", "Aceptar"))
        alert.runModal()
    }
}
