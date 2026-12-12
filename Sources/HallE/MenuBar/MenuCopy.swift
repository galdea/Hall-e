import Foundation

/// Copy for the status item's right-click menu, in the language chosen in
/// Settings. The menu is rebuilt on every click, so it needs no refresh hook.
enum StatusMenuCopy {
    static func nextMeeting(_ title: String) -> String {
        PublicUICopy.text("Next meeting: \(title)", "Próxima reunión: \(title)")
    }

    static var join: String { PublicUICopy.text("Join", "Unirse") }

    static func recordingInProgress(_ title: String?) -> String {
        let fallback = PublicUICopy.text("Recording", "Grabación")
        return PublicUICopy.text("Recording: \(title ?? fallback)", "Grabando: \(title ?? fallback)")
    }

    static var stopRecording: String { PublicUICopy.text("Stop recording", "Detener grabación") }
    /// No ellipsis any more, because it no longer asks anything: under the HIG
    /// an ellipsis-free command must act, and this one now does.
    static var startRecording: String { PublicUICopy.text("Start recording", "Iniciar grabación") }
    /// The old behaviour, kept and labelled honestly.
    static var recordingOptions: String {
        PublicUICopy.text("Recording options…", "Opciones de grabación…")
    }
    static var recordWhatsAppCall: String {
        PublicUICopy.text("Record WhatsApp call…", "Grabar llamada de WhatsApp…")
    }
    static var openWorkspace: String { PublicUICopy.text("Open Workspace…", "Abrir espacio de trabajo…") }
    static var importAudioFiles: String {
        PublicUICopy.text("Import audio files…", "Importar archivos de audio…")
    }
    static var settings: String { PublicUICopy.text("Settings…", "Ajustes…") }
    static var refresh: String { PublicUICopy.text("Refresh", "Actualizar") }
    static var quit: String { PublicUICopy.text("Quit Imba-Context", "Salir de Imba-Context") }
}

/// Copy for the quick actions at the top of the menu-bar popover. SwiftUI
/// re-reads these on every render, so like `StatusMenuCopy` they need no
/// refresh hook.
enum PopoverQuickActionCopy {
    static var now: String { PublicUICopy.text("Now", "Ahora") }
    static var nextMeeting: String { PublicUICopy.text("Next meeting", "Próxima reunión") }
    static var join: String { PublicUICopy.text("Join", "Unirse") }
    /// Shown in place of the title while a session carries none.
    static var untitledRecording: String { PublicUICopy.text("Recording", "Grabación") }
    static var stopRecording: String { PublicUICopy.text("Stop recording", "Detener grabación") }
    /// Same wording as the status menu's, on purpose: the two surfaces name the
    /// same action and must not drift into two Spanish wordings for one thing.
    static var startRecording: String { StatusMenuCopy.startRecording }
    static var recordingOptions: String { StatusMenuCopy.recordingOptions }
    /// Records the meeting the popover is showing, through the calendar path:
    /// its consent + audio-source alert comes first, which is why this one is
    /// not "Start recording".
    static var recordMeeting: String { PublicUICopy.text("Record meeting", "Grabar reunión") }
    /// The labelled menu that holds the ad-hoc recording while a meeting has
    /// the prominent button.
    static var otherRecording: String { PublicUICopy.text("Other recording", "Otra grabación") }
    static var recordWithoutMeeting: String {
        PublicUICopy.text("Record without a meeting", "Grabar sin reunión")
    }
    /// The short label of the button beside Start recording; it opens the New
    /// Recording window, hence the ellipsis.
    static var options: String { PublicUICopy.text("Options…", "Opciones…") }
    /// The gear in the popover's header: Settings, Account calendar, Quit.
    static var moreMenu: String { PublicUICopy.text("Settings and more", "Ajustes y más") }
}

/// Copy for the application main menu. An accessory app never draws it, but
/// VoiceOver and the key-equivalent routing still read these titles, and they
/// are baked in at install time — `AppDelegate` reinstalls the menu when the
/// language changes.
enum MainMenuCopy {
    static var file: String { PublicUICopy.text("File", "Archivo") }
    static var edit: String { PublicUICopy.text("Edit", "Edición") }
    static var importAudioFiles: String {
        PublicUICopy.text("Import Audio Files…", "Importar archivos de audio…")
    }
    /// The app's whole purpose had no keystroke at all: no global hotkey and no
    /// main-menu item. ⇧⌘R reaches it whenever Imba-Context has a window up.
    static var startRecording: String { PublicUICopy.text("Start Recording", "Iniciar grabación") }
    static var stopRecording: String { PublicUICopy.text("Stop Recording", "Detener grabación") }
    static var quit: String { PublicUICopy.text("Quit Imba-Context", "Salir de Imba-Context") }
    static var undo: String { PublicUICopy.text("Undo", "Deshacer") }
    static var redo: String { PublicUICopy.text("Redo", "Rehacer") }
    static var cut: String { PublicUICopy.text("Cut", "Cortar") }
    static var copy: String { PublicUICopy.text("Copy", "Copiar") }
    static var paste: String { PublicUICopy.text("Paste", "Pegar") }
    static var selectAll: String { PublicUICopy.text("Select All", "Seleccionar todo") }
    static var find: String { PublicUICopy.text("Find", "Buscar") }
}
