import Foundation

/// The four places inside a project. Before December 2026 the detail carried
/// eight sections behind a segmented control plus a "More" menu; every one of
/// them now lands in exactly one of these tabs (see `LegacyProjectSection`).
enum ProjectDetailTab: String, CaseIterable, Identifiable, Hashable {
    case overview, recordings, knowledge, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: PublicUICopy.text("Overview", "Resumen")
        case .recordings: PublicUICopy.text("Recordings", "Grabaciones")
        case .knowledge: PublicUICopy.text("Knowledge", "Conocimiento")
        case .settings: PublicUICopy.text("Settings", "Ajustes")
        }
    }

    var symbol: String {
        switch self {
        case .overview: "square.text.square"
        case .recordings: "waveform"
        case .knowledge: "books.vertical"
        case .settings: "gearshape"
        }
    }

    /// Decodes a selection written by any earlier build. A value this build
    /// does not know — an older section name, a truncated string, a value from
    /// a future build — opens the project on Overview rather than failing.
    init(stored value: String?) {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let current = ProjectDetailTab(rawValue: trimmed.lowercased()) { self = current }
        else if let legacy = LegacyProjectSection(stored: trimmed) { self = legacy.destination }
        else { self = .overview }
    }
}

/// The eight sections the project detail used to show. Kept so a stored
/// selection still resolves, and so the move of each section is written down
/// in one place instead of living only in a commit message.
enum LegacyProjectSection: String, CaseIterable {
    case overview = "Overview"
    case assistant = "Assistant"
    case activity = "Activity"
    case meetings = "Meetings"
    case actions = "Actions"
    case notes = "Notes"
    case sources = "Sources"
    case rules = "Rules"

    init?(stored value: String) {
        let needle = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty,
              let match = LegacyProjectSection.allCases.first(where: { $0.rawValue.lowercased() == needle })
        else { return nil }
        self = match
    }

    /// Where the section went.
    var destination: ProjectDetailTab {
        switch self {
        // The brief, the generated next steps and the note follow-ups answer
        // the same question, and the activity timeline is the evidence for it.
        case .overview, .activity, .actions: .overview
        // What was recorded or written for this project, in one list.
        case .meetings, .notes: .recordings
        // Imported context and the assistant that cites it.
        case .assistant, .sources: .knowledge
        // How the project is named and matched.
        case .rules: .settings
        }
    }
}

/// Remembers the tab across launches, so reopening a project does not always
/// land on Overview. Injectable so tests never touch the user's defaults.
struct ProjectDetailTabStore {
    static let defaultsKey = "projectDetailTab"
    static let shared = ProjectDetailTabStore()

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() -> ProjectDetailTab { ProjectDetailTab(stored: defaults.string(forKey: Self.defaultsKey)) }

    func save(_ tab: ProjectDetailTab) { defaults.set(tab.rawValue, forKey: Self.defaultsKey) }
}

/// Copy for values that reach the interface as English data rather than as
/// written text: project health from a generated brief, and the kind and
/// strength of a matching rule.
enum ProjectDetailCopy {
    static func health(_ value: String) -> String {
        switch value.lowercased() {
        case "on-track", "on track": PublicUICopy.text("On track", "En marcha")
        case "at-risk", "at risk": PublicUICopy.text("At risk", "En riesgo")
        case "blocked": PublicUICopy.text("Blocked", "Bloqueado")
        case "unknown", "": PublicUICopy.text("Unknown", "Sin determinar")
        default: value.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }

    /// A health badge is for a state that asks for a decision. "On track" and
    /// an undetermined health are the normal case and are left unsaid.
    static func needsAttention(_ value: String) -> Bool {
        switch value.lowercased() {
        case "on-track", "on track", "unknown", "": false
        default: true
        }
    }

    static func aliasKind(_ kind: AliasKind) -> String {
        switch kind {
        case .keyword: PublicUICopy.text("Keyword", "Palabra clave")
        case .domain: PublicUICopy.text("Domain", "Dominio")
        case .email: PublicUICopy.text("Email", "Correo")
        case .personName: PublicUICopy.text("Person", "Persona")
        case .projectName: PublicUICopy.text("Project name", "Nombre del proyecto")
        }
    }

    static func aliasStrength(_ strength: AliasStrength) -> String {
        switch strength {
        case .strong: PublicUICopy.text("Strong", "Fuerte")
        case .normal: PublicUICopy.text("Normal", "Normal")
        case .weak: PublicUICopy.text("Weak", "Débil")
        }
    }

    static func showsSharedProjectControls(serverFeatures: AccountFeatures, defaults: UserDefaults = .standard) -> Bool {
        SharedProjectsFeatureGate.isUIEnabled(serverFeatures: serverFeatures, defaults: defaults)
    }
}
