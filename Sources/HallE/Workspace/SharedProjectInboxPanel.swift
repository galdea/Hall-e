import SwiftUI

struct SharedProjectInbox: Decodable {
    struct Invitation: Decodable, Identifiable {
        let id: String
        let name: String
        let token: String?
        let role: SharedProjectRole
        let historicalScope: SharedProjectHistoricalScope
        let requiresApproval: Bool
    }
    struct Entry: Decodable, Identifiable {
        let id: String
        let name: String
        let role: SharedProjectRole
        let status: SharedProjectMembershipStatus
    }
    let invitations: [Invitation]
    let projects: [Entry]
}

@MainActor
struct SharedProjectInboxPanel: View {
    let account: AccountConnection
    @State private var inbox: SharedProjectInbox?
    @State private var selected: SharedProjectInbox.Entry?
    @State private var accepting: String?
    @State private var message: String?
    @State private var code = ""
    @State private var showCode = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(PublicUICopy.text("Shared with me", "Compartidos conmigo")).font(.headline)
                Spacer()
                Button(PublicUICopy.text("Use code", "Ingresar código")) { showCode.toggle() }
                Button { Task { await refresh() } } label: {
                    Label(PublicUICopy.text("Refresh", "Actualizar"), systemImage: "arrow.clockwise")
                }
            }
            if showCode {
                HStack {
                    TextField(PublicUICopy.text("Invitation code", "Código de invitación"), text: $code)
                    Button(PublicUICopy.text("Join", "Unirme")) { Task { await join(code) } }
                        .disabled(code.isEmpty || accepting != nil)
                }
            }
            if let message { Text(message).font(.callout).foregroundStyle(.secondary) }
            if let inbox {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(inbox.invitations) { invitation in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(invitation.name).fontWeight(.medium)
                                    Text("\(invitation.role.displayName) · \(invitation.historicalScope.displayName)").font(.caption)
                                }
                                Spacer()
                                if let token = invitation.token {
                                    Button(invitation.requiresApproval ? PublicUICopy.text("Request access", "Solicitar acceso") : PublicUICopy.text("Join", "Unirme")) {
                                        Task { await join(token) }
                                    }.disabled(accepting != nil)
                                } else {
                                    Button(PublicUICopy.text("Use invitation code", "Ingresar código de invitación")) { showCode = true }
                                }
                            }
                        }
                        ForEach(inbox.projects) { entry in
                            HStack {
                                Text(entry.name)
                                Spacer()
                                if entry.status == .active {
                                    Button(entry.role.displayName) { selected = entry }
                                        .accessibilityLabel(PublicUICopy.text("Open", "Abrir") + " " + entry.name)
                                } else {
                                    Text(entry.status.displayName).font(.caption)
                                }
                            }
                        }
                    }
                }.frame(maxHeight: inbox.invitations.isEmpty && inbox.projects.isEmpty ? 0 : 140)
            }
        }
        .padding(12)
        .task { await refresh() }
        .sheet(item: $selected, onDismiss: { Task { await refresh() } }) { entry in
            let project = Project(id: entry.id, name: entry.name, aliases: [])
            VStack(alignment: .leading) {
                HStack {
                    Text(entry.name).font(.title2)
                    Spacer()
                    Button(PublicUICopy.text("Done", "Listo")) { selected = nil }
                }
                TabView {
                    ScrollView { SharedProjectTeamPanel(project: project, remoteProjectID: entry.id).padding() }
                        .tabItem { Text(PublicUICopy.text("Team", "Equipo")) }
                    ScrollView { SharedProjectEpistemicContextSection(project: project, remoteProjectID: entry.id).padding() }
                        .tabItem { Text(PublicUICopy.text("Context", "Contexto")) }
                }
            }.padding().frame(minWidth: 560, minHeight: 480)
        }
    }

    private func refresh() async {
        do {
            let updated = try await ProjectContextEngineClient.projectInbox(account: account)
            guard !Task.isCancelled else { return }
            inbox = updated
            message = nil
        } catch {
            guard !Task.isCancelled else { return }
            inbox = nil
            message = PublicUICopy.text("Could not refresh shared access.", "No se pudo actualizar el acceso compartido.")
        }
    }

    private func join(_ token: String) async {
        guard accepting == nil else { return }
        accepting = token
        defer { accepting = nil }
        do {
            _ = try await ProjectContextEngineClient.acceptInvitation(origin: account.origin, bearerToken: account.credentials.token, token: token)
            code = ""
            showCode = false
            await refresh()
        } catch {
            message = error.localizedDescription
        }
    }
}
