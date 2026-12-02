import Foundation

/// Settings is four places. Everything the app can be told to do lives in one
/// of them, and a place is chosen in the sidebar; the panes inside it are
/// chosen in the detail. Nothing here touches SwiftUI, so the route rules can
/// be tested without a window.
enum SettingsGroup: String, CaseIterable, Identifiable, Sendable {
    case general
    case transcription
    case accountsDevices
    case privacyData

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: PublicUICopy.text("General", "General")
        case .transcription: PublicUICopy.text("Transcription & AI", "Transcripción e IA")
        case .accountsDevices: PublicUICopy.text("Accounts & devices", "Cuentas y dispositivos")
        case .privacyData: PublicUICopy.text("Privacy & data", "Privacidad y datos")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .transcription: "waveform"
        case .accountsDevices: "person.2"
        case .privacyData: "lock.shield"
        }
    }

    /// Every pane filed under this place, in order, before visibility applies.
    var sections: [SettingsSection] { SettingsSection.allCases.filter { $0.group == self } }
}

/// One pane of controls. The cases are ordered by group so `group.sections`
/// keeps the order the detail picker shows.
enum SettingsSection: String, CaseIterable, Identifiable, Sendable {
    // General
    case general
    case recording
    case calls
    case reminders
    // Transcription & AI
    case transcription
    case ai
    // Accounts & devices
    case calendarAccounts
    case calendars
    case account
    case devices
    // Privacy & data
    case notes
    case privacy

    var id: String { rawValue }

    var group: SettingsGroup {
        switch self {
        case .general, .recording, .calls, .reminders: .general
        case .transcription, .ai: .transcription
        case .calendarAccounts, .calendars, .account, .devices: .accountsDevices
        case .notes, .privacy: .privacyData
        }
    }

    var title: String {
        switch self {
        case .general: PublicUICopy.text("General", "General")
        case .recording: PublicUICopy.text("Recording", "Grabación")
        case .calls: PublicUICopy.text("Calls", "Llamadas")
        case .reminders: PublicUICopy.text("Reminders", "Recordatorios")
        case .transcription: PublicUICopy.text("Transcription", "Transcripción")
        case .ai: PublicUICopy.text("AI", "IA")
        // Four segments share one picker at the 820pt minimum width, so the
        // labels are kept short enough to survive it. "Cuentas" would sit next
        // to a bare "Cuenta", so the private account names itself instead.
        case .calendarAccounts: PublicUICopy.text("Calendar accounts", "Cuentas")
        case .calendars: PublicUICopy.text("Calendars", "Calendarios")
        case .account: PublicUICopy.text("Hall-e account", "Cuenta Hall-e")
        case .devices: PublicUICopy.text("Devices", "Dispositivos")
        case .notes: PublicUICopy.text("Notes", "Notas")
        case .privacy: PublicUICopy.text("Privacy", "Privacidad")
        }
    }

    var searchTerms: [String] {
        switch self {
        case .general: ["language", "idioma", "startup", "login", "setup", "version", "about", "support",
                        "github", "acerca", "apoyo", "inicio", "preferences", "preferencias",
                        // "About" folded in here, and its three rows are what
                        // people look for by name: the star and the coffee cup.
                        "star", "coffee", "café", "estrella"]
        case .recording: ["recording", "audio", "microphone", "automatic", "stop", "silence", "countdown", "grabación", "micrófono", "automático"]
        case .calls: ["calls", "browser", "chrome", "whatsapp", "meet", "zoom", "teams", "llamadas"]
        case .reminders: ["notifications", "reminders", "alerts", "quiet hours", "agenda",
                          "notificaciones", "recordatorios"]
        case .transcription: ["transcription", "speech", "language", "deepgram", "speechmatics", "api key", "spend",
                              "transcripción", "clave", "gasto"]
        case .ai: ["ai", "openai", "anthropic", "models", "providers", "ia", "modelos", "proveedores"]
        case .calendarAccounts: ["google", "outlook", "microsoft", "account", "sign in", "connect",
                                 "cuenta", "conectar"]
        case .calendars: ["calendar", "calendars", "sync", "events", "calendario", "eventos"]
        case .account: ["account", "private", "cloud", "sync", "cuenta", "privada", "nube"]
        case .devices: ["device", "devices", "phone", "pairing", "shared", "handoff", "meeting",
                        "dispositivo", "teléfono", "compartidas", "reunión"]
        case .notes: ["notes", "my notes", "obsidian", "vault", "markdown", "export",
                      "notas", "mis notas", "exportar"]
        case .privacy: ["privacy", "cloud", "data", "storage", "cache", "consent", "privacidad", "datos", "nube"]
        }
    }

    func matches(_ query: String) -> Bool {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return true }
        return ([title, group.title] + searchTerms).contains {
            $0.localizedCaseInsensitiveContains(normalized)
        }
    }
}

/// What Settings may show right now. Account and cloud rows stay hidden until
/// there is something to put in them, so a Mac with no account never offers a
/// pane it can only fill with an empty state.
struct SettingsVisibility: Equatable, Sendable {
    /// A Hall-e private account is connected.
    var hasAccount: Bool
    /// At least one calendar account is connected.
    var hasCalendarAccount: Bool

    init(hasAccount: Bool = false, hasCalendarAccount: Bool = false) {
        self.hasAccount = hasAccount
        self.hasCalendarAccount = hasCalendarAccount
    }

    /// A Mac that has connected nothing yet.
    static let firstRun = SettingsVisibility()
}

/// What the account pane shows. Without an account there is exactly one
/// control — connect — and none of the status rows that would read as blanks.
enum AccountPane: Equatable, Sendable {
    case connect
    case details
}

/// A place plus the pane selected inside it.
struct SettingsRoute: Equatable, Sendable {
    var group: SettingsGroup
    var section: SettingsSection

    /// Keeps the pair honest: a section always carries its own group.
    init(_ section: SettingsSection) {
        self.group = section.group
        self.section = section
    }

    static let `default` = SettingsRoute(.general)
}

extension SettingsSection {
    /// `.calendars` lists the calendars of connected accounts, so it is hidden
    /// while there are none. The account pane stays listed either way: hiding
    /// it would remove the only way to connect one.
    func isVisible(_ visibility: SettingsVisibility) -> Bool {
        switch self {
        case .calendars: visibility.hasCalendarAccount
        default: true
        }
    }

    /// The single account entry point: connect, or the account's own rows.
    static func accountPane(hasAccount: Bool) -> AccountPane {
        hasAccount ? .details : .connect
    }

    /// What "What leaves this Mac" says about the private Hall-e account. The
    /// account pane offers to share a calendar and its transcripts; the privacy
    /// pane has to say the same thing in the other direction, so the wording
    /// lives here — next to the rule that decides which version is shown — and
    /// can be read without a window.
    ///
    /// Written from what the Mac actually sends, which is `AgendaMutation.body`
    /// (title, start, end, deleted, revision, mutation id and an optional
    /// project id and name), `ProjectMutation.body` once the service turns
    /// project sync on, and the transcript text of an explicit import. Nothing
    /// else travels: no attendees, no notes, no call link, and no audio — the
    /// Mac has no account audio upload at all. Audio is a phone path, recorded
    /// in `docs/agenda-privada.md`. The service's own seven-day audio retention
    /// runs from a delivery this Mac never confirms, so it is not claimed here.
    static func accountDisclosure(hasAccount: Bool) -> [String] {
        guard hasAccount else {
            return [PublicUICopy.text(
                "No Hall-e account is connected, so nothing leaves this Mac that way",
                "No hay ninguna cuenta de Hall-e conectada, así que nada sale de este Mac por esa vía")]
        }
        return [
            PublicUICopy.text(
                "Your Hall-e account keeps its own calendar on that service: meeting titles and times, project names, and transcript text you copy into a meeting. Every device signed in to the account can read it",
                "Tu cuenta de Hall-e guarda su propio calendario en ese servicio: títulos y horas de las reuniones, nombres de proyecto y el texto de transcripción que copies a una reunión. Todos los dispositivos con la sesión iniciada pueden leerlo"),
            PublicUICopy.text(
                "This Mac sends the account no audio. Audio reaches that service from a phone, which uploads a recording for it to transcribe",
                "Este Mac no envía audio a la cuenta. El audio llega a ese servicio desde un teléfono, que sube una grabación para que la transcriba"),
            PublicUICopy.text(
                "The account is not sent attendees, notes or call links",
                "A la cuenta no se le envían asistentes, notas ni enlaces de llamada"),
        ]
    }

    /// Identifiers this pane answers to, including every id used before the
    /// four-group restructure, so saved deep links and scripts keep working.
    static let legacyIdentifiers: [String: SettingsSection] = [
        // Sections that were renamed or merged.
        "accounts": .calendarAccounts,
        "notifications": .reminders,
        "browsercalls": .calls,
        "aiorchestrator": .ai,
        "obsidian": .notes,
        "about": .general,
        // Group ids from the six-group sidebar.
        "capture": .recording,
        "meetings": .calendarAccounts,
        "intelligence": .ai,
        "storageprivacy": .privacy,
    ]

    private static func normalize(_ identifier: String) -> String {
        identifier.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Resolves an identifier to a pane without considering visibility.
    static func resolve(identifier: String) -> SettingsSection? {
        let key = normalize(identifier)
        guard !key.isEmpty else { return nil }
        if let direct = allCases.first(where: { normalize($0.rawValue) == key }) { return direct }
        return legacyIdentifiers[key]
    }
}

extension SettingsGroup {
    /// The panes this place can show right now.
    func visibleSections(_ visibility: SettingsVisibility) -> [SettingsSection] {
        sections.filter { $0.isVisible(visibility) }
    }
}

enum SettingsNavigation {
    /// Where a deep link lands. An unknown identifier, or one naming a pane
    /// that is hidden right now, falls back inside the same place rather than
    /// opening a blank detail.
    static func route(to identifier: String, visibility: SettingsVisibility) -> SettingsRoute {
        guard let section = SettingsSection.resolve(identifier: identifier) else { return .default }
        return route(to: section, visibility: visibility)
    }

    static func route(to section: SettingsSection, visibility: SettingsVisibility) -> SettingsRoute {
        if section.isVisible(visibility) { return SettingsRoute(section) }
        if let fallback = section.group.visibleSections(visibility).first {
            return SettingsRoute(fallback)
        }
        return .default
    }

    /// Keeps a selection valid when visibility changes under it — an account
    /// being removed while its pane is open, say.
    static func reconcile(_ route: SettingsRoute, visibility: SettingsVisibility) -> SettingsRoute {
        route.section.isVisible(visibility) ? route : self.route(to: route.section, visibility: visibility)
    }

    /// The panes matching a search, across every place.
    static func search(_ query: String, visibility: SettingsVisibility) -> [SettingsSection] {
        SettingsSection.allCases.filter { $0.isVisible(visibility) && $0.matches(query) }
    }
}
