import AppKit
import SwiftUI

// ADR 0013 item 7: what a person sees of project invitations on the Mac. The rules these views
// follow live in ProjectInvitations.swift; nothing here joins a project except in answer to a
// press of "Unirme".

// MARK: - Opening halle://invite

/// What the link card needs from the rest of the app. Injected so the rule "opening a link never
/// joins" is tested against the same driver the window uses.
@MainActor
struct InvitationLinkServices {
    var isSignedIn: () -> Bool
    var signedInEmail: () -> String?
    var preview: (String) async throws -> PendingProjectInvitation
    var accept: (String) async throws -> AcceptInvitationResponse
    var joined: (AcceptInvitationResponse) -> Void = { _ in }
    var openProject: (AcceptInvitationResponse) -> Void = { _ in }

    static var live: InvitationLinkServices {
        let model = AccountAgendaModel.shared
        func account() throws -> AccountConnection {
            guard let account = model.account else {
                throw ProjectContextClientError.apiError(status: 401, code: "unauthorized")
            }
            return account
        }
        return InvitationLinkServices(
            isSignedIn: { model.account != nil },
            signedInEmail: { model.account?.credentials.email },
            preview: { token in
                let account = try account()
                return try await ProjectContextEngineClient.previewInvitation(
                    origin: account.origin, bearerToken: account.credentials.token, token: token,
                    session: model.contextTransportSession
                )
            },
            accept: { token in
                let account = try account()
                return try await ProjectContextEngineClient.acceptInvitation(
                    origin: account.origin, bearerToken: account.credentials.token, token: token,
                    session: model.contextTransportSession
                )
            },
            joined: { _ in
                Task {
                    await ProjectInvitationsCenter.shared.refresh(force: true)
                    await SharedWithMeLibrary.shared.refresh(force: true)
                }
            },
            openProject: { result in
                Task {
                    await SharedWithMeLibrary.shared.showAfterJoining(ownerUserId: result.ownerUserId,
                                                                      projectId: result.projectId)
                }
            }
        )
    }
}

/// Runs `InvitationLinkFlow`: it does what the flow's effects say and nothing else. The only call
/// to `accept` is in the `.accept` branch, which the flow produces only for a press of "Unirme".
@MainActor
@Observable
final class InvitationLinkModel {
    private(set) var flow: InvitationLinkFlow
    private(set) var joinedResult: AcceptInvitationResponse?
    @ObservationIgnored private let services: InvitationLinkServices
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var joinedEmail: String?
    @ObservationIgnored private var didOpenJoinedProject = false
    /// The request in flight, so a test can wait for it.
    @ObservationIgnored private(set) var work: Task<Void, Never>?

    var state: InvitationLinkCardState { flow.state }

    init(flow: InvitationLinkFlow, services: InvitationLinkServices) {
        self.flow = flow
        self.services = services
    }

    /// The link was opened, or the session changed while the card is up.
    func arrive() { run(flow.handle(.arrived(signedIn: services.isSignedIn()))) }
    /// The person pressed "Unirme".
    func confirm() { run(flow.handle(.confirmPressed)) }
    func retry() { run(flow.handle(.retryPressed)) }

    /// Focuses the joined project once, from "Open project", provided the same account is still signed in.
    func openJoinedProjectIfNeeded() {
        guard !didOpenJoinedProject, let result = joinedResult, services.isSignedIn(),
              services.signedInEmail()?.lowercased() == joinedEmail else { return }
        didOpenJoinedProject = true
        services.openProject(result)
    }

    private func run(_ effect: InvitationLinkFlow.Effect) {
        switch effect {
        case .none:
            return
        case .loadPreview(let token):
            generation += 1
            let mine = generation
            // Whether shared projects are on is the account service's answer to this very request
            // (403 shared_projects_disabled), not this Mac's copy of it: an app launched by the
            // link has not read the account's features yet and would wrongly say they are off.
            work = Task { [services] in
                do {
                    let invitation = try await services.preview(token)
                    guard mine == self.generation else { return }
                    _ = self.flow.handle(.previewLoaded(invitation))
                } catch {
                    guard mine == self.generation else { return }
                    _ = self.flow.handle(.previewFailed(InvitationFailure(error, signedInAs: services.signedInEmail())))
                }
            }
        case .accept(let token):
            work = Task { [services] in
                do {
                    let result = try await services.accept(token)
                    self.joinedResult = result
                    self.joinedEmail = services.signedInEmail()?.lowercased()
                    self.didOpenJoinedProject = false
                    _ = self.flow.handle(.acceptSucceeded(needsApproval: result.status == .pendingApproval))
                    services.joined(result)
                } catch {
                    _ = self.flow.handle(.acceptFailed(InvitationFailure(error, signedInAs: services.signedInEmail())))
                }
            }
        }
    }
}

/// The window an invitation link opens. Showing it never joins anything.
@MainActor
final class InvitationLinkWindowController: NSWindowController, NSWindowDelegate {
    static let shared = InvitationLinkWindowController()
    private var activeModel: InvitationLinkModel?

    private init() { super.init(window: nil) }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(token: String) { present(InvitationLinkFlow(token: token)) }

    /// For a link that was meant as an invitation but is damaged.
    func showBrokenLink() { present(.brokenLink()) }

    private func present(_ flow: InvitationLinkFlow) {
        let model = InvitationLinkModel(flow: flow, services: .live)
        activeModel = model
        let root = InvitationLinkCard(
            model: model,
            openProject: { [weak self, weak model] in
                model?.openJoinedProjectIfNeeded()
                self?.close()
            },
            close: { [weak self] in self?.close() }
        )
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 300),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        window?.delegate = self
        window?.title = PublicUICopy.text("Project invitation", "Invitación a un proyecto")
        window?.contentView = NSHostingView(rootView: root)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Closing only closes: the project opens from "Open project", never as a
    /// side effect of "Close" or the window's close button.
    func windowWillClose(_ notification: Notification) {
        activeModel = nil
    }
}

struct InvitationLinkCard: View {
    let model: InvitationLinkModel
    var openProject: (() -> Void)? = nil
    let close: () -> Void
    @State private var accountModel = AccountAgendaModel.shared

    /// Changes when the person signs in or switches account.
    private var sessionKey: String { accountModel.account.map(SharedProjectPanelIdentity.sessionKey) ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch model.state {
            case .needsSignIn:
                header("person.crop.circle.badge.questionmark",
                       PublicUICopy.text("You were invited to an Imba Context project", "Te invitaron a un proyecto de Imba Context"))
                Text(PublicUICopy.text(
                    "Sign in with the email that received the invitation. Then you will see here who invites you, and you decide whether to join.",
                    "Inicia sesión con el correo al que llegó la invitación. Después verás aquí quién te invita y tú decides si te unes."
                ))
                .foregroundStyle(Grafito.muted)
                buttons {
                    Button(PublicUICopy.text("Sign in", "Iniciar sesión")) { openAccountSettings() }
                        .buttonStyle(GrafitoAction())
                }
            case .loading:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(PublicUICopy.text("Looking up the invitation…", "Buscando la invitación…"))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .confirm(let invitation):
                invitationSummary(invitation)
                buttons {
                    Button(PublicUICopy.text("Join", "Unirme")) { model.confirm() }
                        .buttonStyle(GrafitoAction())
                }
            case .joining(let invitation):
                invitationSummary(invitation)
                buttons {
                    ProgressView().controlSize(.small)
                    Button(PublicUICopy.text("Join", "Unirme")) {}
                        .buttonStyle(GrafitoAction())
                        .disabled(true)
                }
            case .joined(let invitation, let needsApproval):
                let project = InvitationText.projectName(invitation.projectName)
                if needsApproval {
                    header("clock.badge.checkmark",
                           PublicUICopy.text("Request sent", "Solicitud enviada"))
                    Text(verbatim: PublicUICopy.text(
                        "An admin of \(project) has to approve you before you can see it. There is nothing else for you to do.",
                        "Un administrador de \(project) tiene que aprobarte antes de que puedas verlo. No tienes que hacer nada más."
                    ))
                    .foregroundStyle(Grafito.muted)
                    buttons {
                        Button(PublicUICopy.text("Close", "Cerrar")) { close() }
                            .buttonStyle(GrafitoAction())
                    }
                } else {
                    header("checkmark.circle.fill",
                           PublicUICopy.text("You joined \(project)", "Te uniste a \(project)"))
                    Text(PublicUICopy.text("You are now part of the project. You will find it in Projects, under Shared with me.",
                                           "Ya eres parte del proyecto. Lo encuentras en Proyectos, en Compartidos conmigo."))
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(Grafito.muted)
                    buttons {
                        Button(PublicUICopy.text("Close", "Cerrar")) { close() }
                            .buttonStyle(GrafitoAction(primary: false))
                        Button(PublicUICopy.text("Open project", "Abrir proyecto")) {
                            if let openProject { openProject() }
                            else {
                                model.openJoinedProjectIfNeeded()
                                close()
                            }
                        }
                        .buttonStyle(GrafitoAction())
                    }
                }
            case .failed(let failure):
                header("exclamationmark.triangle", failure.title)
                Text(verbatim: failure.detail)
                    .foregroundStyle(Grafito.muted)
                    .fixedSize(horizontal: false, vertical: true)
                buttons {
                    if failure.canRetry {
                        Button(PublicUICopy.text("Try again", "Reintentar")) { model.retry() }
                            .buttonStyle(GrafitoAction(primary: false))
                    }
                    if failure.needsAccountSettings {
                        Button(PublicUICopy.text("Open Account", "Abrir Cuenta")) { openAccountSettings() }
                            .buttonStyle(GrafitoAction())
                    }
                    Button(PublicUICopy.text("Close", "Cerrar")) { close() }
                        .buttonStyle(GrafitoAction(primary: !failure.needsAccountSettings))
                }
            }
        }
        .padding(22)
        .frame(width: 460, alignment: .leading)
        .frame(minHeight: 220, alignment: .topLeading)
        .background(Grafito.background)
        .grafitoPanel()
        .task(id: sessionKey) { model.arrive() }
    }

    private func header(_ symbol: String, _ title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).font(.title2).foregroundStyle(Grafito.muted)
            Text(verbatim: title).font(Grafito.font(20, .medium))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func invitationSummary(_ invitation: PendingProjectInvitation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            header("person.2.fill", InvitationText.headline(for: invitation))
            Text(verbatim: PublicUICopy.text(
                "Invitation for \(InvitationText.line(invitation.targetEmail, max: 254)).",
                "Invitación para \(InvitationText.line(invitation.targetEmail, max: 254))."
            ))
            .foregroundStyle(Grafito.muted)
            Text(verbatim: InvitationText.whatYouWillSee(role: invitation.role, sharesMeetings: invitation.sharesMeetings == true) + " " + PublicUICopy.text(
                "You only join if you press Join.", "Solo te unes si presionas Unirme."
            ))
            .font(Grafito.font(14))
            .foregroundStyle(Grafito.muted)
            .fixedSize(horizontal: false, vertical: true)
            if invitation.requiresApproval {
                Text(PublicUICopy.text("An admin will have to approve you after you join.",
                                       "Un administrador tendrá que aprobarte después de unirte."))
                    .font(Grafito.font(14))
                    .foregroundStyle(Grafito.muted)
            }
        }
    }

    private func buttons<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack { Spacer(minLength: 0); HStack { Spacer(); content() } }
    }

    private func openAccountSettings() {
        SettingsWindowController.shared.show(section: .account)
    }
}

extension InvitationFailure {
    /// Whether the way out is the Account pane: another email, or a session that ended.
    var needsAccountSettings: Bool {
        switch self {
        case .otherEmail, .sessionExpired: return true
        default: return false
        }
    }
}

// MARK: - Pending invitations of the signed-in person

/// Invitations waiting for the signed-in person, checked when they enter. "Ahora no" hides one
/// until the app is opened again; it stays pending on the service.
@MainActor
@Observable
final class ProjectInvitationsCenter {
    static let shared = ProjectInvitationsCenter()

    enum Notice: Equatable {
        case joined(project: String, needsApproval: Bool)
        case failed(InvitationFailure)
        /// The check itself did not work; the person may have invitations they cannot see.
        case checkFailed(InvitationFailure)
    }

    private(set) var pending: [PendingProjectInvitation] = []
    private(set) var notice: Notice?
    private(set) var joiningID: String?
    @ObservationIgnored private var setAside: Set<String> = []
    @ObservationIgnored private var loadedFor: String?
    @ObservationIgnored private var lastCheck: Date = .distantPast
    @ObservationIgnored private let accountModel = AccountAgendaModel.shared

    var visible: [PendingProjectInvitation] { pending.filter { !setAside.contains($0.invitationId) } }

    /// Asks the service again. Without `force`, at most once every five minutes per account.
    func refresh(force: Bool = false) async {
        guard let account = accountModel.account, accountModel.sharedProjectsUIEnabled else {
            pending = []; loadedFor = nil
            return
        }
        let key = SharedProjectPanelIdentity.sessionKey(account)
        if loadedFor != key { pending = []; notice = nil; setAside = [] }
        else if !force, Date().timeIntervalSince(lastCheck) < 300 { return }
        loadedFor = key
        lastCheck = Date()
        do {
            let found = try await ProjectContextEngineClient.pendingInvitations(
                origin: account.origin, bearerToken: account.credentials.token,
                session: accountModel.contextTransportSession
            )
            guard loadedFor == key, accountModel.account == account else { return }
            pending = found
            if case .checkFailed = notice { notice = nil }
        } catch {
            guard loadedFor == key, accountModel.account == account else { return }
            let failure = InvitationFailure(error, signedInAs: account.credentials.email)
            // The account service has the feature off: there is nothing to check and nothing the
            // person can do, so the shared-project screens say it, not a banner on every launch.
            if failure == .featureOff { pending = []; return }
            notice = .checkFailed(failure)
        }
    }

    /// The person pressed "Unirme" on a pending invitation.
    func join(_ invitation: PendingProjectInvitation) async {
        guard joiningID == nil, let account = accountModel.account, loadedFor == SharedProjectPanelIdentity.sessionKey(account) else { return }
        joiningID = invitation.invitationId
        defer { joiningID = nil }
        do {
            let result = try await ProjectContextEngineClient.acceptInvitation(
                origin: account.origin, bearerToken: account.credentials.token,
                invitationId: invitation.invitationId, session: accountModel.contextTransportSession
            )
            guard accountModel.account == account else { return }
            pending.removeAll { $0.invitationId == invitation.invitationId }
            notice = .joined(project: InvitationText.projectName(invitation.projectName),
                             needsApproval: result.status == .pendingApproval)
            await SharedWithMeLibrary.shared.showAfterJoining(ownerUserId: result.ownerUserId,
                                                              projectId: result.projectId)
        } catch {
            guard accountModel.account == account else { return }
            let failure = InvitationFailure(error, signedInAs: account.credentials.email)
            // An invitation that can no longer be accepted leaves the list; one that failed for a
            // passing reason stays so it can be tried again.
            if !failure.canRetry { pending.removeAll { $0.invitationId == invitation.invitationId } }
            notice = .failed(failure)
        }
    }

    func notNow(_ invitation: PendingProjectInvitation) { setAside.insert(invitation.invitationId) }
    func dismissNotice() { notice = nil }
}

/// The card at the top of the workspace when someone invited the signed-in person.
struct PendingInvitationsBanner: View {
    @State private var accountModel = AccountAgendaModel.shared
    @State private var center = ProjectInvitationsCenter.shared

    private var enabled: Bool { accountModel.sharedProjectsUIEnabled && accountModel.account != nil }
    private var sessionKey: String {
        enabled ? accountModel.account.map(SharedProjectPanelIdentity.sessionKey) ?? "" : ""
    }

    var body: some View {
        VStack(spacing: 0) {
            if enabled {
                if let notice = center.notice { noticeRow(notice) }
                ForEach(center.visible.prefix(3)) { invitation in row(invitation) }
                if center.visible.count > 3 {
                    Text(PublicUICopy.text("And \(center.visible.count - 3) more invitations.",
                                           "Y \(center.visible.count - 3) invitaciones más."))
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.bottom, 8)
                        .background(.regularMaterial)
                }
            }
        }
        .task(id: sessionKey) {
            await center.refresh(force: true)
            await SharedWithMeLibrary.shared.refresh(force: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task {
                await center.refresh()
                await SharedWithMeLibrary.shared.refresh()
            }
        }
    }

    private func row(_ invitation: PendingProjectInvitation) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "person.2.fill").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: InvitationText.headline(for: invitation))
                if invitation.requiresApproval {
                    Text(PublicUICopy.text("An admin will have to approve you after you join.",
                                           "Un administrador tendrá que aprobarte después de unirte."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if center.joiningID == invitation.invitationId { ProgressView().controlSize(.small) }
            Button(PublicUICopy.text("Join", "Unirme")) { Task { await center.join(invitation) } }
                .buttonStyle(.borderedProminent)
            Button(PublicUICopy.text("Not now", "Ahora no")) { center.notNow(invitation) }
        }
        .disabled(center.joiningID != nil)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    @ViewBuilder
    private func noticeRow(_ notice: ProjectInvitationsCenter.Notice) -> some View {
        HStack(alignment: .top, spacing: 10) {
            switch notice {
            case .joined(let project, let needsApproval):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(verbatim: needsApproval
                    ? PublicUICopy.text("Request sent: an admin of \(project) has to approve you.",
                                        "Solicitud enviada: un administrador de \(project) tiene que aprobarte.")
                    : PublicUICopy.text("You joined \(project).", "Te uniste a \(project)."))
            case .failed(let failure):
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: failure.title)
                    Text(verbatim: failure.detail).font(.caption).foregroundStyle(.secondary)
                }
            case .checkFailed(let failure):
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(PublicUICopy.text("Could not check whether you have project invitations",
                                           "No se pudo revisar si tienes invitaciones a proyectos"))
                    Text(verbatim: failure.detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if case .checkFailed = notice {
                Button(PublicUICopy.text("Try again", "Reintentar")) { Task { await center.refresh(force: true) } }
            }
            Button(PublicUICopy.text("Close", "Cerrar")) { center.dismissNotice() }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }
}

// MARK: - Inviting, and the invitations already sent

/// One address's result after pressing "Invitar".
struct InviteOutcome: Identifiable, Equatable {
    var email: String
    /// What to copy and the button's label, when the invitation was created.
    var copyValue: String?
    var copyLabel: String?
    var error: String?
    var id: String { email }
}

/// Invite people to a project and see the invitations already sent. Shown to project admins inside
/// the shared-project panel, which is itself behind the shared-projects condition.
@MainActor
struct ProjectInvitationsSection: View {
    var suggestedAddresses: [String] = []
    var localProject: Project?
    var excludedAddresses: Set<String> = []
    @State private var team = TeamChoice()
    let projectAccountID: String
    let ownerUserId: String?

    @State private var accountModel = AccountAgendaModel.shared

    @State private var emailsText = ""
    @State private var nameText = ""
    /// nil until the service answers; then whether a name is already saved.
    @State private var hasDisplayName: Bool?
    @State private var role: SharedProjectRole = .member
    @State private var scope: SharedProjectHistoricalScope = .fromJoin
    @State private var explicitIDsText = ""
    @State private var requiresApproval = false

    @State private var outcomes: [InviteOutcome] = []
    @State private var sent: [ProjectSentInvitation] = []
    @State private var resentLink: (id: String, value: String, label: String)?
    @State private var busy = false
    @State private var rowBusy: String?
    @State private var inviteError: String?
    @State private var listError: String?
    @State private var copied: String?
    /// The invitation waiting for the person to confirm its removal.
    @State private var pendingRemoval: ProjectSentInvitation?
    @FocusState private var emailFieldFocused: Bool

    /// The project's name for the removal confirmation, never its raw account id:
    /// the local project when there is one, then the synced record, then a generic phrase.
    private var displayProjectName: String {
        if let name = localProject?.name { return InvitationText.projectName(name) }
        let sync = accountModel.projectSyncState
        if let name = sync.records.first(where: { $0.id == projectAccountID })?.name {
            return InvitationText.projectName(name)
        }
        if let slug = sync.pairs.first(where: { $0.accountId == projectAccountID })?.localSlug,
           let local = AliasStore.shared.projects.first(where: { $0.id == slug }) {
            return InvitationText.projectName(local.name)
        }
        return InvitationText.projectName(nil)
    }

    /// Whether this project's owner — the person inviting, when they own it — shares its meetings.
    private var sharesMeetings: Bool { accountModel.meetingSharing.state(for: projectAccountID) != nil }
    private var parsed: InviteEmailsInput.Parsed { InviteEmailsInput.parse(([emailsText] + team.selected.sorted()).joined(separator: ", ")) }
    private var asksName: Bool { hasDisplayName == false }
    private var canInvite: Bool {
        !busy && !parsed.valid.isEmpty && parsed.invalid.isEmpty
            && (!asksName || !nameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            inviteBox
            if !sent.isEmpty || listError != nil { sentBox }
        }
        .task(id: "\(projectAccountID)|\(accountModel.account?.credentials.userId ?? "")") {
            outcomes = []; resentLink = nil; inviteError = nil; pendingRemoval = nil
            await loadDisplayName()
            await loadSent()
        }
        .confirmationDialog(
            pendingRemoval.map { invitation in
                let email = InvitationText.line(invitation.targetEmail, max: 254)
                return PublicUICopy.text("Remove the invitation for \(email) to \(displayProjectName)?",
                                         "¿Quitar la invitación de \(email) a \(displayProjectName)?")
            } ?? "",
            isPresented: Binding(get: { pendingRemoval != nil },
                                 set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { invitation in
            Button(PublicUICopy.text("Remove invitation", "Quitar invitación"), role: .destructive) {
                pendingRemoval = nil
                Task { await remove(invitation) }
            }
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) { pendingRemoval = nil }
        } message: { _ in
            Text(PublicUICopy.text("Their invitation link stops working.",
                                   "Su enlace de invitación deja de funcionar."))
        }
    }

    private var inviteBox: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(PublicUICopy.text("Who would you like to invite?", "¿A quién quieres invitar?"))
                .font(Grafito.font(20, .medium))
            if let localProject {
                TeamPicker(name: localProject.name, aliases: localProject.aliases.map(\.text).joined(separator: "\n"),
                           projectID: localProject.id, saved: suggestedAddresses,
                           excluded: excludedAddresses.union(sent.filter { $0.status == .live || $0.status == .revoked }.map { $0.targetEmail.lowercased() }),
                           choice: $team)
                    .disabled(busy)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: InvitationText.whatTheyWillSee(role: role.rawValue, sharesMeetings: sharesMeetings))
                .font(Grafito.font(13)).foregroundStyle(Grafito.muted)
                .fixedSize(horizontal: false, vertical: true)
                if role != .guest && scope != .explicitSubset {
                    // The same field as "History scope" under Options, said plainly.
                    Toggle(InvitationText.earlierMeetingsOption, isOn: Binding(
                        get: { scope == .fullProject },
                        set: { scope = $0 ? .fullProject : .fromJoin }
                    ))
                    Text(InvitationText.earlierMeetingsDetail(sharesMeetings: sharesMeetings))
                        .font(Grafito.font(13)).foregroundStyle(Grafito.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if asksName {
                    TextField(PublicUICopy.text("Your name", "Tu nombre"), text: $nameText)
                        .textFieldStyle(.roundedBorder)
                    Text(PublicUICopy.text(
                        "This is how you appear in the invitation, next to your email. Asked only this once.",
                        "Así apareces en la invitación, junto a tu correo. Se pide solo esta vez."
                    ))
                    .font(Grafito.font(13)).foregroundStyle(Grafito.muted)
                }
                TextField(PublicUICopy.text("Add an email, e.g. ana@example.com", "Agrega un correo, por ejemplo ana@ejemplo.cl"),
                          text: $emailsText)
                    .textFieldStyle(.plain).padding(10)
                    .focused($emailFieldFocused)
                    .background(Grafito.field, in: RoundedRectangle(cornerRadius: 14))
                    // `.plain` drops the system ring, so the field draws its own:
                    // a muted border (>= 5:1 on card and field in both appearances)
                    // and a thicker accent ring while it has keyboard focus.
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(emailFieldFocused ? Grafito.accent : Grafito.muted,
                                          lineWidth: emailFieldFocused ? 2 : 1)
                    )
                    .accessibilityLabel(PublicUICopy.text("Email to invite", "Correo a invitar"))
                    .onChange(of: emailsText) { _, _ in team.reviewed = true }
                if !parsed.invalid.isEmpty {
                    Text(verbatim: PublicUICopy.text(
                        "Check these, they are not email addresses: \(parsed.invalid.joined(separator: ", "))",
                        "Revisa estos, no son correos: \(parsed.invalid.joined(separator: ", "))"
                    ))
                    .font(Grafito.font(13)).foregroundStyle(Grafito.error)
                }
                DisclosureGroup(PublicUICopy.text("Options", "Opciones")) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Picker(PublicUICopy.text("Role", "Rol"), selection: $role) {
                                ForEach(SharedProjectRole.assignableRoles) { Text($0.displayName).tag($0) }
                            }
                            Picker(PublicUICopy.text("History scope", "Alcance histórico"), selection: $scope) {
                                ForEach(SharedProjectHistoricalScope.allCases) { Text($0.displayName).tag($0) }
                            }
                        }
                        Text(scope.detailDescription).font(Grafito.font(13)).foregroundStyle(Grafito.muted)
                        if scope == .explicitSubset {
                            TextField(
                                PublicUICopy.text("Explicit item IDs (comma-separated)", "IDs explícitos (separados por coma)"),
                                text: $explicitIDsText
                            )
                            .textFieldStyle(.roundedBorder)
                        }
                        Toggle(
                            PublicUICopy.text("Require admin approval on join", "Requiere aprobación de admin al ingresar"),
                            isOn: $requiresApproval
                        )
                    }
                    .padding(.top, 4)
                }
                .font(Grafito.font(14))
                HStack {
                    Text(PublicUICopy.text("They’ll see the invitation in Imba. No email is sent.",
                                           "Verán la invitación en Imba. No se envía correo."))
                        .foregroundStyle(Grafito.muted).font(Grafito.font(14))
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button(parsed.valid.isEmpty ? PublicUICopy.text("Invite", "Invitar") :
                            PublicUICopy.text("Invite \(parsed.valid.count)", "Invitar a \(parsed.valid.count)")) {
                        Task { await invite() }
                    }.buttonStyle(GrafitoAction()).disabled(!canInvite)
                }
                if let inviteError {
                    Text(verbatim: inviteError).font(Grafito.font(13)).foregroundStyle(Grafito.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if outcomes.contains(where: { $0.copyValue != nil }) {
                    Text(InviteResultCopy.created).font(Grafito.font(14, .medium))
                }
                ForEach(outcomes) { outcome in
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: outcome.email)
                        Spacer()
                        if let value = outcome.copyValue, let label = outcome.copyLabel {
                            copyButton(value: value, label: label)
                        } else if let error = outcome.error {
                            Text(verbatim: error).font(Grafito.font(13)).foregroundStyle(Grafito.error)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }
            }
            .disabled(busy)
        }
        .onChange(of: scope) { _, _ in team.reviewed = true }
        .onChange(of: role) { _, _ in team.reviewed = true }
        .padding(18)
        .background(Grafito.card, in: RoundedRectangle(cornerRadius: 28))
        .grafitoPanel()
    }

    private var sentBox: some View {
        let now = Date().timeIntervalSince1970 * 1000
        let listed = sent.filter { SentInvitationStatusLabel.isListed($0, nowMs: now) }
        return GroupBox(PublicUICopy.text("Invitations sent", "Invitaciones enviadas")) {
            VStack(alignment: .leading, spacing: 8) {
                if listed.isEmpty && listError == nil {
                    Text(PublicUICopy.text("No invitations waiting.", "No hay invitaciones esperando."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(listed) { invitation in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: InvitationText.line(invitation.targetEmail, max: 254))
                                    .fontWeight(.medium)
                                Text(SentInvitationStatusLabel.text(for: invitation, nowMs: now))
                                    .font(.caption)
                                    .foregroundStyle(
                                        SentInvitationStatusLabel.effectiveStatus(invitation, nowMs: now) == .expired
                                            ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)
                                    )
                            }
                            Spacer()
                            if rowBusy == invitation.invitationId { ProgressView().controlSize(.small) }
                            Button(PublicUICopy.text("Resend", "Reenviar")) { Task { await resend(invitation) } }
                                .controlSize(.small)
                            Button(PublicUICopy.text("Remove", "Quitar"), role: .destructive) {
                                pendingRemoval = invitation
                            }
                            .controlSize(.small)
                        }
                        .disabled(rowBusy != nil)
                        if let link = resentLink, link.id == invitation.invitationId {
                            HStack {
                                Text(InviteResultCopy.resent).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                copyButton(value: link.value, label: link.label)
                            }
                        }
                    }
                    Divider()
                }
                if let listError {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: listError).font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(PublicUICopy.text("Try again", "Reintentar")) { Task { await loadSent() } }
                            .controlSize(.small)
                    }
                }
            }
            .padding(4)
        }
    }

    private func copyButton(value: String, label: String) -> some View {
        Button(copied == value ? PublicUICopy.text("Copied", "Copiado") : label) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            copied = value
        }
        .controlSize(.small)
    }

    // MARK: Actions

    private func loadDisplayName() async {
        guard let account = accountModel.account else { return }
        hasDisplayName = nil
        // If this read fails the name is simply not asked for: the invitation still shows the
        // inviter's email, and any real outage is reported by the list below and by "Invitar".
        do {
            let name = try await ProjectContextEngineClient.displayName(
                origin: account.origin, bearerToken: account.credentials.token,
                session: accountModel.contextTransportSession
            )
            hasDisplayName = !(name ?? "").isEmpty
        } catch {
            hasDisplayName = nil
        }
    }

    private func loadSent() async {
        guard let account = accountModel.account else { return }
        listError = nil
        do {
            sent = try await ProjectContextEngineClient.listInvitations(
                origin: account.origin, bearerToken: account.credentials.token,
                projectId: projectAccountID, ownerUserId: ownerUserId,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            ).invitations
        } catch ProjectContextClientError.apiError(_, "project_not_found") {
            // Nobody has been invited to this project yet, so the service does not know it.
            sent = []
        } catch {
            listError = PublicUICopy.text("The invitations could not be loaded. ", "No se pudieron cargar las invitaciones. ")
                + error.localizedDescription
        }
    }

    private func invite() async {
        guard canInvite, let account = accountModel.account else { return }
        busy = true; inviteError = nil; outcomes = []; resentLink = nil
        defer { busy = false }
        let emails = parsed.valid

        if asksName {
            do {
                try await ProjectContextEngineClient.setDisplayName(
                    origin: account.origin, bearerToken: account.credentials.token,
                    displayName: nameText.trimmingCharacters(in: .whitespacesAndNewlines),
                    session: accountModel.contextTransportSession
                )
                hasDisplayName = true
            } catch {
                inviteError = PublicUICopy.text("Your name could not be saved, so nobody was invited. ",
                                                "No se pudo guardar tu nombre, así que no se invitó a nadie. ")
                    + error.localizedDescription
                return
            }
        }

        let explicitIDs = explicitIDsText.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var results: [InviteOutcome] = []
        var failed: [String] = []
        for email in emails {
            guard accountModel.account == account, !Task.isCancelled else { return }
            let request = SharedProjectInvitationRequest(
                ownerUserId: ownerUserId, targetEmail: email, role: role, historicalScope: scope,
                explicitItemIds: explicitIDs, requiresApproval: requiresApproval,
                inviterEmail: account.credentials.email
            )
            do {
                let created = try await ProjectContextEngineClient.createInvitation(
                    origin: account.origin, bearerToken: account.credentials.token,
                    projectId: projectAccountID, request: request,
                    session: accountModel.contextTransportSession,
                    onMembershipRevoked: accountModel.sharedProjectRevocationHandler
                )
                let copy = InviteResultCopy.copyable(url: created.url, token: created.token)
                results.append(InviteOutcome(email: email, copyValue: copy.value, copyLabel: copy.label))
            } catch {
                failed.append(email)
                results.append(InviteOutcome(email: email, error: error.localizedDescription))
            }
            outcomes = results
        }
        // Addresses that were not invited stay in the field, ready to try again.
        team = TeamChoice(selected: [], reviewed: true)
        emailsText = failed.joined(separator: ", ")
        if !failed.isEmpty {
            inviteError = PublicUICopy.text(
                "\(failed.count) of \(emails.count) could not be invited. They are still in the field: fix what the message says and press Invite again.",
                "No se pudo invitar a \(failed.count) de \(emails.count). Siguen en el campo: corrige lo que dice el mensaje y presiona Invitar de nuevo."
            )
        }
        await loadSent()
    }

    private func resend(_ invitation: ProjectSentInvitation) async {
        guard let account = accountModel.account else { return }
        rowBusy = invitation.invitationId; listError = nil
        defer { rowBusy = nil }
        do {
            let fresh = try await ProjectContextEngineClient.resendInvitation(
                origin: account.origin, bearerToken: account.credentials.token,
                projectId: projectAccountID, invitationId: invitation.invitationId, ownerUserId: ownerUserId,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            let copy = InviteResultCopy.copyable(url: fresh.url, token: fresh.token)
            await loadSent()
            resentLink = (fresh.invitationId, copy.value, copy.label)
        } catch {
            await loadSent()
            listError = PublicUICopy.text("It could not be resent. ", "No se pudo reenviar. ") + error.localizedDescription
        }
    }

    private func remove(_ invitation: ProjectSentInvitation) async {
        guard let account = accountModel.account else { return }
        rowBusy = invitation.invitationId; listError = nil
        defer { rowBusy = nil }
        do {
            _ = try await ProjectContextEngineClient.revokeInvitation(
                origin: account.origin, bearerToken: account.credentials.token,
                projectId: projectAccountID, invitationId: invitation.invitationId, ownerUserId: ownerUserId,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            if resentLink?.id == invitation.invitationId { resentLink = nil }
            await loadSent()
        } catch {
            await loadSent()
            listError = PublicUICopy.text("It could not be removed. ", "No se pudo quitar. ") + error.localizedDescription
        }
    }
}
