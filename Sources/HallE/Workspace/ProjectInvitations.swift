import Foundation

// ADR 0013 "First release (consolidated)", item 7: the Mac side of project invitations.
// This file holds everything that can be reasoned about without a window: the link parser, the
// models the account service answers with, the copy for every outcome, and the rule that joining a
// project only ever follows the person pressing "Unirme".

// MARK: - Link

/// `halle://invite?t=<token>`. Opening this link only ever shows a card; see `InvitationLinkFlow`.
enum ProjectInvitationLink {
    /// Two lower-case UUIDs joined by a hyphen, exactly as the account service mints them.
    private static let tokenShape =
        "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$"

    static func isToken(_ value: String) -> Bool {
        value.range(of: tokenShape, options: .regularExpression) != nil
    }

    /// The token inside something a person pasted: the bare code, a `halle://invite` link or the
    /// web link of the invitation page. Nil unless exactly one token-shaped run is there.
    static func token(inPastedText text: String) -> String? {
        let pattern = String(tokenShape.dropFirst().dropLast())
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let lowered = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches = regex.matches(in: lowered, range: NSRange(lowered.startIndex..., in: lowered))
        guard matches.count == 1, let range = Range(matches[0].range, in: lowered) else { return nil }
        return String(lowered[range])
    }

    /// The token, or nil for anything that is not exactly an invitation link: another scheme or
    /// host, a path, a fragment, credentials, a port, a second parameter, or a malformed token.
    /// As strict as the `halle://pair` branch, because any web page can ask the system to open it.
    static func token(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "halle", components.host == "invite",
              components.path.isEmpty, components.fragment == nil,
              components.user == nil, components.password == nil, components.port == nil,
              let items = components.queryItems, items.count == 1,
              items[0].name == "t", let token = items[0].value, isToken(token) else {
            return nil
        }
        return token
    }

    /// What the app does with a URL it was asked to open.
    enum Route: Equatable, Sendable {
        /// A well-formed invitation link: show the confirm card for this token.
        case invitation(token: String)
        /// Meant as an invitation link but damaged: say so instead of doing nothing.
        case broken
        case notAnInvitation
    }

    static func route(for url: URL) -> Route {
        if let token = token(from: url) { return .invitation(token: token) }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        return components?.scheme == "halle" && components?.host == "invite" ? .broken : .notAnInvitation
    }
}

// MARK: - Models

/// State of an invitation as the service reports it. A value this build does not know decodes to
/// `.unknown` instead of failing the whole list.
enum ProjectInvitationStatus: String, Codable, Equatable, Sendable {
    case live, expired, revoked, consumed, unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ProjectInvitationStatus(rawValue: raw) ?? .unknown
    }
}

/// One invitation an admin sent, from `GET …/projects/{id}/invitations`. Times are Unix milliseconds.
struct ProjectSentInvitation: Decodable, Equatable, Identifiable, Sendable {
    var invitationId: String
    var targetEmail: String
    var role: String
    var status: ProjectInvitationStatus
    var createdAt: Double
    var expiresAt: Double
    var consumedAt: Double?
    var revokedAt: Double?

    var id: String { invitationId }
}

struct ProjectSentInvitationsPage: Decodable, Equatable, Sendable {
    var projectId: String
    var ownerUserId: String
    var invitations: [ProjectSentInvitation]
    var nextCursor: String?
}

/// An invitation addressed to the signed-in person, from `invitations/pending` or
/// `invitations/preview`. Every string in it was written by someone else: show it through
/// `InvitationText`, never as markup.
struct PendingProjectInvitation: Decodable, Equatable, Identifiable, Sendable {
    var invitationId: String
    var projectId: String
    var projectName: String?
    var ownerUserId: String
    var inviterEmail: String?
    var inviterName: String?
    var targetEmail: String
    var role: String
    var requiresApproval: Bool
    var createdAt: Double
    var expiresAt: Double
    /// Whether the project's owner has its meeting sharing on. Absent from older services: no.
    var sharesMeetings: Bool? = nil

    var id: String { invitationId }
}

struct PendingProjectInvitationsPage: Decodable, Equatable, Sendable {
    var invitations: [PendingProjectInvitation]
    var nextCursor: String?
}

struct ProjectInvitationPreviewResponse: Decodable, Equatable, Sendable {
    var invitation: PendingProjectInvitation
}

struct RevokeProjectInvitationResponse: Decodable, Equatable, Sendable {
    var invitationId: String
    var status: ProjectInvitationStatus
}

struct AccountDisplayNameResponse: Decodable, Equatable, Sendable {
    var displayName: String?
}

// MARK: - Untrusted text

/// Text that came from the service and was written by another person: a project name, a display
/// name, an address. It is shown as one plain line, with nothing invisible in it, and a project
/// name that carries an address or a link is not shown at all. The same rules as the public
/// invitation page, applied again here because the app must not trust what it is sent.
enum InvitationText {
    /// What an invited person is told they will get: the project's documents, and its shared
    /// meetings only when the owner has turned meeting sharing on. A guest is handed neither.
    static func whatYouWillSee(role: String, sharesMeetings: Bool = false) -> String {
        if role == "guest" {
            return PublicUICopy.text("You join as a guest. For now the app shows guests no project documents.",
                                     "Entras como invitado. Por ahora la app no muestra documentos del proyecto a los invitados.")
        }
        return sharesMeetings
            ? PublicUICopy.text("You will see the project's summary, tasks, agreements and shared meetings, as text.",
                                "Vas a ver el resumen, las tareas, los acuerdos y las reuniones compartidas del proyecto, como texto.")
            : PublicUICopy.text("You will see the project's summary, tasks and agreements.",
                                "Vas a ver el resumen, las tareas y los acuerdos del proyecto.")
    }

    /// The same, said to the person who invites.
    static func whatTheyWillSee(role: String, sharesMeetings: Bool = false) -> String {
        if role == "guest" {
            return PublicUICopy.text("A guest does not see the project's documents in the app yet. Never the audio or the video.",
                                     "Un invitado todavía no ve los documentos del proyecto en la app. Nunca el audio ni el video.")
        }
        return sharesMeetings
            ? PublicUICopy.text("They will see the project's summary, tasks, agreements and shared meetings, as text. Never the audio or the video.",
                                "Verán el resumen, las tareas, los acuerdos y las reuniones compartidas del proyecto, como texto. Nunca el audio ni el video.")
            : PublicUICopy.text("They will see the project's summary, tasks and agreements. Never the audio or the video.",
                                "Verán el resumen, las tareas y los acuerdos del proyecto. Nunca el audio ni el video.")
    }

    static var earlierMeetingsOption: String {
        PublicUICopy.text("They can also see the earlier meetings", "También puede ver las reuniones anteriores")
    }
    /// What that option really opens: the whole history, not only meetings.
    static func earlierMeetingsDetail(sharesMeetings: Bool) -> String {
        sharesMeetings
            ? PublicUICopy.text("Without this they see what is shared from the day they join. With it, also the shared meetings and project documents from before.",
                                "Sin esto ve lo que se comparte desde el día en que entra. Con esto, también las reuniones compartidas y los documentos del proyecto de antes.")
            : PublicUICopy.text("This project does not share its meetings today. With this option they would see the earlier ones if you turn that on, and they see the project's earlier documents now.",
                                "Hoy este proyecto no comparte sus reuniones. Con esta opción vería las anteriores si lo enciendes, y ve desde ya los documentos anteriores del proyecto.")
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
            return true
        default:
            return false
        }
    }

    /// One visible line: invisible and direction-changing characters become spaces, runs of
    /// whitespace collapse, and the result is capped.
    static func line(_ raw: String?, max: Int = 120) -> String {
        let spaced = String(String.UnicodeScalarView((raw ?? "").unicodeScalars.map { isInvisible($0) ? " " : $0 }))
        let collapsed = spaced.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return String(collapsed.prefix(max))
    }

    /// Whether a name carries an address or a link, looked for with invisible characters removed
    /// and compatibility forms folded, so "ｗｗｗ．" or "ww\u{200D}w." is caught like the plain one.
    static func namesAddressOrLink(_ raw: String) -> Bool {
        let stripped = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !isInvisible($0) }))
        let folded = stripped.precomposedStringWithCompatibilityMapping.lowercased()
        return folded.contains("@") || folded.contains("http") || folded.contains("www.")
    }

    static var genericProject: String { PublicUICopy.text("a project", "un proyecto") }

    static func projectName(_ raw: String?) -> String {
        guard let raw, !namesAddressOrLink(raw) else { return genericProject }
        let clean = line(raw)
        return clean.isEmpty ? genericProject : clean
    }

    /// Who invites: the chosen name when there is a usable one, and always the address beside it,
    /// so a name can never pass for someone else.
    static func inviter(name: String?, email: String?) -> String {
        let address = line(email, max: 254)
        let shownName = name.flatMap { namesAddressOrLink($0) ? nil : line($0, max: 60) } ?? ""
        if address.isEmpty {
            return shownName.isEmpty ? PublicUICopy.text("Someone", "Alguien") : shownName
        }
        return shownName.isEmpty ? address : "\(shownName) (\(address))"
    }

    static func inviter(of invitation: PendingProjectInvitation) -> String {
        inviter(name: invitation.inviterName, email: invitation.inviterEmail)
    }

    /// "Nico (nico@x.cl) te invitó a Atlas".
    static func headline(for invitation: PendingProjectInvitation) -> String {
        let who = inviter(of: invitation)
        let project = projectName(invitation.projectName)
        return PublicUICopy.text("\(who) invited you to \(project)", "\(who) te invitó a \(project)")
    }
}

// MARK: - Outcomes the person must be told about

/// Why an invitation could not be shown or accepted, reduced to what the person can do about it.
enum InvitationFailure: Equatable, Sendable {
    /// The invitation is for an address this session does not hold.
    case otherEmail(signedInAs: String?)
    case expired
    /// Unknown, replaced, removed or already used: the link is dead and only a new one helps.
    case noLongerValid
    case alreadyMember
    /// Removed from the project after the invitation was sent.
    case removedFromProject
    case featureOff
    case rateLimited
    case sessionExpired
    case offline(String)
    case other(String)

    init(_ error: Error, signedInAs email: String?) {
        if let client = error as? ProjectContextClientError {
            switch client {
            case .apiError(let status, let code):
                switch code {
                case "recipient_mismatch": self = .otherEmail(signedInAs: email)
                case "invitation_expired": self = .expired
                case "invalid_invitation", "invitation_revoked", "invitation_already_consumed",
                     "invitation_not_found":
                    self = .noLongerValid
                case "already_member": self = .alreadyMember
                case "membership_revoked": self = .removedFromProject
                case "shared_projects_disabled": self = .featureOff
                case "rate_limited": self = .rateLimited
                default:
                    self = status == 401 ? .sessionExpired : .other(client.localizedDescription)
                }
            case .membershipRevoked:
                self = .removedFromProject
            default:
                self = .other(client.localizedDescription)
            }
        } else if error is URLError {
            self = .offline(error.localizedDescription)
        } else {
            self = .other(error.localizedDescription)
        }
    }

    var title: String {
        switch self {
        case .otherEmail:
            return PublicUICopy.text("This invitation is for another email", "Esta invitación es para otro correo")
        case .expired:
            return PublicUICopy.text("This invitation expired", "Esta invitación venció")
        case .noLongerValid:
            return PublicUICopy.text("This invitation no longer works", "Esta invitación ya no sirve")
        case .alreadyMember:
            return PublicUICopy.text("You are already in this project", "Ya estás en este proyecto")
        case .removedFromProject:
            return PublicUICopy.text("You were removed from this project", "Te quitaron de este proyecto")
        case .featureOff:
            return PublicUICopy.text("Shared projects are not available", "Los proyectos compartidos no están disponibles")
        case .rateLimited:
            return PublicUICopy.text("Too many attempts", "Demasiados intentos")
        case .sessionExpired:
            return PublicUICopy.text("Your session ended", "Tu sesión terminó")
        case .offline:
            return PublicUICopy.text("Could not reach the service", "No se pudo conectar con el servicio")
        case .other:
            return PublicUICopy.text("The invitation could not be opened", "No se pudo abrir la invitación")
        }
    }

    /// What happened and what to do next. Nobody was joined in any of these cases.
    var detail: String {
        switch self {
        case .otherEmail(let email):
            let current = InvitationText.line(email, max: 254)
            let signedIn = current.isEmpty
                ? PublicUICopy.text("You are signed in with a different email.", "Entraste con otro correo.")
                : PublicUICopy.text("You are signed in as \(current).", "Entraste como \(current).")
            return signedIn + " " + PublicUICopy.text(
                "You were not added to the project. Sign in with the invited email, or ask the person who invited you to invite this one.",
                "No te uniste al proyecto. Entra con el correo invitado, o pídele a quien te invitó que invite este correo."
            )
        case .expired:
            return PublicUICopy.text(
                "Invitations last 7 days. Ask the person who invited you to send a new one.",
                "Las invitaciones duran 7 días. Pídele a quien te invitó que te envíe una nueva."
            )
        case .noLongerValid:
            return PublicUICopy.text(
                "It may have been used already, removed, or replaced by a newer one. Ask the person who invited you to send another.",
                "Puede haberse usado ya, haber sido quitada o reemplazada por una más nueva. Pídele a quien te invitó que te envíe otra."
            )
        case .alreadyMember:
            return PublicUICopy.text(
                "There is nothing to accept: this account is already part of it.",
                "No hay nada que aceptar: esta cuenta ya es parte de él."
            )
        case .removedFromProject:
            return PublicUICopy.text(
                "This invitation was sent before that. Ask an admin of the project for a new one.",
                "Esta invitación es anterior a eso. Pídele una nueva a un administrador del proyecto."
            )
        case .featureOff:
            return PublicUICopy.text(
                "This account service has shared projects turned off, so the invitation cannot be used yet. Try again later or ask the person who invited you.",
                "Este servicio de cuentas tiene los proyectos compartidos apagados, así que la invitación todavía no se puede usar. Intenta más tarde o consulta a quien te invitó."
            )
        case .rateLimited:
            return PublicUICopy.text("Wait a few minutes and try again.", "Espera unos minutos e intenta de nuevo.")
        case .sessionExpired:
            return PublicUICopy.text(
                "Sign in again in Settings → Account, then open the invitation link once more.",
                "Vuelve a iniciar sesión en Ajustes → Cuenta y abre de nuevo el enlace de la invitación."
            )
        case .offline(let message):
            return PublicUICopy.text(
                "Check your connection and try again. (\(message))",
                "Revisa tu conexión e intenta de nuevo. (\(message))"
            )
        case .other(let message):
            return PublicUICopy.text("Try again. If it keeps happening, ask for a new invitation. (\(message))",
                                     "Intenta de nuevo. Si sigue pasando, pide una invitación nueva. (\(message))")
        }
    }

    /// Whether trying the same thing again can help.
    var canRetry: Bool {
        switch self {
        case .rateLimited, .offline, .other, .featureOff: return true
        default: return false
        }
    }
}

/// Sentences for the invitation error codes an admin can meet, so nobody is shown "HTTP 409".
enum InvitationErrorCopy {
    static func message(forCode code: String) -> String? {
        switch code {
        case "invitation_not_found":
            return PublicUICopy.text("That invitation no longer exists. Refresh the list.",
                                     "Esa invitación ya no existe. Actualiza la lista.")
        case "invitation_already_consumed":
            return PublicUICopy.text("That invitation was already accepted; the person is now a member.",
                                     "Esa invitación ya fue aceptada; la persona ya es miembro.")
        case "invitation_revoked":
            return PublicUICopy.text("That invitation was removed. Send a new one.",
                                     "Esa invitación fue quitada. Envía una nueva.")
        case "invitation_expired":
            return PublicUICopy.text("That invitation expired. Send it again.", "Esa invitación venció. Reenvíala.")
        case "invalid_invitation":
            return PublicUICopy.text("That invitation no longer works. Ask for a new one.",
                                     "Esa invitación ya no sirve. Pide una nueva.")
        case "recipient_mismatch":
            return PublicUICopy.text("That invitation is for another email. Sign in with the invited email.",
                                     "Esa invitación es para otro correo. Entra con el correo invitado.")
        case "already_member":
            return PublicUICopy.text("You are already in that project.", "Ya estás en ese proyecto.")
        case "insufficient_role":
            return PublicUICopy.text("Only admins of the project can do that.",
                                     "Solo los administradores del proyecto pueden hacer eso.")
        case "insufficient_scope":
            return PublicUICopy.text("Your access to this project is limited, so you cannot invite or resend. Ask the owner.",
                                     "Tu acceso a este proyecto es limitado, así que no puedes invitar ni reenviar. Pídeselo al dueño.")
        case "invalid_target_email":
            return PublicUICopy.text("That email address is not valid.", "Ese correo no es válido.")
        case "invalid_display_name":
            return PublicUICopy.text(
                "That name cannot be used. Use 1 to 60 characters, with no email address or link.",
                "Ese nombre no se puede usar. Usa de 1 a 60 caracteres, sin correos ni enlaces."
            )
        case "invalid_cursor":
            return PublicUICopy.text("The list could not be loaded. Refresh and try again.",
                                     "No se pudo cargar la lista. Actualiza e intenta de nuevo.")
        case "rate_limited":
            return PublicUICopy.text("Too many attempts. Wait a few minutes and try again.",
                                     "Demasiados intentos. Espera unos minutos e intenta de nuevo.")
        case "project_not_found":
            return PublicUICopy.text("This project is not shared on your account yet, or you are not part of it.",
                                     "Este proyecto aún no está compartido en tu cuenta, o no eres parte de él.")
        default:
            return nil
        }
    }
}

// MARK: - The rule: nobody joins without pressing "Unirme"

/// The card a person sees after opening `halle://invite?t=…`.
enum InvitationLinkCardState: Equatable, Sendable {
    /// No session yet. The card says so; after signing in it becomes the same confirm card.
    case needsSignIn
    case loading
    /// Who invites and to what, with the one "Unirme" button.
    case confirm(PendingProjectInvitation)
    case joining(PendingProjectInvitation)
    case joined(PendingProjectInvitation, needsApproval: Bool)
    case failed(InvitationFailure)
}

/// Everything that can happen to that card, and the one thing each event may cause.
///
/// The whole point of this type is the shape of `handle`: the `.accept` effect is produced in
/// exactly one place, for exactly one event, `confirmPressed`, and only while the card is showing
/// the invitation. Arriving by link, signing in, the preview loading or failing, retrying and
/// closing can show things and can ask the service who invites — they can never join anyone. A
/// link opened from a web page therefore cannot put a person inside a project.
struct InvitationLinkFlow: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        /// The link was opened, or the session appeared or changed while the card is up.
        case arrived(signedIn: Bool)
        case previewLoaded(PendingProjectInvitation)
        case previewFailed(InvitationFailure)
        /// The person pressed "Unirme".
        case confirmPressed
        case acceptSucceeded(needsApproval: Bool)
        case acceptFailed(InvitationFailure)
        case retryPressed
    }

    enum Effect: Equatable, Sendable {
        case none
        /// Ask who invites and to what. Reads only.
        case loadPreview(token: String)
        /// Join the project. Only ever the answer to `confirmPressed`.
        case accept(token: String)
    }

    let token: String
    private(set) var state: InvitationLinkCardState = .loading
    /// A damaged link: there is no token, so nothing is ever asked of the service.
    private let dead: Bool

    init(token: String) { self.token = token; dead = false }

    /// The card for a link that was meant as an invitation but cannot be read.
    static func brokenLink() -> InvitationLinkFlow {
        var flow = InvitationLinkFlow(dead: ())
        flow.state = .failed(.noLongerValid)
        return flow
    }

    private init(dead: Void) { token = ""; self.dead = true }

    mutating func handle(_ event: Event) -> Effect {
        guard !dead else { return .none }
        switch event {
        case .arrived(let signedIn):
            // A join in flight or already done is not restarted by the session being re-read.
            if case .joining = state { return .none }
            if case .joined = state { return .none }
            guard signedIn else { state = .needsSignIn; return .none }
            state = .loading
            return .loadPreview(token: token)
        case .previewLoaded(let invitation):
            guard state == .loading else { return .none }
            state = .confirm(invitation)
            return .none
        case .previewFailed(let failure):
            guard state == .loading else { return .none }
            state = .failed(failure)
            return .none
        case .confirmPressed:
            guard case .confirm(let invitation) = state else { return .none }
            state = .joining(invitation)
            return .accept(token: token)
        case .acceptSucceeded(let needsApproval):
            guard case .joining(let invitation) = state else { return .none }
            state = .joined(invitation, needsApproval: needsApproval)
            return .none
        case .acceptFailed(let failure):
            guard case .joining = state else { return .none }
            state = .failed(failure)
            return .none
        case .retryPressed:
            guard case .failed(let failure) = state, failure.canRetry else { return .none }
            state = .loading
            return .loadPreview(token: token)
        }
    }
}

// MARK: - Sent invitations: what an admin reads in the list

enum SentInvitationStatusLabel {
    private static let day: Double = 24 * 60 * 60 * 1000

    /// Rows the list shows. A removed invitation is gone and an accepted one is a member now, so
    /// only those still waiting or run out are listed.
    static func isListed(_ invitation: ProjectSentInvitation, nowMs: Double) -> Bool {
        switch effectiveStatus(invitation, nowMs: nowMs) {
        case .live, .expired: return true
        case .revoked, .consumed, .unknown: return false
        }
    }

    /// The service's status, corrected by this Mac's clock for a list that has been open a while.
    static func effectiveStatus(_ invitation: ProjectSentInvitation, nowMs: Double) -> ProjectInvitationStatus {
        invitation.status == .live && nowMs > invitation.expiresAt ? .expired : invitation.status
    }

    static func text(for invitation: ProjectSentInvitation, nowMs: Double) -> String {
        switch effectiveStatus(invitation, nowMs: nowMs) {
        case .live:
            let days = Int(((invitation.expiresAt - nowMs) / day).rounded(.up))
            if days <= 1 {
                return PublicUICopy.text("Pending · expires in less than a day", "Pendiente · vence en menos de un día")
            }
            return PublicUICopy.text("Pending · expires in \(days) days", "Pendiente · vence en \(days) días")
        case .expired:
            return PublicUICopy.text("Expired", "Vencida")
        case .revoked:
            return PublicUICopy.text("Removed", "Quitada")
        case .consumed:
            return PublicUICopy.text("Accepted", "Aceptada")
        case .unknown:
            return PublicUICopy.text("Unknown state", "Estado desconocido")
        }
    }
}

// MARK: - Invite sheet input

enum InviteEmailsInput {
    struct Parsed: Equatable, Sendable {
        var valid: [String]
        var invalid: [String]
    }

    /// Addresses typed or pasted into one field, separated by commas, semicolons, spaces or new
    /// lines. Lower-cased, de-duplicated in order; anything that is not shaped like an address is
    /// reported back rather than dropped, so the person sees what was not invited.
    static func parse(_ text: String) -> Parsed {
        var valid: [String] = [], invalid: [String] = []
        let separators = CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines)
        for piece in text.components(separatedBy: separators) {
            let candidate = piece.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'")).lowercased()
            guard !candidate.isEmpty else { continue }
            if candidate.range(of: "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", options: .regularExpression) != nil {
                if !valid.contains(candidate) { valid.append(candidate) }
            } else if !invalid.contains(candidate) {
                invalid.append(candidate)
            }
        }
        return Parsed(valid: valid, invalid: invalid)
    }
}

/// What the invite sheet says once an invitation exists. No email is sent yet, so it says so.
enum InviteResultCopy {
    static var created: String {
        PublicUICopy.text("Invitation created. Copy the link and send it to them.",
                          "Invitación creada. Copia el enlace y envíaselo.")
    }
    static var resent: String {
        PublicUICopy.text("New link created; the previous one stopped working. Copy it and send it to them.",
                          "Enlace nuevo creado; el anterior dejó de servir. Cópialo y envíaselo.")
    }
    /// The link when the service gave one; otherwise the code, under a label that says it is a code.
    static func copyable(url: String?, token: String) -> (value: String, label: String) {
        if let url, let parsed = URL(string: url), parsed.scheme == "https", parsed.host != nil {
            return (url, PublicUICopy.text("Copy link", "Copiar enlace"))
        }
        return (token, PublicUICopy.text("Copy code", "Copiar código"))
    }
}
