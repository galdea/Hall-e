import AppKit
import Foundation

/// Receives local browser signals and best-effort desktop app activity. It is
/// deliberately a *prompt* coordinator: none of these signals can start a
/// recording until the person using Imba-Context chooses an explicit consent action.
@MainActor
final class CallDetectionCoordinator {
    static let shared = CallDetectionCoordinator()

    private let debouncer = CallPromptDebouncer()
    private var timer: Timer?
    private var activeBrowserCalls: [CallIdentity: Set<Int>] = [:]
    private var activeDesktopCalls: Set<CallIdentity> = []

    private init() {}

    func start() {
        guard timer == nil else { return }
        // Drain immediately so a native host message received while Imba-Context was
        // closed is handled as soon as the app is launched.
        poll()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        activeDesktopCalls.removeAll()
        activeBrowserCalls.removeAll()
    }

    /// Kept internal so model-level tests and debug tools can feed a validated
    /// launch without needing Chrome, native messaging, or a running app.
    func handle(_ launch: CallLaunch) {
        guard let identity = launch.identity() else { return }
        switch launch.type {
        case .opened:
            guard AppPreferences.enabledCallSources.contains("chrome") else { return }
            activeBrowserCalls[identity, default: []].insert(launch.tabID ?? -1)
            if RecordingService.shared.confirmBrowserCall(identity: identity) { return }
            offerCapture(identity: identity, launch: launch)
        case .ended, .tabClosed:
            activeBrowserCalls[identity]?.remove(launch.tabID ?? -1)
            debouncer.end(identity: identity, tabID: launch.tabID)
            if activeBrowserCalls[identity]?.isEmpty != false {
                activeBrowserCalls.removeValue(forKey: identity)
                // Recording continuity invariant (docs/invariants/RECORDING_CONTINUITY.md):
                // Closing a browser tab or call never stops an active recording.
                // Only manual stop or 20 s silence -> "¿Sigues en reunión?" ->
                // 20 s unanswered may stop the capture.
            }
        }
    }

    func browserIdentity(for event: UnifiedEvent) -> CallIdentity? {
        guard let link = event.meetingURL, let url = URL(string: link),
              let identity = CallIdentity.make(url: url), activeBrowserCalls[identity]?.isEmpty == false else { return nil }
        return identity
    }

    private func poll() {
        for launch in BrowserCallMessageQueue.drain() { handle(launch) }
        guard #available(macOS 14.2, *) else { return }
        pollDesktop(bundleID: "net.whatsapp.WhatsApp", provider: .whatsApp, preference: "whatsapp")
        pollDesktop(bundleID: "us.zoom.xos", provider: .zoomDesktop, preference: "zoom")
    }

    @available(macOS 14.2, *)
    private func pollDesktop(bundleID: String, provider: CallProvider, preference: String) {
        guard AppPreferences.enabledCallSources.contains(preference) else { return }
        let activeProcesses = SystemAudioRecorder.processObjects(forBundleID: bundleID).filter {
            // A running input is not perfect call classification (WhatsApp voice
            // notes can look alike), but it never records automatically.
            SystemAudioRecorder.isRunningInput($0)
        }
        let currentlyActive = Set(activeProcesses.map {
            CallIdentity(provider: provider, normalizedURL: "\(provider.rawValue)://\($0)")
        })
        let relevantExisting = activeDesktopCalls.filter { $0.provider == provider }
        for ended in relevantExisting.subtracting(currentlyActive) {
            debouncer.end(identity: ended, tabID: nil)
            // Audio-process inactivity can mean mute or a quiet participant.
            // The recording's voice-silence countdown owns this decision.
        }
        activeDesktopCalls.subtract(relevantExisting)
        activeDesktopCalls.formUnion(currentlyActive)

        for identity in currentlyActive.subtracting(relevantExisting) {
            let launch = CallLaunch(version: 1, type: .opened, tabID: nil,
                                    url: identity.normalizedURL,
                                    title: "\(provider.displayName) call", detectedAt: Date())
            offerCapture(identity: identity, launch: launch)
        }
    }

    private func offerCapture(identity: CallIdentity, launch: CallLaunch) {
        guard !RecordingService.shared.isRecording,
              debouncer.shouldPrompt(identity: identity, tabID: launch.tabID) else { return }
        if let event = CallEventMatcher.match(identity, in: AppState.shared.agenda, detectedAt: launch.detectedAt) {
            presentMatchedPrompt(event: event, identity: identity, launch: launch)
        } else {
            let nearby = CalendarProximityMatcher.candidates(in: AppState.shared.scheduledAgenda, at: launch.detectedAt)
            if nearby.count == 1, let candidate = nearby.first {
                presentSuggestedNearbyPrompt(event: candidate, identity: identity, launch: launch)
            } else {
                presentUnmatchedPrompt(identity: identity, launch: launch)
            }
        }
    }

    private func presentMatchedPrompt(event: UnifiedEvent, identity: CallIdentity, launch: CallLaunch) {
        let alert = CallDetectionCopy.matched(provider: identity.provider.displayName,
                                              eventTitle: event.title).alert()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            RecordingCoordinator.startDetectedCall(for: event, identity: identity)
        case .alertSecondButtonReturn:
            NSApp.activate(ignoringOtherApps: true)
            NotificationCenter.default.post(name: .halleShowPopover, object: nil)
        default:
            break
        }
    }

    private func presentSuggestedNearbyPrompt(event: UnifiedEvent, identity: CallIdentity, launch: CallLaunch) {
        let alert = CallDetectionCopy.suggestedNearby(provider: identity.provider.displayName,
                                                      eventTitle: event.title).alert()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            RecordingCoordinator.startDetectedCall(for: event, identity: identity)
        case .alertSecondButtonReturn:
            recordAsSeparateLocalCall(identity: identity, launch: launch)
        default:
            break
        }
    }

    private func presentUnmatchedPrompt(identity: CallIdentity, launch: CallLaunch) {
        let alert = CallDetectionCopy.unmatched(provider: identity.provider.displayName).alert()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        recordAsSeparateLocalCall(identity: identity, launch: launch)
    }

    private func recordAsSeparateLocalCall(identity: CallIdentity, launch: CallLaunch) {
        Task {
            do {
                let local = try await LocalCaptureEventStore.shared.create(identity: identity, title: launch.title,
                                                                            at: launch.detectedAt)
                RecordingCoordinator.startDetectedCall(for: local.unifiedEvent, identity: identity, localEvent: local)
            } catch {
                Log.rec.error("could not create local call event: \(error, privacy: .public)")
                presentLocalEventFailure(error)
            }
        }
    }

    /// Recording continuity invariant: browser tab/call end never stops capture.
    static let stopsRecordingWhenSourceEnds = false

    private func presentLocalEventFailure(_ error: Error) {
        CallDetectionCopy.localEventFailure(error.localizedDescription).alert().runModal()
    }
}

/// One call-detection alert as plain values, so both renderings can be read
/// without presenting a modal. `buttons` is in presentation order: `NSAlert`
/// return codes are positional.
struct CallPromptCopy: Equatable {
    var message: String
    var informative: String
    var buttons: [String]

    @MainActor
    func alert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = informative
        for button in buttons { alert.addButton(withTitle: button) }
        return alert
    }
}

/// Copy for the three automatic call-detection alerts. Detection is on by
/// default for Chrome, Zoom and WhatsApp, so these are the first dialogs a
/// stock install shows — including the one that carries the consent notice.
enum CallDetectionCopy {
    static func matched(provider: String, eventTitle: String) -> CallPromptCopy {
        CallPromptCopy(
            message: PublicUICopy.text("Record this \(provider) call?",
                                       "¿Grabar esta llamada de \(provider)?"),
            informative: PublicUICopy.text(
                "This call matches “\(eventTitle)”. Tell all participants before recording.",
                "Esta llamada coincide con «\(eventTitle)». Avísale a cada participante antes de grabar.") + " " + sourceExplanation,
            buttons: [PublicUICopy.text("Record", "Grabar"),
                      PublicUICopy.text("Open Imba-Context", "Abrir Imba-Context"),
                      PublicUICopy.text("Dismiss", "Descartar")])
    }

    static func suggestedNearby(provider: String, eventTitle: String) -> CallPromptCopy {
        CallPromptCopy(
            message: PublicUICopy.text("Record this \(provider) call in “\(eventTitle)”?",
                                       "¿Grabar esta llamada de \(provider) en «\(eventTitle)»?"),
            informative: PublicUICopy.text(
                "“\(eventTitle)” starts nearby on your calendar. Tell all participants before recording.",
                "«\(eventTitle)» está agendada cerca en tu calendario. Avísale a cada participante antes de grabar.") + " " + sourceExplanation,
            buttons: [
                PublicUICopy.text("Record in “\(eventTitle)”", "Grabar en «\(eventTitle)»"),
                PublicUICopy.text("Record as separate call", "Grabar como llamada aparte"),
                PublicUICopy.text("Dismiss", "Ignorar"),
            ]
        )
    }

    static func unmatched(provider: String) -> CallPromptCopy {
        CallPromptCopy(
            message: PublicUICopy.text("Add this \(provider) call to Imba-Context?",
                                       "¿Agregar esta llamada de \(provider) a Imba-Context?"),
            informative: PublicUICopy.text(
                "Imba-Context will add a local calendar entry and note. Your Google Calendar stays unchanged. Tell all participants before recording.",
                "Imba-Context agregará una entrada en el calendario local y una nota. Tu Google Calendar queda intacto. Avísale a cada participante antes de grabar.") + " " + sourceExplanation,
            buttons: [PublicUICopy.text("Add to Imba-Context & Record", "Agregar a Imba-Context y grabar"),
                      PublicUICopy.text("Dismiss", "Descartar")])
    }

    private static var sourceExplanation: String {
        guard MeetingAudioPresentation.offersMacAudio else { return MeetingAudioPresentation.microphoneOnlyExplanation }
        return PublicUICopy.text("Imba-Context records your microphone and the app where it detected the call, including any sound from other tabs or windows in that app.",
                                 "Imba-Context graba tu micrófono y la app donde detectó la llamada, incluido el sonido de otras pestañas o ventanas de esa app.")
    }

    static func localEventFailure(_ message: String) -> CallPromptCopy {
        CallPromptCopy(message: PublicUICopy.text("Imba-Context could not add this call",
                                                  "Imba-Context no pudo agregar esta llamada"),
                       // The underlying error text is passed through untouched.
                       informative: message,
                       buttons: [PublicUICopy.text("OK", "Aceptar")])
    }
}
