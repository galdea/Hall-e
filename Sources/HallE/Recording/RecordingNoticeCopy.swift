import Foundation

/// Copy for the live recording banner.
///
/// `RecordingService` only ever produces these strings inside a running
/// capture, so they live here where both renderings can be read without a
/// window. Some of them are also persisted on the session as
/// `audioCaptureNotice`, which means they are written in the language that was
/// selected when the recording started.
enum RecordingNoticeCopy {
    static var meetingAudioUnverified: String {
        PublicUICopy.text(
            "Meeting app audio is not verified; microphone only. Automatic silence stopping is paused to protect remote speech.",
            "No se pudo verificar el audio de la app de reuniones: solo se graba tu micrófono. El corte automático por silencio queda en pausa para no perder la voz de los demás.")
    }

    static var meetingAudioUnavailable: String {
        PublicUICopy.text(
            "Meeting app audio is unavailable: recording your microphone only. Join the call, check macOS audio recording permission, then retry meeting audio.",
            "El audio de la app no está disponible: solo se graba tu micrófono. Entra a la llamada, revisa el permiso de grabación de audio en macOS y reintenta.")
    }

    static var systemAudioNeedsNewerMacOS: String {
        PublicUICopy.text(
            "System audio requires macOS 14.2 or later; Imba-Context is recording your microphone only.",
            "El audio del sistema requiere macOS 14.2 o posterior; Imba-Context solo está grabando tu micrófono.")
    }

    static var recordingExtended: String {
        PublicUICopy.text("Recording extended by 5 minutes.",
                          "Grabación extendida 5 minutos.")
    }

    static var voiceDetectionUnavailable: String {
        PublicUICopy.text(
            "Voice detection is unavailable. Automatic silence stopping is paused; recording continues.",
            "La detección de voz no está disponible. El corte automático por silencio queda en pausa; la grabación continúa.")
    }

    static func silenceCountdown(seconds: Int) -> String {
        PublicUICopy.text("No voice detected. Recording stops in \(seconds)s.",
                          "No se detecta voz. La grabación se detiene en \(seconds) s.")
    }

    static var silenceKeepGoing: String {
        PublicUICopy.text("No voice detected. Stop recording or keep going?",
                          "No se detecta voz. ¿Detener la grabación o seguir?")
    }

    static var silenceStopPrompt: String {
        PublicUICopy.text("No voice detected. Stop recording?",
                          "No se detecta voz. ¿Detener la grabación?")
    }

    static var scheduledEndReached: String {
        PublicUICopy.text("The scheduled meeting has ended. Stop or extend 5 minutes.",
                          "La reunión agendada terminó. Detén la grabación o extiéndela 5 minutos.")
    }
}
