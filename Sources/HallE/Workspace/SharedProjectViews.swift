import SwiftUI
import CryptoKit

/// Helper logic for shared-project UI copy and guards, kept testable without SwiftUI windows.
enum SharedProjectUICopy {
    static let nonRevocableMarkdownWarning = PublicUICopy.text(
        "Markdown (.md) files already exported outside the app sandbox are local copies and cannot be revoked.",
        "Los archivos .md ya exportados fuera del sandbox de la app son copias locales y no se pueden revocar."
    )

    static let lastAdminLeaveWarning = PublicUICopy.text(
        "You are the last active administrator. Transfer ownership or promote another member to co-admin before leaving.",
        "Eres el último administrador activo. Transfiere la propiedad o asigna otro co-administrador antes de salir."
    )

    static var autoShareHelpText: String { MeetingSharingCopy.help }

    static let keepPrivateExceptionTitle = PublicUICopy.text(
        "Keep private (exception)",
        "Mantener privada (excepción)"
    )

    static func isLastAdminBlockingLeave(
        currentUserId: String?,
        memberships: [SharedProjectMembership]
    ) -> Bool {
        let activeMembers = memberships.filter { $0.status == .active }
        guard activeMembers.count > 1, let currentUserId else { return false }
        let activeAdmins = activeMembers.filter { $0.role == .owner || $0.role == .admin }
        return activeAdmins.count == 1 && activeAdmins.first?.memberUserId == currentUserId
    }
}

/// View state belongs to a login, not just a user ID: the same user may sign in to
/// another service or start a new session while a project panel remains mounted.
struct SharedProjectPanelIdentity: Hashable {
    let origin: URL?
    let userId: String?
    let tokenFingerprint: Data?
    let projectId: String
    let meetingId: String?

    static func sessionKey(_ account: AccountConnection) -> String {
        let partition = AccountCalendarCache.partition(account.origin, account.credentials.userId)
        return partition + ":" + Data(SHA256.hash(data: Data(account.credentials.token.utf8))).base64EncodedString()
    }

    init(account: AccountConnection?, projectId: String, meetingId: String? = nil) {
        self.origin = account?.origin
        self.userId = account?.credentials.userId
        self.tokenFingerprint = account.map { Data(SHA256.hash(data: Data($0.credentials.token.utf8))) }
        self.projectId = projectId
        self.meetingId = meetingId
    }
}

private struct SharedProjectAuthorizationCheck: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        content
            .opacity(active ? 0 : 1)
            .allowsHitTesting(!active)
            .accessibilityHidden(active)
            .overlay {
                if active {
                    ProgressView(PublicUICopy.text("Checking project access…", "Comprobando el acceso al proyecto…"))
                }
            }
    }
}

/// Team, roles, historical scope, co-admins, ownership transfer, leave/offboard, and auto-share controls.
@MainActor
struct SharedProjectTeamPanel: View {
    let project: Project
    var remoteProjectID: String? = nil
    @State private var accountModel = AccountAgendaModel.shared

    var body: some View {
        SharedProjectTeamPanelContent(project: project, remoteProjectID: remoteProjectID)
            .id(SharedProjectPanelIdentity(account: accountModel.account, projectId: project.id))
    }
}

private struct SharedProjectTeamPanelContent: View {
    let project: Project
    var remoteProjectID: String? = nil
    @State private var accountModel = AccountAgendaModel.shared

    @State private var membershipsResponse: SharedProjectMembershipsResponse?
    @State private var autoShareState: ProjectAutoShareState?
    @State private var autoShareEnabled = false
    @State private var internalDomainsText = ""

    @State private var acceptTokenText = ""
    @State private var transferTargetUserId = ""
    @State private var transferPreviousRole: SharedProjectRole = .admin

    @State private var loading = false
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var confirmLeave = false
    /// Destructive team actions always go through a confirmation first.
    @State private var pendingRevoke: SharedProjectMembership?
    @State private var confirmTransfer = false

    private var projectAccountID: String { remoteProjectID ?? accountModel.sharedProjectAccountID(for: project) }
    private var currentUserId: String? { accountModel.account?.credentials.userId }
    private var memberships: [SharedProjectMembership] { membershipsResponse?.memberships ?? [] }
    private var isLastAdminBlocking: Bool {
        SharedProjectUICopy.isLastAdminBlockingLeave(currentUserId: currentUserId, memberships: memberships)
    }
    private var canManageMembers: Bool {
        membershipsResponse?.role.canManageMembers ?? false
    }
    private var excludedAddresses: Set<String> {
        let known = memberships.compactMap(\.memberEmail)
        return Set((known + (membershipsResponse?.pendingInvitationEmails ?? [])).map { $0.lowercased() })
    }
    private var suggestedAddresses: [String] {
        guard remoteProjectID == nil, let scope = accountModel.partition else { return [] }
        let linked = (try? SetupMailStore().links(scope: scope, projectID: project.id)) ?? []
        return linked.map { $0.person.email.lowercased() }
    }

    private var needsProjectLink: Bool {
        remoteProjectID == nil && !project.isArchived && accountModel.features.projectSync &&
            accountModel.features.sharedProjects && accountModel.projectSyncState.pair(forSlug: project.id) == nil &&
            !accountModel.projectSyncState.detached.contains(project.id)
    }
    private var canInvite: Bool {
        isOwner || (membershipsResponse?.role == .admin && membershipsResponse?.historicalScope == .fullProject)
    }
    private var isOwner: Bool {
        guard let membershipsResponse, let currentUserId else { return false }
        return membershipsResponse.role == .owner || membershipsResponse.ownerUserId == currentUserId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(PublicUICopy.text("Team & sharing", "Equipo y compartido"))
                    .font(.title3.weight(.semibold))
                if let role = membershipsResponse?.role {
                    HalleStatusBadge(text: role.displayName, tone: .info)
                }
                if let scope = membershipsResponse?.historicalScope {
                    HalleStatusBadge(text: scope.displayName, tone: .neutral)
                }
                Spacer()
                Button { Task { await refreshAll() } } label: {
                    if loading { ProgressView().controlSize(.small) }
                    else { Label(PublicUICopy.text("Refresh", "Actualizar"), systemImage: "arrow.clockwise") }
                }
                .disabled(loading || accountModel.account == nil)
            }

            if accountModel.account == nil {
                Text(PublicUICopy.text(
                    "Connect your Imba-Context account in Settings to manage shared project members and auto-share.",
                    "Conecta tu cuenta de Imba-Context en Ajustes para gestionar miembros y auto-compartido."
                ))
                .font(.callout)
                .foregroundStyle(.secondary)
            } else if needsProjectLink {
                Text(PublicUICopy.text(
                    "Save this project's name to your account to invite your team. Meetings stay private until you share them.",
                    "Guarda el nombre de este proyecto en tu cuenta para invitar al equipo. Las reuniones seguirán privadas hasta que las compartas."
                ))
                Button(PublicUICopy.text("Connect this project", "Conectar este proyecto")) {
                    guard let account = accountModel.account else { return }
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            try await accountModel.connectExistingProject(project, account: account)
                            await refreshAll()
                        } catch { errorMessage = error.localizedDescription }
                    }
                }.disabled(busy || loading)
            } else {
                if canInvite {
                    ProjectInvitationsSection(
                        suggestedAddresses: suggestedAddresses,
                        localProject: remoteProjectID == nil ? project : nil,
                        excludedAddresses: excludedAddresses,
                        projectAccountID: projectAccountID,
                        ownerUserId: membershipsResponse?.ownerUserId
                    )
                }
                if isOwner { autoShareSection }
                membersSection
                acceptInvitationSection
                DisclosureGroup(PublicUICopy.text("Ownership and leaving the project", "Propiedad y salida del proyecto")) {
                    if isOwner { transferOwnershipSection }
                    leaveProjectSection
                }
            }

            if let statusMessage {
                Text(statusMessage).font(.caption).foregroundStyle(.green)
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .task(id: "\(project.id)|\(accountModel.account?.credentials.userId ?? "")") {
            await refreshAll()
        }
        .modifier(SharedProjectAuthorizationCheck(active: accountModel.isRevalidatingSharedProject(projectAccountID)))
        .onReceive(NotificationCenter.default.publisher(for: .halleSharedProjectCachesPurged)) { notice in
            guard (notice.object as? String)?.caseInsensitiveCompare(projectAccountID) == .orderedSame else { return }
            membershipsResponse = nil
            autoShareState = nil
            autoShareEnabled = false
        }
        .confirmationDialog(
            PublicUICopy.text("Leave shared project?", "¿Salir del proyecto compartido?"),
            isPresented: $confirmLeave,
            titleVisibility: .visible
        ) {
            Button(PublicUICopy.text("Leave project", "Salir del proyecto"), role: .destructive) {
                Task { await performLeave() }
            }
            .disabled(isLastAdminBlocking)
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) {}
        } message: {
            Text(
                (isLastAdminBlocking ? SharedProjectUICopy.lastAdminLeaveWarning + "\n\n" : "")
                    + SharedProjectUICopy.nonRevocableMarkdownWarning
            )
        }
        .confirmationDialog(
            PublicUICopy.text("Revoke this member's access?", "¿Revocar el acceso de este miembro?"),
            isPresented: Binding(get: { pendingRevoke != nil }, set: { if !$0 { pendingRevoke = nil } }),
            titleVisibility: .visible,
            presenting: pendingRevoke
        ) { member in
            Button(PublicUICopy.text("Revoke access", "Revocar acceso"), role: .destructive) {
                pendingRevoke = nil
                Task { await offboard(member) }
            }
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) { pendingRevoke = nil }
        } message: { member in
            Text(PublicUICopy.text(
                "\(member.memberEmail ?? member.memberUserId) will stop seeing this project. Markdown they already exported is not removed.",
                "\(member.memberEmail ?? member.memberUserId) dejará de ver este proyecto. Los Markdown que ya exportó no se eliminan."))
        }
        .confirmationDialog(
            PublicUICopy.text("Transfer ownership?", "¿Transferir la propiedad?"),
            isPresented: $confirmTransfer,
            titleVisibility: .visible
        ) {
            Button(PublicUICopy.text("Transfer ownership", "Transferir propiedad"), role: .destructive) {
                Task { await performTransfer() }
            }
            .disabled(busy || transferTargetUserId.isEmpty)
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) {}
        } message: {
            Text(PublicUICopy.text(
                "\(transferTargetLabel) becomes the owner and you keep the role \(transferPreviousRole.displayName). Only the new owner can give ownership back.",
                "\(transferTargetLabel) pasa a ser propietario y tú conservas el rol \(transferPreviousRole.displayName). Solo el nuevo propietario puede devolverte la propiedad."))
        }
    }

    private var transferTargetLabel: String {
        memberships.first { $0.memberUserId == transferTargetUserId }?.memberEmail ?? transferTargetUserId
    }

    /// Known not to be the owner. While the team could not be loaded nothing is assumed, and the
    /// service decides: only the owner's switch counts there.
    private var isNotProjectOwner: Bool { membershipsResponse.map { $0.role != .owner } ?? false }
    private var sharingState: ProjectMeetingSharing.ProjectState? {
        accountModel.meetingSharing.state(for: projectAccountID)
    }

    /// The one switch for the project's meetings, what it has shared, and what it could not.
    private var autoShareSection: some View {
        GroupBox(MeetingSharingCopy.boxTitle) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(MeetingSharingCopy.switchTitle, isOn: Binding(
                    get: { autoShareEnabled },
                    set: { value in
                        autoShareEnabled = value
                        Task {
                            await saveAutoShare()
                            await accountModel.meetingSharing.run()
                        }
                    }
                ))
                .disabled(busy || isNotProjectOwner)
                Text(SharedProjectUICopy.autoShareHelpText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if isNotProjectOwner {
                    Text(MeetingSharingCopy.ownerOnly).font(.caption).foregroundStyle(.secondary)
                }
                if !isNotProjectOwner, autoShareEnabled { sharingStatus }
                DisclosureGroup(PublicUICopy.text("Your organization’s email domains", "Dominios de correo de tu organización")) {
                    HStack {
                        TextField(
                            PublicUICopy.text("Example: estudio.cl, partner.cl", "Ejemplo: estudio.cl, socio.cl"),
                            text: $internalDomainsText
                        )
                        .textFieldStyle(.roundedBorder)
                        Button(PublicUICopy.text("Save", "Guardar")) {
                            Task { await saveAutoShare() }
                        }
                        .disabled(busy)
                    }
                }
            }
            .padding(4)
        }
        .task(id: projectAccountID) { await accountModel.meetingSharing.run() }
    }

    @ViewBuilder
    private var sharingStatus: some View {
        let sharing = accountModel.meetingSharing
        VStack(alignment: .leading, spacing: 6) {
            if let state = sharingState {
                HStack(spacing: 8) {
                    if sharing.running { ProgressView().controlSize(.small) }
                    Text(MeetingSharingCopy.sharedCount(state.sharedCount)).font(.callout)
                }
                if state.waiting > 0 {
                    Text(MeetingSharingCopy.waiting(state.waiting)).font(.caption).foregroundStyle(.secondary)
                }
                if !state.failures.isEmpty {
                    Label(MeetingSharingCopy.notShared, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(HalleUI.warningText)
                    ForEach(state.failures.prefix(8)) { failure in
                        Text(verbatim: "• " + failure.title + " — " + failure.message)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if state.failures.count > 8 {
                        Text(MeetingSharingCopy.more(state.failures.count - 8)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let problem = sharing.problem {
                    Label {
                        Text(verbatim: problem).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .font(.caption).foregroundStyle(HalleUI.warningText)
                }
                if state.waiting > 0 || !state.failures.isEmpty || sharing.problem != nil {
                    Button(MeetingSharingCopy.retry) { Task { await sharing.run() } }
                        .disabled(sharing.running)
                }
                if state.olderNotShared > 0 {
                    HStack {
                        Text(MeetingSharingCopy.older(state.olderNotShared)).font(.caption).foregroundStyle(.secondary)
                        Button(MeetingSharingCopy.shareOlder) {
                            Task { await sharing.run(includingOlderOf: projectAccountID) }
                        }
                        .disabled(sharing.running)
                    }
                }
            } else if sharing.running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(SharedWithMeCopy.loading).font(.caption).foregroundStyle(.secondary)
                }
            } else if let problem = sharing.problem {
                Label {
                    Text(verbatim: problem).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.caption).foregroundStyle(HalleUI.warningText)
                Button(MeetingSharingCopy.retry) { Task { await sharing.run() } }
            }
        }
    }

    /// The older way in, for someone who was handed a code or a link as text instead of opening it.
    private var acceptInvitationSection: some View {
        DisclosureGroup(PublicUICopy.text("Were you given an invitation code or link?",
                                          "¿Te pasaron un código o enlace de invitación?")) {
            HStack {
                TextField(PublicUICopy.text("Paste the code or link", "Pega el código o enlace"), text: $acceptTokenText)
                    .textFieldStyle(.roundedBorder)
                Button(PublicUICopy.text("Review", "Revisar")) {
                    let text = acceptTokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                    InvitationLinkWindowController.shared.show(token: ProjectInvitationLink.token(inPastedText: text) ?? text)
                    acceptTokenText = ""
                }
                .disabled(busy || acceptTokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, 4)
        }
        .font(.callout)
    }

    private var membersSection: some View {
        GroupBox(PublicUICopy.text("Members", "Miembros")) {
            VStack(alignment: .leading, spacing: 8) {
                if memberships.isEmpty {
                    Text(PublicUICopy.text("No shared members yet.", "Aún no hay miembros compartidos."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(memberships) { member in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(member.memberEmail ?? member.memberUserId)
                                    .fontWeight(.medium)
                                HStack(spacing: 6) {
                                    HalleStatusBadge(text: member.role.displayName, tone: member.role == .owner ? .info : .neutral)
                                    HalleStatusBadge(text: member.historicalScope.displayName, tone: .neutral)
                                    if member.status != .active {
                                        HalleStatusBadge(
                                            text: member.status.displayName,
                                            tone: member.status == .pendingApproval ? .warning : .error
                                        )
                                    }
                                }
                            }
                            Spacer()
                            if canInvite && member.status == .pendingApproval {
                                Button(PublicUICopy.text("Approve", "Aprobar")) {
                                    Task { await approve(member) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            if canManageMembers && member.memberUserId != currentUserId && member.role != .owner && member.status != .revoked {
                                Menu(PublicUICopy.text("Role", "Rol")) {
                                    ForEach(SharedProjectRole.assignableRoles) { role in
                                        Button(role.displayName) {
                                            Task { await updateRole(member, role: role) }
                                        }
                                    }
                                }
                                .controlSize(.small)
                                Button(PublicUICopy.text("Revoke…", "Revocar…"), role: .destructive) {
                                    pendingRevoke = member
                                }
                                .controlSize(.small)
                            }
                        }
                        Divider()
                    }
                }
            }
            .padding(4)
        }
    }

    private var transferOwnershipSection: some View {
        let candidates = memberships.filter { $0.status == .active && $0.memberUserId != currentUserId }
        return GroupBox(PublicUICopy.text("Transfer ownership", "Transferir propiedad")) {
            VStack(alignment: .leading, spacing: 8) {
                if candidates.isEmpty {
                    Text(PublicUICopy.text("No active members available to receive ownership.",
                                           "No hay miembros activos disponibles para recibir la propiedad."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    HStack {
                        Picker(PublicUICopy.text("New owner", "Nuevo propietario"), selection: $transferTargetUserId) {
                            ForEach(candidates) { member in
                                Text(member.memberEmail ?? member.memberUserId).tag(member.memberUserId)
                            }
                        }
                        Picker(PublicUICopy.text("Keep my role as", "Conservar mi rol como"), selection: $transferPreviousRole) {
                            Text(SharedProjectRole.admin.displayName).tag(SharedProjectRole.admin)
                            Text(SharedProjectRole.member.displayName).tag(SharedProjectRole.member)
                        }
                        Button(PublicUICopy.text("Transfer…", "Transferir…")) {
                            confirmTransfer = true
                        }
                        .disabled(busy || transferTargetUserId.isEmpty)
                    }
                }
            }
            .padding(4)
        }
    }

    private var leaveProjectSection: some View {
        GroupBox(PublicUICopy.text("Leave project", "Salir del proyecto")) {
            VStack(alignment: .leading, spacing: 8) {
                if isLastAdminBlocking {
                    Label(SharedProjectUICopy.lastAdminLeaveWarning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(HalleUI.warningText)
                }
                Label(SharedProjectUICopy.nonRevocableMarkdownWarning, systemImage: "doc.badge.ellipsis")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(PublicUICopy.text("Leave shared project…", "Salir del proyecto compartido…"), role: .destructive) {
                    confirmLeave = true
                }
                .disabled(busy || isLastAdminBlocking)
            }
            .padding(4)
        }
    }

    private func refreshAll() async {
        guard let account = accountModel.account else { return }
        guard !needsProjectLink else { return }
        loading = true
        errorMessage = nil
        defer { loading = false }
        let pid = projectAccountID
        let generation = accountModel.sharedProjectCacheGeneration(pid)
        let owner = membershipsResponse?.ownerUserId
        do {
            async let mResp = ProjectContextEngineClient.listMemberships(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: pid,
                ownerUserId: owner,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            async let aResp = ProjectContextEngineClient.getAutoShare(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: pid,
                ownerUserId: owner,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            let (m, a) = try await (mResp, aResp)
            guard m.projectId.caseInsensitiveCompare(pid) == .orderedSame else { throw ProjectContextClientError.invalidResponse }
            try accountModel.rememberSharedProject(projectId: pid, projectName: project.name,
                                                   ownerUserId: m.ownerUserId, expected: account, generation: generation)
            membershipsResponse = m
            autoShareState = a
            autoShareEnabled = a.autoShareProjectMeetings
            internalDomainsText = a.internalDomains.joined(separator: ", ")
            if transferTargetUserId.isEmpty {
                transferTargetUserId = m.memberships.first(where: { $0.status == .active && $0.memberUserId != currentUserId })?.memberUserId ?? ""
            }
        } catch {
            if generation != accountModel.sharedProjectCacheGeneration(pid) {
                membershipsResponse = nil
                autoShareState = nil
            }
            errorMessage = error.localizedDescription
        }
    }

    private func saveAutoShare() async {
        guard let account = accountModel.account else { return }
        busy = true; errorMessage = nil; statusMessage = nil
        defer { busy = false }
        let domains = internalDomainsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        do {
            let saved = try await ProjectContextEngineClient.setAutoShare(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: projectAccountID,
                autoShareProjectMeetings: autoShareEnabled,
                internalDomains: domains,
                ownerUserId: membershipsResponse?.ownerUserId,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            autoShareState = saved
            autoShareEnabled = saved.autoShareProjectMeetings
            internalDomainsText = saved.internalDomains.joined(separator: ", ")
            statusMessage = PublicUICopy.text("Saved.", "Guardado.")
        } catch {
            // The switch shows what the service has, not what was attempted.
            autoShareEnabled = autoShareState?.autoShareProjectMeetings ?? false
            errorMessage = error.localizedDescription
        }
    }

    private func approve(_ member: SharedProjectMembership) async {
        guard let account = accountModel.account else { return }
        busy = true; errorMessage = nil; statusMessage = nil
        defer { busy = false }
        do {
            _ = try await ProjectContextEngineClient.approveMembership(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: projectAccountID,
                memberUserId: member.memberUserId,
                ownerUserId: membershipsResponse?.ownerUserId,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func updateRole(_ member: SharedProjectMembership, role: SharedProjectRole) async {
        guard let account = accountModel.account else { return }
        busy = true; errorMessage = nil; statusMessage = nil
        defer { busy = false }
        do {
            _ = try await ProjectContextEngineClient.updateMembership(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: projectAccountID,
                memberUserId: member.memberUserId,
                ownerUserId: membershipsResponse?.ownerUserId,
                role: role,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func offboard(_ member: SharedProjectMembership) async {
        guard let account = accountModel.account else { return }
        busy = true; errorMessage = nil; statusMessage = nil
        defer { busy = false }
        do {
            _ = try await ProjectContextEngineClient.offboardMember(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: projectAccountID,
                memberUserId: member.memberUserId,
                ownerUserId: membershipsResponse?.ownerUserId,
                currentUserId: account.credentials.userId,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performTransfer() async {
        guard let account = accountModel.account else { return }
        busy = true; errorMessage = nil; statusMessage = nil
        defer { busy = false }
        do {
            _ = try await ProjectContextEngineClient.transferOwnership(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: projectAccountID,
                newOwnerUserId: transferTargetUserId,
                previousOwnerRole: transferPreviousRole,
                ownerUserId: membershipsResponse?.ownerUserId,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            statusMessage = PublicUICopy.text("Ownership transferred.", "Propiedad transferida.")
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performLeave() async {
        guard let account = accountModel.account else { return }
        busy = true; errorMessage = nil; statusMessage = nil
        defer { busy = false }
        do {
            let response = try await ProjectContextEngineClient.leaveProject(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: projectAccountID,
                ownerUserId: membershipsResponse?.ownerUserId,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            if response.purgeCaches {
                _ = accountModel.purgeSharedProjectCaches(
                    projectId: response.revokedProjectId ?? response.projectId,
                    revokedShareTokens: response.revokedShareTokens,
                    projectNameHint: project.name
                )
            }
            statusMessage = PublicUICopy.text("Left project and purged local shared caches.",
                                              "Saliste del proyecto y se purgaron las cachés compartidas locales.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Displays shared epistemic context split into 3 distinct sections with visual badges:
/// `Entrevista comercial`, `Decisión técnica`, and `Evidencia técnica · GitHub`.
@MainActor
struct SharedProjectEpistemicContextSection: View {
    let project: Project
    var remoteProjectID: String? = nil
    @State private var accountModel = AccountAgendaModel.shared

    var body: some View {
        SharedProjectEpistemicContextContent(project: project, remoteProjectID: remoteProjectID)
            .id(SharedProjectPanelIdentity(account: accountModel.account, projectId: project.id))
    }
}

private struct SharedProjectEpistemicContextContent: View {
    let project: Project
    var remoteProjectID: String? = nil
    @State private var accountModel = AccountAgendaModel.shared
    @State private var response: ProjectContextItemsResponse?
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var showingComposer = false

    @State private var draftKind: EpistemicArtifactKind = .stakeholderInterview
    @State private var draftStatus: EpistemicClaimStatus = .observedNeed
    @State private var draftTitle = ""
    @State private var draftBody = ""
    @State private var draftQuote = ""
    @State private var draftSourceType = "meeting"
    @State private var draftSourceID = ""
    @State private var draftSourceRef = ""
    @State private var draftRepoFullName = ""
    @State private var saving = false

    private var projectAccountID: String { remoteProjectID ?? accountModel.sharedProjectAccountID(for: project) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(PublicUICopy.text("Shared epistemic context", "Contexto compartido por fuente"))
                    .font(.headline)
                if let response {
                    HalleStatusBadge(
                        text: response.implementationVerified
                            ? PublicUICopy.text("Verified in code", "Verificado en código")
                            : PublicUICopy.text("Unverified in code", "Sin verificar en código"),
                        tone: response.implementationVerified ? .success : .warning
                    )
                }
                Spacer()
                if response?.role.canWriteContext == true {
                    Button(PublicUICopy.text("Add item", "Agregar ítem")) {
                        showingComposer.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button { Task { await refresh() } } label: {
                    if loading { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .disabled(loading)
            }

            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }

            if showingComposer {
                composerCard
            }

            sectionCard(
                kind: .stakeholderInterview,
                tone: .warning,
                items: response?.stakeholderInterviews ?? []
            )
            sectionCard(
                kind: .technicalDecision,
                tone: .info,
                items: response?.technicalDecisions ?? []
            )
            sectionCard(
                kind: .technicalEvidence,
                tone: .success,
                items: response?.technicalEvidence ?? []
            )
        }
        .padding(14)
        .task(id: "\(project.id)|\(accountModel.account?.credentials.userId ?? "")") {
            await refresh()
        }
        .modifier(SharedProjectAuthorizationCheck(active: accountModel.isRevalidatingSharedProject(projectAccountID)))
        .onReceive(NotificationCenter.default.publisher(for: .halleSharedProjectCachesPurged)) { notice in
            guard (notice.object as? String)?.caseInsensitiveCompare(projectAccountID) == .orderedSame else { return }
            response = nil
        }
    }

    private func sectionCard(kind: EpistemicArtifactKind, tone: HalleStatusTone, items: [EpistemicContextItem]) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    HalleStatusBadge(text: kind.badgeText, tone: tone)
                    Spacer()
                    Text("\(items.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if items.isEmpty {
                    Text(PublicUICopy.text("No items in this category yet.", "Aún no hay elementos en esta categoría."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.title).fontWeight(.medium)
                                Spacer()
                                HalleStatusBadge(text: item.claimStatus.displayName, tone: tone)
                            }
                            if !item.excerptQuote.isEmpty {
                                Text("“\(item.excerptQuote)”")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            HStack(spacing: 8) {
                                Text(item.sourceType)
                                if !item.repoFullName.isEmpty { Text(item.repoFullName) }
                                if !item.sourceRef.isEmpty { Text(item.sourceRef) }
                                if item.untrustedEvidence {
                                    HalleStatusBadge(
                                        text: PublicUICopy.text("Untrusted source", "Fuente externa"),
                                        tone: .neutral
                                    )
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                        if item.id != items.last?.id { Divider() }
                    }
                }
            }
            .padding(4)
        } label: {
            Text(kind.sectionTitle)
        }
    }

    private var composerCard: some View {
        GroupBox(PublicUICopy.text("New context item", "Nuevo elemento de contexto")) {
            VStack(alignment: .leading, spacing: 8) {
                Picker(PublicUICopy.text("Category", "Categoría"), selection: $draftKind) {
                    ForEach(EpistemicArtifactKind.allCases) { kind in
                        Text(kind.badgeText).tag(kind)
                    }
                }
                .onChange(of: draftKind) { _, newKind in
                    if !newKind.isValid(claimStatus: draftStatus) {
                        draftStatus = newKind.defaultClaimStatus
                    }
                }
                Picker(PublicUICopy.text("Status", "Estado"), selection: $draftStatus) {
                    ForEach(draftKind.allowedClaimStatuses) { status in
                        Text(status.displayName).tag(status)
                    }
                }
                TextField(PublicUICopy.text("Title", "Título"), text: $draftTitle)
                    .textFieldStyle(.roundedBorder)
                TextField(PublicUICopy.text("Supporting quote", "Cita de respaldo"), text: $draftQuote)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    TextField(PublicUICopy.text("Source type (meeting/github)", "Tipo fuente"), text: $draftSourceType)
                        .textFieldStyle(.roundedBorder)
                    TextField(PublicUICopy.text("Source ID", "ID de fuente"), text: $draftSourceID)
                        .textFieldStyle(.roundedBorder)
                }
                if draftKind == .technicalEvidence {
                    HStack {
                        TextField(PublicUICopy.text("Repo (owner/repo)", "Repositorio (owner/repo)"), text: $draftRepoFullName)
                            .textFieldStyle(.roundedBorder)
                        TextField(PublicUICopy.text("PR / commit ref", "Referencia PR / commit"), text: $draftSourceRef)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                HStack {
                    Button(PublicUICopy.text("Cancel", "Cancelar")) { showingComposer = false }
                    Spacer()
                    Button(PublicUICopy.text("Save item", "Guardar elemento")) {
                        Task { await saveItem() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || draftQuote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || draftSourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(4)
        }
    }

    private func refresh() async {
        guard let account = accountModel.account else { return }
        let pid = projectAccountID
        let generation = accountModel.sharedProjectCacheGeneration(pid)
        loading = true; errorMessage = nil
        defer { loading = false }
        do {
            let loaded = try await ProjectContextEngineClient.listContextItems(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: pid,
                includeOwnDrafts: true,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            guard loaded.projectId.caseInsensitiveCompare(pid) == .orderedSame else { throw ProjectContextClientError.invalidResponse }
            try accountModel.rememberSharedProject(projectId: loaded.projectId, projectName: project.name,
                                                   ownerUserId: loaded.ownerUserId, expected: account, generation: generation)
            response = loaded
        } catch {
            if generation != accountModel.sharedProjectCacheGeneration(pid) { response = nil }
            errorMessage = error.localizedDescription
        }
    }

    private func saveItem() async {
        guard let account = accountModel.account else { return }
        saving = true; errorMessage = nil
        defer { saving = false }
        let req = CreateEpistemicContextItemRequest(
            artifactKind: draftKind,
            claimStatus: draftStatus,
            title: draftTitle,
            bodyMd: draftBody,
            sourceType: draftSourceType,
            sourceId: draftSourceID,
            sourceRef: draftSourceRef,
            repoFullName: draftRepoFullName,
            excerptQuote: draftQuote
        )
        do {
            _ = try await ProjectContextEngineClient.createContextItem(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: projectAccountID,
                request: req,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            draftTitle = ""; draftBody = ""; draftQuote = ""; draftSourceID = ""; draftSourceRef = ""
            showingComposer = false
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// 1-tap `Mantener privada (excepción)` + Calendar audience signal badge (`Interna` / `Externa`)
/// shown in the meeting inspector when `sharedProjectsUIEnabled == true`.
@MainActor
struct SharedMeetingVisibilityControls: View {
    let event: UnifiedEvent
    let project: Project
    @State private var accountModel = AccountAgendaModel.shared

    var body: some View {
        SharedMeetingVisibilityContent(event: event, project: project)
            .id(SharedProjectPanelIdentity(account: accountModel.account, projectId: project.id, meetingId: event.dedupKey))
    }
}

private struct SharedMeetingVisibilityContent: View {
    let event: UnifiedEvent
    let project: Project
    @State private var accountModel = AccountAgendaModel.shared
    @State private var visibilityState: MeetingVisibilityState?
    @State private var internalDomains: [String] = []
    @State private var saving = false
    @State private var errorMessage: String?

    private var meetingID: String { accountModel.privacyMeetingID(for: event) }

    private var invitedEmails: [String] {
        event.attendees.compactMap(\.email)
    }

    private var effectiveAudienceNature: CalendarAudienceNature {
        if let serverNature = visibilityState?.audienceNature, serverNature != .unknown {
            return serverNature
        }
        let memberEmails = accountModel.account?.credentials.email.map { [$0] } ?? []
        return CalendarSignalPayload(invitedEmails: invitedEmails).classifyAudience(
            internalDomains: internalDomains,
            activeMemberEmails: memberEmails
        )
    }

    private var isPrivateOverride: Bool {
        visibilityState?.visibilityMode == .privateOverride
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HalleStatusBadge(
                    text: effectiveAudienceNature.displayName,
                    tone: audienceTone(effectiveAudienceNature)
                )
                Toggle(
                    SharedProjectUICopy.keepPrivateExceptionTitle,
                    isOn: Binding(
                        get: { isPrivateOverride },
                        set: { newValue in
                            Task { await setPrivateOverride(newValue) }
                        }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(saving || accountModel.account == nil)
            }
            if isPrivateOverride {
                Text(PublicUICopy.text(
                    "Marked private: it is not shared with the project's members.",
                    "Marcada como privada: no se comparte con los miembros del proyecto."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .task(id: "\(event.dedupKey)|\(project.id)|\(accountModel.account?.credentials.userId ?? "")") {
            await loadVisibility()
        }
    }

    private func audienceTone(_ nature: CalendarAudienceNature) -> HalleStatusTone {
        switch nature {
        case .internal: .success
        case .external: .warning
        case .unknown: .neutral
        }
    }

    private func loadVisibility() async {
        guard let account = accountModel.account else { return }
        let pid = accountModel.sharedProjectAccountID(for: project)
        let generation = accountModel.sharedProjectCacheGeneration(pid)
        do {
            async let autoShare = ProjectContextEngineClient.getAutoShare(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: pid,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            async let vis = ProjectContextEngineClient.getMeetingVisibility(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: pid,
                meetingId: meetingID,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            let (a, v) = try await (autoShare, vis)
            guard v.projectId.caseInsensitiveCompare(pid) == .orderedSame else { throw ProjectContextClientError.invalidResponse }
            try accountModel.rememberSharedProject(projectId: pid, projectName: project.name,
                                                   ownerUserId: v.projectOwnerUserId, expected: account, generation: generation)
            internalDomains = a.internalDomains
            visibilityState = v
        } catch {
            if generation != accountModel.sharedProjectCacheGeneration(pid) { visibilityState = nil }
            // Keep local calendar signal visible even if server has no record yet.
        }
    }

    private func setPrivateOverride(_ keepPrivate: Bool) async {
        guard let account = accountModel.account else { return }
        saving = true; errorMessage = nil
        defer { saving = false }
        let pid = accountModel.sharedProjectAccountID(for: project)
        let mode: MeetingVisibilityMode = keepPrivate ? .privateOverride : .privateDraft
        let signal = CalendarSignalPayload(invitedEmails: invitedEmails, confirmedAttendees: invitedEmails)
        do {
            visibilityState = try await ProjectContextEngineClient.setMeetingVisibility(
                origin: account.origin,
                bearerToken: account.credentials.token,
                projectId: pid,
                meetingId: meetingID,
                visibilityMode: mode,
                calendarSignal: signal,
                session: accountModel.contextTransportSession,
                onMembershipRevoked: accountModel.sharedProjectRevocationHandler
            )
            // A recording made on this Mac is a meeting of its own in the account. The mark goes
            // on it too, so the service itself stops sharing it and refuses to share it again.
            for recorded in await accountModel.recordedMeetingIDs(forEvent: event.dedupKey) where recorded != meetingID {
                _ = try await ProjectContextEngineClient.setMeetingVisibility(
                    origin: account.origin,
                    bearerToken: account.credentials.token,
                    projectId: pid,
                    meetingId: recorded,
                    visibilityMode: mode,
                    session: accountModel.contextTransportSession,
                    onMembershipRevoked: accountModel.sharedProjectRevocationHandler
                )
            }
            await accountModel.meetingSharing.run()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
