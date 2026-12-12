import Foundation

// Projects of other people that the signed-in person belongs to ("shared with me").
//
// They are somebody else's data, shown read-only. Nothing here is a `Project`, nothing here touches
// the person's own project directory, its synchronisation queue or the notes folder, and the only
// thing this code asks of the account service is to read: the list of memberships and, for one
// project, the bundle the service hands a member. What is kept on this Mac is one disposable file
// per account, removed on sign-out with the account's other copies.

// MARK: - Models

/// One project the person belongs to and does not own. Its identity is the owner and the project
/// together: a project id means nothing without whose project it is.
struct SharedWithMeProject: Codable, Equatable, Identifiable, Sendable {
    var projectId: String
    var projectName: String
    var ownerUserId: String
    var sharedByEmail: String?
    var sharedByName: String?
    var role: String
    /// `active`, or `pending_approval` while an admin has not let the person in yet.
    var status: String
    var historicalScope: String?
    var cacheGrantVersion: String? = nil

    var id: String { Self.id(ownerUserId: ownerUserId, projectId: projectId) }
    var isWaitingForApproval: Bool { status != "active" }

    static func id(ownerUserId: String, projectId: String) -> String { ownerUserId + "/" + projectId }

    /// The project's name as one plain line. Written by someone else: never markup.
    var displayName: String {
        let name = InvitationText.line(projectName)
        return name.isEmpty ? PublicUICopy.text("Untitled project", "Proyecto sin nombre") : name
    }

    /// "Compartido por Nico (nico@x.cl)".
    var sharedByLine: String {
        let who = InvitationText.inviter(name: sharedByName, email: sharedByEmail)
        return PublicUICopy.text("Shared by \(who)", "Compartido por \(who)")
    }

    var roleLabel: String {
        switch role {
        case "admin": return PublicUICopy.text("Co-admin", "Coadministrador")
        case "guest": return PublicUICopy.text("Guest", "Invitado")
        default: return PublicUICopy.text("Member", "Miembro")
        }
    }
}

/// What the service hands a member for one project. A guest gets no documents at all, so every
/// document is optional here.
struct SharedWithMeBundle: Codable, Equatable, Sendable {
    var contextMarkdown: String?
    var tasksMarkdown: String?
    var decisionsMarkdown: String?
    var projectMarkdown: String?
    var publicationsCount: Int?
    var fetchedAt: Date?

    enum Document: String, CaseIterable, Identifiable, Sendable {
        case context, tasks, decisions, project
        var id: String { rawValue }
        var title: String {
            switch self {
            case .context: return PublicUICopy.text("Context", "Contexto")
            case .tasks: return PublicUICopy.text("Tasks", "Tareas")
            case .decisions: return PublicUICopy.text("Decisions", "Acuerdos")
            case .project: return PublicUICopy.text("Project", "Proyecto")
            }
        }
    }

    func text(_ document: Document) -> String? {
        let raw: String?
        switch document {
        case .context: raw = contextMarkdown
        case .tasks: raw = tasksMarkdown
        case .decisions: raw = decisionsMarkdown
        case .project: raw = projectMarkdown
        }
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return raw
    }

    var documents: [Document] { Document.allCases.filter { text($0) != nil } }
}

/// A meeting the project's owner shared with its members: what the list shows.
struct SharedWithMeMeeting: Codable, Equatable, Identifiable, Sendable {
    var meetingId: String
    var title: String
    var startAt: String?
    var hasSummary: Bool

    var id: String { meetingId }
    var date: Date? { startAt.flatMap(AccountMeeting.date) }
    /// One plain line. Written by someone else: never markup.
    var displayTitle: String {
        let line = InvitationText.line(title)
        return line.isEmpty ? PublicUICopy.text("Untitled meeting", "Reunión sin título") : line
    }
}

struct SharedWithMeMeetingsResponse: Decodable, Sendable {
    var meetings: [SharedWithMeMeeting]

    private struct Row: Decodable {
        var meetingId: String
        var title: String?
        var startAt: String?
        var hasSummary: Bool?
    }
    private struct Skippable: Decodable {
        var row: Row?
        init(from decoder: Decoder) throws { row = try? Row(from: decoder) }
    }
    private enum CodingKeys: String, CodingKey { case meetings }

    init(from decoder: Decoder) throws {
        let rows = try decoder.container(keyedBy: CodingKeys.self).decode([Skippable].self, forKey: .meetings)
        var seen = Set<String>()
        meetings = rows.compactMap(\.row).compactMap { row in
            guard SharedWithMeRules.isPathID(row.meetingId), seen.insert(row.meetingId).inserted else { return nil }
            return SharedWithMeMeeting(meetingId: row.meetingId, title: row.title ?? "", startAt: row.startAt,
                                       hasSummary: row.hasSummary ?? false)
        }
    }
}

/// One shared meeting, read: the owner's summary if there was one, and the transcript. Both are
/// other people's text. It is kept in memory only and never written to this Mac's disk.
struct SharedWithMeMeetingText: Decodable, Equatable, Sendable {
    var meetingId: String
    var title: String?
    var startAt: String?
    var summaryMd: String?
    var transcriptText: String

    var summary: String? {
        guard let summaryMd, !summaryMd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return summaryMd
    }
}

struct SharedWithMeMeetingResponse: Decodable, Sendable {
    var meeting: SharedWithMeMeetingText
}

/// The answers of the two read routes, decoded leniently: an item this build cannot read is
/// skipped, it does not take the list down with it.
struct SharedWithMeMembershipsResponse: Decodable, Sendable {
    var memberships: [SharedWithMeProject]

    private struct Row: Decodable {
        var projectId: String
        var ownerUserId: String
        var projectName: String?
        var sharedByEmail: String?
        var sharedByName: String?
        var role: String?
        var status: String?
        var historicalScope: String?
        var cacheGrantVersion: String?
    }
    private struct Skippable: Decodable {
        var row: Row?
        init(from decoder: Decoder) throws { row = try? Row(from: decoder) }
    }
    private enum CodingKeys: String, CodingKey { case memberships }

    init(from decoder: Decoder) throws {
        let rows = try decoder.container(keyedBy: CodingKeys.self).decode([Skippable].self, forKey: .memberships)
        var seen = Set<String>()
        memberships = rows.compactMap(\.row).compactMap { row in
            guard SharedWithMeRules.isPathID(row.projectId), SharedWithMeRules.isPathID(row.ownerUserId),
                  let status = row.status, status == "active" || status == "pending_approval" else { return nil }
            let project = SharedWithMeProject(
                projectId: row.projectId, projectName: row.projectName ?? "", ownerUserId: row.ownerUserId,
                sharedByEmail: row.sharedByEmail, sharedByName: row.sharedByName,
                role: row.role ?? "member", status: status, historicalScope: row.historicalScope, cacheGrantVersion: row.cacheGrantVersion
            )
            return seen.insert(project.id).inserted ? project : nil
        }
    }
}

enum SharedWithMeRules {
    /// The same shape the client requires of any id it puts in a path.
    static func isPathID(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9._-]{1,128}$", options: .regularExpression) != nil
    }
}

// MARK: - Disposable copy on this Mac

struct SharedWithMeSnapshot: Codable, Equatable, Sendable {
    var projects: [SharedWithMeProject] = []
    var bundles: [String: SharedWithMeBundle] = [:]
    var listedAt: Date?
    /// Titles and dates of the meetings shared in each project. Optional: older files lack it.
    var meetings: [String: [SharedWithMeMeeting]]?
}

/// `<account partition>.shared-with-me.json`, 0600, beside the account's other caches. It holds
/// only what the service already handed over, can be deleted at any moment, and is deleted on
/// sign-out. Nothing reads it to write anywhere else.
struct SharedWithMeCacheStore {
    let file: URL

    init(file: URL) { self.file = file }

    init(root: URL, origin: URL, userId: String) {
        file = root.appendingPathComponent(
            AccountCalendarCache.partition(origin, userId) + ".shared-with-me.json", isDirectory: false
        )
    }

    func load() -> SharedWithMeSnapshot {
        guard let data = try? Data(contentsOf: file),
              let snapshot = try? JSONDecoder().decode(SharedWithMeSnapshot.self, from: data) else { return .init() }
        return snapshot
    }

    func save(_ snapshot: SharedWithMeSnapshot) {
        let manager = FileManager.default
        try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                     attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: file, options: [.atomic])
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func removeAll() { try? FileManager.default.removeItem(at: file) }
}

// MARK: - What can go wrong, said to the person

enum SharedWithMeProblem: Equatable, Sendable {
    case offline
    case busy
    case sessionExpired
    case featureOff
    case other(String)

    init(_ error: Error) {
        if let client = error as? ProjectContextClientError, case .apiError(let status, let code) = client {
            if code == "shared_projects_disabled" { self = .featureOff }
            else if status == 401 { self = .sessionExpired }
            else if status == 429 || status >= 500 { self = .busy }
            else { self = .other(client.localizedDescription) }
        } else if error is URLError {
            self = .offline
        } else {
            self = .other(error.localizedDescription)
        }
    }

    /// Whether what was saved earlier may still be shown, with a notice. Not after the session
    /// ended and not while shared projects are off: then nothing of other people stays on screen.
    var keepsSavedCopy: Bool {
        switch self {
        case .offline, .busy, .other: return true
        case .sessionExpired, .featureOff: return false
        }
    }

    var message: String {
        switch self {
        case .offline:
            return PublicUICopy.text("No connection. Check your network and try again.",
                                     "Sin conexión. Revisa tu red e intenta de nuevo.")
        case .busy:
            return PublicUICopy.text("The service is busy. Try again in a few minutes.",
                                     "El servicio está ocupado. Intenta de nuevo en unos minutos.")
        case .sessionExpired:
            return PublicUICopy.text("Your session ended. Sign in again in Settings → Account to see shared projects.",
                                     "Tu sesión terminó. Vuelve a iniciar sesión en Ajustes → Cuenta para ver los proyectos compartidos.")
        case .featureOff:
            return PublicUICopy.text("Shared projects are turned off on this account service.",
                                     "Los proyectos compartidos están apagados en este servicio de cuentas.")
        case .other(let detail):
            return PublicUICopy.text("Shared projects could not be loaded. Try again. (\(detail))",
                                     "No se pudieron cargar los proyectos compartidos. Intenta de nuevo. (\(detail))")
        }
    }
}

enum SharedWithMeCopy {
    static var sectionTitle: String { PublicUICopy.text("Shared with me", "Compartidos conmigo") }
    static var readOnly: String { PublicUICopy.text("Read only", "Solo lectura") }
    static var waitingBadge: String { PublicUICopy.text("Waiting for approval", "Esperando aprobación") }
    static var loading: String { PublicUICopy.text("Loading…", "Cargando…") }
    static var waitingDetail: String {
        PublicUICopy.text(
            "An admin of the project has to approve you before you can read it. There is nothing else for you to do; it will open here once they do.",
            "Un administrador del proyecto tiene que aprobarte antes de que puedas leerlo. No tienes que hacer nada más; se abrirá aquí cuando lo haga."
        )
    }
    @MainActor
    static func savedCopyNotice(_ problem: SharedWithMeProblem, savedAt: Date?) -> String {
        let when = savedAt.map {
            $0.formatted(.relative(presentation: .named).locale(AppLanguageStore.shared.locale))
        }
        let showing = when.map {
            PublicUICopy.text("Showing what was saved \($0).", "Se muestra lo guardado \($0).")
        } ?? PublicUICopy.text("Showing what was saved earlier.", "Se muestra lo guardado antes.")
        return problem.message + " " + showing
    }
    static func accessRemoved(_ project: SharedWithMeProject) -> String {
        PublicUICopy.text(
            "You no longer have access to \(project.displayName). You were removed from it, or the project no longer exists. Your own projects were not changed. If this is a mistake, ask \(InvitationText.inviter(name: project.sharedByName, email: project.sharedByEmail)) to invite you again.",
            "Ya no tienes acceso a \(project.displayName). Te quitaron del proyecto, o el proyecto ya no existe. Tus proyectos propios no cambiaron. Si es un error, pídele a \(InvitationText.inviter(name: project.sharedByName, email: project.sharedByEmail)) que te invite de nuevo."
        )
    }
    static var noLongerHere: String {
        PublicUICopy.text("This shared project is no longer available to you. Your own projects were not changed.",
                          "Este proyecto compartido ya no está disponible para ti. Tus proyectos propios no cambiaron.")
    }
    static var guestNoDocuments: String {
        PublicUICopy.text(
            "The service gave this account no documents for this project. A guest sees only what an admin shares item by item, and a new member sees what is added from the day they joined.",
            "El servicio no le entregó documentos de este proyecto a esta cuenta. Un invitado ve solo lo que un administrador comparte punto por punto, y un miembro nuevo ve lo que se agrega desde el día en que entró."
        )
    }
    static var meetingsTab: String { PublicUICopy.text("Meetings", "Reuniones") }
    static var noMeetings: String {
        PublicUICopy.text(
            "No meeting is shared with you here. The project's owner decides whether its meetings are shared, and by default you see the ones held since you joined.",
            "Aquí no hay reuniones compartidas contigo. El dueño del proyecto decide si sus reuniones se comparten, y por defecto ves las realizadas desde que entraste."
        )
    }
    static var meetingGone: String {
        PublicUICopy.text("This meeting is no longer shared with you. The project's owner stopped sharing it, or removed its transcript.",
                          "Esta reunión ya no está compartida contigo. El dueño del proyecto dejó de compartirla, o quitó su transcripción.")
    }
    static var summaryHeading: String { PublicUICopy.text("Summary", "Resumen") }
    static var transcriptHeading: String { PublicUICopy.text("Transcript", "Transcripción") }
    static var backToMeetings: String { PublicUICopy.text("All meetings", "Todas las reuniones") }
    static var meetingsReadOnly: String {
        PublicUICopy.text("Text the project's owner shared. Never audio or video.",
                          "Texto que compartió el dueño del proyecto. Nunca audio ni video.")
    }
    static var neverAudio: String {
        PublicUICopy.text("You see the text the service hands a member. Never audio or video.",
                          "Ves el texto que el servicio le entrega a un miembro. Nunca audio ni video.")
    }
}

/// Markdown written by other people, shown as plain lines: headings become headings and nothing
/// else is interpreted, so a link or an image in it is just its characters.
enum SharedMarkdownLines {
    struct Line: Equatable, Identifiable, Sendable {
        enum Kind: Equatable, Sendable { case heading(Int), text, blank }
        var id: Int
        var kind: Kind
        var text: String
    }

    /// A transcript: every line is text, nothing in it is a heading.
    static func plain(_ text: String, limit: Int = 40_000) -> [Line] {
        parse(text, limit: limit, headings: false)
    }

    static func parse(_ markdown: String, limit: Int = 4000, headings: Bool = true) -> [Line] {
        var lines: [Line] = []
        for (index, raw) in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).prefix(limit).enumerated() {
            let clean = String(String.UnicodeScalarView(raw.unicodeScalars.filter {
                $0 == "\t" || !($0.properties.generalCategory == .control || $0.properties.generalCategory == .format)
            }))
            let trimmed = clean.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                lines.append(Line(id: index, kind: .blank, text: ""))
            } else if headings, let hashes = trimmed.range(of: "^#{1,6} +", options: .regularExpression) {
                let level = trimmed[hashes].filter { $0 == "#" }.count
                lines.append(Line(id: index, kind: .heading(level), text: String(trimmed[hashes.upperBound...])))
            } else {
                lines.append(Line(id: index, kind: .text, text: clean))
            }
        }
        return lines
    }
}

// MARK: - The library

/// What the library needs from the rest of the app: who is signed in, and two reads.
@MainActor
struct SharedWithMeServices {
    /// Identifies the session's account, or nil when nobody is signed in or shared projects are off.
    var accountKey: () -> String?
    var store: () -> SharedWithMeCacheStore?
    var list: () async throws -> [SharedWithMeProject]
    var bundle: (SharedWithMeProject) async throws -> SharedWithMeBundle
    var now: () -> Date = { Date() }
    var meetings: (SharedWithMeProject) async throws -> [SharedWithMeMeeting] = { _ in [] }
    var meeting: (SharedWithMeProject, String) async throws -> SharedWithMeMeetingText = { _, _ in
        throw ProjectContextClientError.apiError(status: 404, code: "meeting_not_found")
    }

    static var live: SharedWithMeServices {
        let model = AccountAgendaModel.shared
        func account() throws -> AccountConnection {
            guard let account = model.account else {
                throw ProjectContextClientError.apiError(status: 401, code: "unauthorized")
            }
            return account
        }
        return SharedWithMeServices(
            accountKey: {
                guard let account = model.account, !account.expired, model.sharedProjectsUIEnabled else { return nil }
                return SharedProjectPanelIdentity.sessionKey(account)
            },
            store: {
                model.account.map {
                    SharedWithMeCacheStore(root: model.shareLinkRoot(), origin: $0.origin, userId: $0.credentials.userId)
                }
            },
            list: {
                let account = try account()
                return try await ProjectContextEngineClient.myMemberships(
                    origin: account.origin, bearerToken: account.credentials.token,
                    session: model.contextTransportSession
                )
            },
            bundle: { project in
                let account = try account()
                return try await ProjectContextEngineClient.sharedWithMeBundle(
                    origin: account.origin, bearerToken: account.credentials.token, project: project,
                    session: model.contextTransportSession
                )
            },
            meetings: { project in
                let account = try account()
                return try await ProjectContextEngineClient.sharedWithMeMeetings(
                    origin: account.origin, bearerToken: account.credentials.token, project: project,
                    session: model.contextTransportSession
                )
            },
            meeting: { project, meetingId in
                let account = try account()
                return try await ProjectContextEngineClient.sharedWithMeMeeting(
                    origin: account.origin, bearerToken: account.credentials.token, project: project,
                    meetingId: meetingId, session: model.contextTransportSession
                )
            }
        )
    }
}

@MainActor
@Observable
final class SharedWithMeLibrary {
    static let shared = SharedWithMeLibrary(services: .live)

    enum ListState: Equatable {
        case idle
        case loading
        case current
        /// The list could not be refreshed; what is shown is the saved copy.
        case savedCopy(SharedWithMeProblem)
        case failed(SharedWithMeProblem)
    }

    enum ContentState: Equatable {
        case loading
        case loaded(SharedWithMeBundle)
        case savedCopy(SharedWithMeBundle, SharedWithMeProblem)
        case waitingForApproval
        case failed(SharedWithMeProblem)
    }

    enum MeetingsState: Equatable {
        case loading
        case loaded([SharedWithMeMeeting])
        case savedCopy([SharedWithMeMeeting], SharedWithMeProblem)
        case failed(SharedWithMeProblem)

        var list: [SharedWithMeMeeting] {
            switch self {
            case .loaded(let list), .savedCopy(let list, _): return list
            case .loading, .failed: return []
            }
        }
    }

    enum MeetingTextState: Equatable {
        case loading
        case loaded(SharedWithMeMeetingText)
        /// Read earlier in this run of the app; the service could not be asked again.
        case savedCopy(SharedWithMeMeetingText, SharedWithMeProblem)
        /// No longer shared with this person.
        case gone
        case failed(SharedWithMeProblem)
    }

    /// The meetings shared in each project, by the project's id.
    private(set) var meetings: [String: MeetingsState] = [:]
    /// What was read of one meeting, by `textKey`. In memory only.
    private(set) var meetingTexts: [String: MeetingTextState] = [:]

    static func textKey(_ projectID: String, _ meetingId: String) -> String { projectID + "#" + meetingId }

    private(set) var projects: [SharedWithMeProject] = []
    private(set) var listState: ListState = .idle
    private(set) var content: [String: ContentState] = [:]
    /// Projects the person stopped having access to, until they close the notice.
    private(set) var removed: [SharedWithMeProject] = []
    private(set) var listedAt: Date?

    @ObservationIgnored private let services: SharedWithMeServices
    @ObservationIgnored private var bundles: [String: SharedWithMeBundle] = [:]
    @ObservationIgnored private var loadedFor: String?
    @ObservationIgnored private var refreshVersion = 0
    @ObservationIgnored private var lastRefresh: Date = .distantPast

    init(services: SharedWithMeServices) { self.services = services }

    func project(id: String) -> SharedWithMeProject? { projects.first { $0.id == id } }

    /// Reads the list again. Without `force`, at most once every five minutes per account.
    func refresh(force: Bool = false) async {
        guard let key = adoptAccount() else { return }
        if !force, services.now().timeIntervalSince(lastRefresh) < 300 { return }
        refreshVersion += 1
        let request = refreshVersion
        if projects.isEmpty { listState = .loading }
        do {
            let listed = try await services.list()
            guard stillOn(key), request == refreshVersion else { return }
            // Only a list the service actually answered may take a project away.
            let gone = projects.filter { old in !listed.contains { $0.id == old.id } }
            for project in gone { forget(project, notify: true) }
            // A narrower grant can keep the same project ID. Discard its previous contents
            // before showing the new membership, including offline titles and open transcripts.
            for current in listed {
                if let previous = project(id: current.id), previous != current {
                    forget(previous, notify: false)
                }
            }
            projects = listed
            listedAt = services.now()
            lastRefresh = services.now()   // only an answered read counts; a failed one is tried again
            listState = .current
            for project in listed {
                if project.isWaitingForApproval {
                    forget(project, notify: false)
                    content[project.id] = .waitingForApproval
                }
                else if content[project.id] == .waitingForApproval { content[project.id] = nil }
            }
            persist()
        } catch {
            guard stillOn(key), request == refreshVersion else { return }
            lastRefresh = .distantPast
            let problem = SharedWithMeProblem(error)
            if problem.keepsSavedCopy, !projects.isEmpty {
                listState = .savedCopy(problem)
            } else {
                if !problem.keepsSavedCopy { dropEverything() }
                listState = .failed(problem)
            }
        }
    }

    /// Reads one project's documents. Shows the saved copy at once when there is one.
    func open(_ id: String) async {
        guard let key = adoptAccount(), let project = project(id: id) else { return }
        if project.isWaitingForApproval { content[id] = .waitingForApproval; return }
        if case .loaded = content[id] {} else if bundles[id] == nil { content[id] = .loading }
        do {
            var bundle = try await services.bundle(project)
            guard stillOn(key), self.project(id: id) == project else { return }
            bundle.fetchedAt = services.now()
            bundles[id] = bundle
            content[id] = .loaded(bundle)
            persist()
        } catch {
            guard stillOn(key), self.project(id: id) == project else { return }
            switch SharedWithMeAccessChange(error) {
            case .removed:
                forget(project, notify: true)
                projects.removeAll { $0.id == id }
                persist()
            case .waitingForApproval:
                if let index = projects.firstIndex(where: { $0.id == id }) { projects[index].status = "pending_approval" }
                forget(project, notify: false)
                content[id] = .waitingForApproval
                persist()
            case nil:
                let problem = SharedWithMeProblem(error)
                if problem.keepsSavedCopy, let saved = bundles[id] {
                    content[id] = .savedCopy(saved, problem)
                } else {
                    if !problem.keepsSavedCopy { dropEverything(); listState = .failed(problem) }
                    else { content[id] = .failed(problem) }
                }
            }
        }
    }

    /// Reads which meetings of one project are shared with the person. A guest is shared none.
    func openMeetings(_ id: String) async {
        guard let key = adoptAccount(), let project = project(id: id),
              !project.isWaitingForApproval, project.role != "guest" else { return }
        let saved = meetings[id]?.list ?? []
        if meetings[id] == nil { meetings[id] = .loading }
        do {
            let listed = try await services.meetings(project)
            guard stillOn(key), self.project(id: id) == project else { return }
            // Only a list the service answered takes a meeting away, with whatever was read of it.
            for old in saved where !listed.contains(where: { $0.meetingId == old.meetingId }) {
                meetingTexts[Self.textKey(id, old.meetingId)] = nil
            }
            meetings[id] = .loaded(listed)
            persist()
        } catch {
            guard stillOn(key), self.project(id: id) == project else { return }
            if accessChanged(error, project: project) { return }
            let problem = SharedWithMeProblem(error)
            if !problem.keepsSavedCopy { dropEverything(); listState = .failed(problem) }
            else if saved.isEmpty { meetings[id] = .failed(problem) }
            else { meetings[id] = .savedCopy(saved, problem) }
        }
    }

    /// Reads one shared meeting: its summary, if there is one, and its transcript.
    func readMeeting(_ id: String, meetingId: String) async {
        guard let key = adoptAccount(), let project = project(id: id), project.role != "guest", !project.isWaitingForApproval else { return }
        let textKey = Self.textKey(id, meetingId)
        let wasListed = meetings[id]?.list.contains { $0.meetingId == meetingId } == true
        var earlier: SharedWithMeMeetingText?
        switch meetingTexts[textKey] {
        case .loaded(let text), .savedCopy(let text, _): earlier = text
        default: meetingTexts[textKey] = .loading
        }
        do {
            let text = try await services.meeting(project, meetingId)
            guard stillOn(key), self.project(id: id) == project,
                  !wasListed || meetings[id]?.list.contains(where: { $0.meetingId == meetingId }) == true else { return }
            meetingTexts[textKey] = .loaded(text)
        } catch {
            guard stillOn(key), self.project(id: id) == project,
                  !wasListed || meetings[id]?.list.contains(where: { $0.meetingId == meetingId }) == true else { return }
            if accessChanged(error, project: project) { return }
            if let client = error as? ProjectContextClientError, case .apiError(404, _) = client {
                // The owner stopped sharing it: nothing of it stays, here or in the list.
                meetingTexts[textKey] = .gone
                if let list = meetings[id]?.list {
                    meetings[id] = .loaded(list.filter { $0.meetingId != meetingId })
                    persist()
                }
                return
            }
            let problem = SharedWithMeProblem(error)
            if !problem.keepsSavedCopy { dropEverything(); listState = .failed(problem) }
            else if let earlier { meetingTexts[textKey] = .savedCopy(earlier, problem) }
            else { meetingTexts[textKey] = .failed(problem) }
        }
    }

    /// A refused read that says the person's place in the project changed. True when it did.
    private func accessChanged(_ error: Error, project: SharedWithMeProject) -> Bool {
        switch SharedWithMeAccessChange(error) {
        case .removed:
            forget(project, notify: true)
            projects.removeAll { $0.id == project.id }
            persist()
            return true
        case .waitingForApproval:
            if let index = projects.firstIndex(where: { $0.id == project.id }) { projects[index].status = "pending_approval" }
            forget(project, notify: false)
            content[project.id] = .waitingForApproval
            persist()
            return true
        case nil:
            return false
        }
    }

    /// A revocation or changed grant can arrive via sync before the next list refresh.
    func invalidate(projectId: String, accountKey: String) {
        guard services.accountKey() == accountKey, adoptAccount() == accountKey else { return }
        refreshVersion += 1
        lastRefresh = .distantPast
        for project in projects where project.projectId.caseInsensitiveCompare(projectId) == .orderedSame {
            forget(project, notify: false)
        }
        projects.removeAll { $0.projectId.caseInsensitiveCompare(projectId) == .orderedSame }
        persist()
    }

    func dismissRemoved(_ project: SharedWithMeProject) { removed.removeAll { $0.id == project.id } }

    // MARK: Private

    /// Makes the library belong to the signed-in account, loading its saved copy; nil (and nothing
    /// kept in memory) when nobody is signed in or shared projects are off.
    private func adoptAccount() -> String? {
        guard let key = services.accountKey() else {
            clearMemory(); removed = []; listState = .idle; loadedFor = nil
            return nil
        }
        if loadedFor != key {
            clearMemory(); removed = []; listState = .idle
            loadedFor = key
            lastRefresh = .distantPast
            if let snapshot = services.store()?.load() {
                projects = snapshot.projects
                bundles = snapshot.bundles.filter { entry in snapshot.projects.contains { $0.id == entry.key } }
                listedAt = snapshot.listedAt
                for (id, list) in snapshot.meetings ?? [:] where snapshot.projects.contains(where: { $0.id == id && !$0.isWaitingForApproval && $0.role != "guest" }) {
                    meetings[id] = .loaded(list)
                }
                for project in projects {
                    if project.isWaitingForApproval { content[project.id] = .waitingForApproval }
                    else if let bundle = bundles[project.id] { content[project.id] = .loaded(bundle) }
                }
            }
        }
        return key
    }

    /// Whether an answer that was asked for as `key` may still be used: the library is on that
    /// account and so is the session right now. An answer for an account the person has since left
    /// is dropped before it can be shown, or written into another account's file.
    private func stillOn(_ key: String) -> Bool {
        guard loadedFor == key else { return false }
        guard services.accountKey() == key else {
            clearMemory(); removed = []; listState = .idle; loadedFor = nil
            return false
        }
        return true
    }

    private func forget(_ project: SharedWithMeProject, notify: Bool) {
        bundles[project.id] = nil
        content[project.id] = nil
        meetings[project.id] = nil
        for key in meetingTexts.keys where key.hasPrefix(project.id + "#") { meetingTexts[key] = nil }
        if notify, !removed.contains(where: { $0.id == project.id }) { removed.append(project) }
    }

    private func clearMemory() {
        refreshVersion += 1
        projects = []; bundles = [:]; content = [:]; listedAt = nil; meetings = [:]; meetingTexts = [:]
    }

    /// The session ended or shared projects are off: nothing of other people stays, in memory or
    /// in this account's file.
    private func dropEverything() {
        clearMemory()
        currentStore()?.removeAll()
    }

    private func persist() {
        let lists = meetings.compactMapValues { state -> [SharedWithMeMeeting]? in
            if case .loaded(let list) = state { return list }
            if case .savedCopy(let list, _) = state { return list }
            return nil
        }
        currentStore()?.save(SharedWithMeSnapshot(projects: projects, bundles: bundles, listedAt: listedAt,
                                                  meetings: lists.isEmpty ? nil : lists))
    }

    /// The file of the account this library is holding, and only while the session is that account.
    private func currentStore() -> SharedWithMeCacheStore? {
        guard let loadedFor, services.accountKey() == loadedFor else { return nil }
        return services.store()
    }
}

/// What a refused read of one project says about the person's place in it.
enum SharedWithMeAccessChange: Equatable {
    case removed
    case waitingForApproval

    init?(_ error: Error) {
        guard let client = error as? ProjectContextClientError else { return nil }
        switch client {
        case .membershipRevoked:
            self = .removed
        case .apiError(let status, let code):
            if code == "membership_pending_approval" { self = .waitingForApproval }
            else if code == "membership_revoked" || (status == 404 && (code == "project_not_found" || code == "not_found")) {
                self = .removed
            } else { return nil }
        default:
            return nil
        }
    }
}
