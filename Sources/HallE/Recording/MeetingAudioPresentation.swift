import AppKit

/// The one sentence every recording path has to carry, in one place. It was
/// written three times before: in the New Recording window, in the calendar
/// consent alert and in the detected-call prompts. Moving a recording start to
/// one click moves *where* it is read, never *whether* it is read.
enum RecordingConsentCopy {
    static var tellEveryone: String {
        PublicUICopy.text("Tell everyone before recording.", "Avisa a todos antes de grabar.")
    }

    /// For the panel that opens once a one-click recording is already running,
    /// where "before recording" would contradict the line above it.
    static var tellEveryoneNow: String {
        PublicUICopy.text("Tell everyone you are recording.", "Avisa a todos que estás grabando.")
    }
}

enum MeetingAudioPresentation {
    static var offersMacAudio: Bool {
        if #available(macOS 14.2, *) { return DistributionCapabilities.supportsSystemAudioCapture }
        return false
    }

    static var defaultSource: MeetingAudioSource { offersMacAudio ? .computer : .microphoneOnly }

    /// How a remembered source is stored. A bundle id can contain anything but
    /// a newline, so the prefix form is unambiguous.
    static func stored(_ source: MeetingAudioSource) -> String {
        switch source {
        case .microphoneOnly: "microphoneOnly"
        case .computer: "computer"
        case .application(let id): "application:" + id
        }
    }

    /// Reads a stored source back and checks it can still be used *right now*.
    /// A remembered app that is closed, or Mac audio in a build that cannot
    /// capture it, silently becomes the default rather than a start that fails.
    /// Pure, so the rule is checkable without a preference or a running app.
    static func restored(_ stored: String?, offersMacAudio: Bool,
                         runningBundleIDs: Set<String>) -> MeetingAudioSource {
        let fallback: MeetingAudioSource = offersMacAudio ? .computer : .microphoneOnly
        guard let stored else { return fallback }
        if stored == "microphoneOnly" { return .microphoneOnly }
        if stored == "computer" { return offersMacAudio ? .computer : .microphoneOnly }
        guard offersMacAudio, stored.hasPrefix("application:") else { return fallback }
        let id = String(stored.dropFirst("application:".count))
        return runningBundleIDs.contains(id) ? .application(id) : fallback
    }

    /// The source the New Recording window opens on: what the owner last chose
    /// by hand, when it is still usable, otherwise `defaultSource`. Only the
    /// window uses it — there the source is on screen and changeable before
    /// Start. The one-click path uses `defaultSource`, because nothing on it
    /// names the source.
    static var preferredSource: MeetingAudioSource {
        restored(AppPreferences.lastMeetingAudioSource, offersMacAudio: offersMacAudio,
                 runningBundleIDs: runningBundleIDs())
    }

    static func runningBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap { app in
            app.activationPolicy == .regular ? app.bundleIdentifier : nil
        })
    }

    /// Remembers a source the owner chose in the window, after the start that
    /// used it succeeded.
    static func remember(_ source: MeetingAudioSource) {
        AppPreferences.lastMeetingAudioSource = stored(source)
    }

    static var macAndMicrophone: String {
        PublicUICopy.text("Mac audio + microphone", "Audio del Mac + micrófono")
    }

    static var microphoneOnlyExplanation: String {
        PublicUICopy.text("This version records your microphone only. Voices you hear through headphones will be missing.",
                          "Esta versión graba solo el micrófono. Las voces que escuches por los audífonos quedarán fuera.")
    }

    static func explanation(for source: MeetingAudioSource) -> String {
        switch source {
        case .computer:
            PublicUICopy.text("Hall-e records sound from all other apps directly, through headphones or speakers, and records your voice through the microphone.",
                              "Hall-e graba directamente el sonido de todas las demás apps, tanto con audífonos como con parlantes, y tu voz por el micrófono.")
        case .application:
            PublicUICopy.text("Hall-e records your microphone and the selected app, including its other tabs and windows. Join the call before starting.",
                              "Hall-e graba el micrófono y la app seleccionada, incluidas sus otras pestañas y ventanas. Entra a la llamada antes de grabar.")
        case .microphoneOnly:
            PublicUICopy.text("Use this for an in-person conversation. Voices playing through your headphones will be missing.",
                              "Úsalo para conversaciones presenciales. Las voces que escuches por los audífonos quedarán fuera.")
        }
    }

    @MainActor
    static func calendarConsent(offersMacAudio: Bool = Self.offersMacAudio,
                                present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }) -> MeetingAudioSource? {
        let alert = NSAlert()
        alert.messageText = PublicUICopy.text("Record this meeting?", "¿Grabar esta reunión?")
        let consent = RecordingConsentCopy.tellEveryone
        alert.informativeText = (offersMacAudio ? explanation(for: .computer) : microphoneOnlyExplanation) + " " + consent
        let mic = PublicUICopy.text("Microphone only", "Solo micrófono")
        alert.addButton(withTitle: offersMacAudio ? PublicUICopy.text("Record Mac and microphone", "Grabar Mac y micrófono") : mic)
        alert.addButton(withTitle: PublicUICopy.text("Cancel", "Cancelar")).keyEquivalent = "\u{1b}"
        if offersMacAudio { alert.addButton(withTitle: mic) }
        switch present(alert) {
        case .alertFirstButtonReturn: return offersMacAudio ? .computer : .microphoneOnly
        case .alertThirdButtonReturn where offersMacAudio: return .microphoneOnly
        default: return nil
        }
    }

    @MainActor
    static func presentFailureIfNeeded(for source: MeetingAudioSource?) {
        let recorder = RecordingService.shared
        guard case .failed(let reason) = recorder.state else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = PublicUICopy.text("Recording could not start", "No se pudo iniciar la grabación")
        alert.informativeText = reason
        alert.addButton(withTitle: PublicUICopy.text("OK", "Aceptar"))
        let microphoneDenied = recorder.micAuthorization == .denied
        if microphoneDenied {
            alert.addButton(withTitle: PublicUICopy.text("Microphone settings", "Ajustes del micrófono"))
        } else if let source, source != .microphoneOnly {
            alert.addButton(withTitle: PublicUICopy.text("Audio recording settings", "Ajustes de grabación de audio"))
        }
        // Open the settings only if the person chooses that action.
        if alert.runModal() == .alertSecondButtonReturn {
            if microphoneDenied { SystemSettingsOpener.openMicrophonePrivacy() }
            else { SystemSettingsOpener.openSystemAudioPrivacy() }
        }
    }
}

/// A quiet frame and a missing frame have different meanings. The recorder
/// reports writable, current samples only. A missing measurement never reads
/// as silence or as audio received.
enum RecordingSignalLevel: Equatable {
    case noSamples, quiet, decibels(Int)

    init(powerDB: Float?) {
        guard let powerDB, powerDB.isFinite else { self = .noSamples; return }
        guard powerDB > -60 else { self = .quiet; return }
        self = .decibels(Int(min(powerDB, 0).rounded()))
    }

    var label: String {
        switch self {
        case .noSamples: return PublicUICopy.text("No samples", "Sin muestras")
        case .quiet: return PublicUICopy.text("Quiet", "Sin señal audible")
        case .decibels(let db): return "\(db) dBFS"
        }
    }
}
