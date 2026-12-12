import Foundation

// Public API of this file — ADR 0011 D7's one-time, revocable confirmation,
// kept apart from the views so the rule can be checked without a screen.
//
//   extension AppPreferences
//       static var screenRecordingConsentGranted: Bool
//
//   enum ScreenRecordingConsent
//       enum Gate { .ask / .proceed }
//       static func gate(hasConsent:) -> Gate      pure
//       static var isGranted: Bool                 the preference, read/write
//       copy: title, body, accept, decline, settingsTitle, settingsHelp(granted:)
//
// It is a preference and not a one-shot flag because D7 asks for it to be
// revocable from Settings → Privacy & data: taking it back makes the next clip
// ask again, which is the only way a user can undo an answer they gave in a
// hurry mid-meeting.

extension AppPreferences {
    /// ADR 0011 D7. Absent reads as "not granted", so a build that has never
    /// shown the confirmation and one where it was revoked behave the same —
    /// both ask — and neither writes anything until the user answers.
    static var screenRecordingConsentGranted: Bool {
        get { UserDefaults.standard.object(forKey: "screenRecordingConsentGranted") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "screenRecordingConsentGranted") }
    }
}

enum ScreenRecordingConsent {
    enum Gate: Equatable {
        /// Show the confirmation instead of starting a clip.
        case ask
        /// The user has already confirmed; the picker may come up.
        case proceed
    }

    /// Pure, so the gate is testable without touching the shared defaults that
    /// a parallel suite also reads.
    static func gate(hasConsent: Bool) -> Gate { hasConsent ? .proceed : .ask }

    static var isGranted: Bool {
        get { AppPreferences.screenRecordingConsentGranted }
        set { AppPreferences.screenRecordingConsentGranted = newValue }
    }

    // MARK: - Copy

    static var title: String {
        PublicUICopy.text("Before you record someone else's screen",
                          "Antes de grabar la pantalla de otra persona")
    }

    /// The facts ADR 0011 *Security* lists for this confirmation, in the order
    /// they matter: what is captured (the surface you pick, and no audio),
    /// where the video goes, that it never leaves this Mac, that it is deleted
    /// with the meeting, and that the people in the meeting have to be told.
    /// Nothing here promises a legal outcome — rules differ by country.
    static var body: String {
        PublicUICopy.text("""
            Imba-Context records only the window or screen you pick, with no audio. \
            It saves the video on this Mac, in the same folder as the meeting's audio, \
            and deletes it with the meeting. \
            It is never uploaded and Imba-Context never analyzes it. \
            Tell the people in the meeting that you are recording what they share.
            """,
            """
            Imba-Context graba solo la ventana o la pantalla que elijas, sin audio. \
            Guarda el video en este Mac, en la misma carpeta que el audio de la reunión, \
            y lo elimina junto con la reunión. \
            Nunca se sube y Imba-Context nunca lo analiza. \
            Avísales a las personas de la reunión que vas a grabar lo que comparten.
            """)
    }

    static var accept: String {
        PublicUICopy.text("I told them — record", "Ya les avisé: grabar")
    }

    static var decline: String {
        PublicUICopy.text("Not now", "Ahora no")
    }

    // MARK: - The Settings row

    /// Deliberately not a toggle. "Ask again" is the only move the user can
    /// make here: granting consent means having read the reminder, and a switch
    /// turned on in Settings would grant it without ever showing the text.
    static var settingsTitle: String {
        PublicUICopy.text("Screen-recording reminder", "Aviso de grabación de pantalla")
    }

    static func settingsHelp(granted: Bool) -> String {
        granted
            ? PublicUICopy.text("You confirmed it once. Imba-Context will not ask again before a screen recording.",
                                "Lo confirmaste una vez. Imba-Context no volverá a preguntar antes de una grabación de pantalla.")
            : PublicUICopy.text("Imba-Context asks once, before the first screen recording.",
                                "Imba-Context pregunta una vez, antes de la primera grabación de pantalla.")
    }

    /// Revokes the confirmation, so the next clip shows it again.
    static var settingsAskAgain: String {
        PublicUICopy.text("Ask me again", "Volver a preguntar")
    }
}
