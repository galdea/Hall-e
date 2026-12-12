import Foundation
import SwiftUI
import Security

struct PhoneCredentials: Codable {
    let userId: String
    let token: String
    let expiresAt: Double
    let email: String?
}
struct PhoneProject: Decodable, Identifiable {
    let id: String
    let name: String?
    let deleted: Bool
    let archived: Bool
}
struct PhoneRecording: Decodable, Identifiable {
    let id: String
    let transcript: String?
    let transcriptAvailable: Bool?
    let transcriptStoredSeparately: Bool?
}
struct PhoneMeeting: Decodable, Identifiable {
    let id: String
    let title: String
    let startAt: String
    let deleted: Bool
    let project: PhoneProjectRef?
    let recordings: [PhoneRecording]
}
struct PhoneProjectRef: Codable { let id: String; let name: String }

struct PhoneInvitation: Decodable, Identifiable {
    let invitationId: String
    let projectName: String?
    let inviterName: String?
    let inviterEmail: String?
    let targetEmail: String
    let role: String
    let requiresApproval: Bool
    let sharesMeetings: Bool?
    var id: String { invitationId }
}
struct PhoneMembership: Decodable, Identifiable {
    let projectId: String
    let ownerUserId: String
    let projectName: String
    let sharedByName: String?
    let sharedByEmail: String?
    let status: String
    let role: String
    var id: String { ownerUserId + "/" + projectId }
    var safe: Bool { PhoneAccount.pathID(projectId) && PhoneAccount.pathID(ownerUserId) }
}
struct PhoneSharedMeeting: Decodable, Identifiable {
    let meetingId: String
    let title: String?
    let startAt: String?
    var id: String { meetingId }
}
struct PhoneSharedText: Decodable {
    let transcriptText: String
    let summaryMd: String?
}

@MainActor final class PhoneAccount: ObservableObject {
    @Published var credentials: PhoneCredentials?
    @Published var projects: [PhoneProject] = []
    @Published var meetings: [PhoneMeeting] = []
    @Published var invitations: [PhoneInvitation] = []
    @Published var memberships: [PhoneMembership] = []
    @Published var message = ""
    @Published var browserToken: String?
    @Published var busy = false
    let api: PhoneAPI?
    private let service: String
    private var generation = 0
    init() {
        let raw = Bundle.main.object(forInfoDictionaryKey: "HALLEAccountOrigin") as? String ?? ""
        let origin = PhoneAPI.validatedOrigin(raw)
        api = origin.map { PhoneAPI(origin: $0) }
        service = "cl.gabriel.hall-e.ios.account." + (origin?.absoluteString ?? "disabled")
        if origin != nil, let data = Self.read(service), let saved = try? JSONDecoder().decode(PhoneCredentials.self, from: data), saved.expiresAt > Date().timeIntervalSince1970 * 1000 { credentials = saved }
    }
    private static func read(_ service: String) -> Data? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "session", kSecReturnData as String: true]
        var result: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess ? result as? Data : nil
    }
    private func store(_ value: PhoneCredentials?) throws {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "session"]
        if let value {
            let data = try JSONEncoder().encode(value)
            let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary)
            if status == errSecItemNotFound {
                var add = q; add[kSecValueData as String] = data; add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw CocoaError(.fileWriteUnknown) }
            } else if status != errSecSuccess { throw CocoaError(.fileWriteUnknown) }
        } else { let status = SecItemDelete(q as CFDictionary); if status != errSecSuccess && status != errSecItemNotFound { throw CocoaError(.fileWriteUnknown) } }
    }
    nonisolated static func pathID(_ value: String) -> Bool { value.range(of: "^[A-Za-z0-9._-]{1,128}$", options: .regularExpression) != nil }
    private func clearSession() throws {
        try store(nil); generation += 1; credentials = nil; projects = []; meetings = []; invitations = []; memberships = []; browserToken = nil
    }
    func expireIfNeeded() {
        guard let session = credentials, session.expiresAt <= Date().timeIntervalSince1970 * 1000 else { return }
        do { try clearSession(); message = "Tu sesión venció. Vuelve a iniciar sesión." }
        catch { message = "No se pudo borrar la sesión del llavero." }
    }
    func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }; busy = true; message = ""; defer { busy = false }
        do {
            if let session = credentials, session.expiresAt <= Date().timeIntervalSince1970 * 1000 { try clearSession(); throw PhoneHTTPError(status: 401) }
            try await action()
        } catch {
            if let http = error as? PhoneHTTPError, http.status == 401, credentials != nil { try? clearSession() }
            message = error.localizedDescription
        }
    }
    func startGoogle() async throws -> URL {
        guard let api else { throw CocoaError(.featureUnsupported) }
        struct Start: Decodable { let url: URL; let pollToken: String }
        let result = try JSONDecoder().decode(Start.self, from: await api.request("POST", "auth/browser/start", body: ["provider": "google", "link": false]))
        guard let c = URLComponents(url: result.url, resolvingAgainstBaseURL: false), c.scheme == "https", c.host == "accounts.google.com", c.port == nil, c.user == nil, c.password == nil, c.fragment == nil, c.path == "/o/oauth2/v2/auth" else { throw CocoaError(.featureUnsupported) }
        browserToken = result.pollToken
        return result.url
    }
    func finishGoogle(_ code: String) async throws {
        guard let api, let browserToken, code.range(of: "^[0-9]{8}$", options: .regularExpression) != nil else { throw CocoaError(.featureUnsupported) }
        let value = try JSONDecoder().decode(PhoneCredentials.self, from: await api.request("POST", "auth/browser/finish", body: ["pollToken": browserToken, "confirmationCode": code]))
        guard !value.token.isEmpty, !value.userId.isEmpty, value.expiresAt > Date().timeIntervalSince1970 * 1000 else { throw PhoneHTTPError(status: 401) }
        try store(value); credentials = value; self.browserToken = nil; try await sync()
    }
    func sync() async throws {
        guard let api, let session = credentials else { return }; let epoch = generation
        struct Identity: Decodable { let userId: String; let expiresAt: Double }
        let identity = try JSONDecoder().decode(Identity.self, from: await api.request("GET", "auth/session", token: session.token))
        guard generation == epoch, credentials?.token == session.token else { return }
        guard identity.userId == session.userId, identity.expiresAt > Date().timeIntervalSince1970 * 1000 else { throw PhoneHTTPError(status: 401) }
        if identity.expiresAt != session.expiresAt {
            let renewed = PhoneCredentials(userId: session.userId, token: session.token, expiresAt: identity.expiresAt, email: session.email)
            try store(renewed)
            credentials = renewed
        }
        struct Projects: Decodable { let projects: [PhoneProject] }
        struct Meetings: Decodable { let meetings: [PhoneMeeting] }
        let p = try JSONDecoder().decode(Projects.self, from: await api.request("GET", "projects", token: session.token))
        let m = try JSONDecoder().decode(Meetings.self, from: await api.request("GET", "meetings", token: session.token, query: [URLQueryItem(name: "transcripts", value: "lazy")]))
        guard generation == epoch, credentials?.token == session.token else { return }
        projects = p.projects.filter { !$0.deleted && !$0.archived && $0.name != nil }
        meetings = m.meetings.filter { !$0.deleted }
        try await syncShared(session: session, epoch: epoch)
    }
    private func syncShared(session: PhoneCredentials, epoch: Int) async throws {
        guard let api else { return }
        invitations = []; memberships = []
        struct Page: Decodable { let invitations: [PhoneInvitation]; let nextCursor: String? }
        struct Memberships: Decodable { let memberships: [PhoneMembership] }
        var all: [PhoneInvitation] = [], cursor: String?
        for _ in 0..<20 {
            var query = [URLQueryItem(name: "limit", value: "100")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let page = try JSONDecoder().decode(Page.self, from: await api.request("GET", "context/invitations/pending", token: session.token, query: query))
            all += page.invitations
            guard let next = page.nextCursor, !next.isEmpty else { cursor = nil; break }
            guard next != cursor else { throw CocoaError(.fileReadCorruptFile) }
            cursor = next
        }
        guard cursor == nil else { throw CocoaError(.fileReadCorruptFile) }
        let found = try JSONDecoder().decode(Memberships.self, from: await api.request("GET", "context/memberships/mine", token: session.token))
        guard generation == epoch, credentials?.token == session.token else { return }
        invitations = all.filter { Self.pathID($0.invitationId) }
        memberships = found.memberships.filter { $0.safe && ($0.status == "active" || $0.status == "pending_approval") }
    }
    func accept(_ invitation: PhoneInvitation) async throws {
        guard let api, let session = credentials, invitations.contains(where: { $0.id == invitation.id }) else { throw CocoaError(.userCancelled) }
        _ = try await api.request("POST", "context/invitations/accept", token: session.token, body: ["invitationId": invitation.id])
        try await sync()
    }
    func sharedMeetings(_ project: PhoneMembership) async throws -> [PhoneSharedMeeting] {
        guard let api, let session = credentials, project.safe, project.status == "active" else { throw CocoaError(.userCancelled) }
        let epoch = generation
        struct Result: Decodable { let meetings: [PhoneSharedMeeting] }
        let data = try await api.request("GET", "context/projects/\(project.projectId)/meetings/shared", token: session.token, query: [URLQueryItem(name: "ownerUserId", value: project.ownerUserId)])
        let result = try JSONDecoder().decode(Result.self, from: data)
        guard generation == epoch, credentials?.token == session.token else { throw CocoaError(.userCancelled) }
        return result.meetings.filter { Self.pathID($0.meetingId) }
    }
    func sharedText(_ project: PhoneMembership, meeting: PhoneSharedMeeting) async throws -> PhoneSharedText {
        guard let api, let session = credentials, project.safe, project.status == "active", Self.pathID(meeting.meetingId) else { throw CocoaError(.userCancelled) }
        let epoch = generation
        struct Result: Decodable { let meeting: PhoneSharedText }
        let data = try await api.request("GET", "context/projects/\(project.projectId)/meetings/shared/\(meeting.meetingId)", token: session.token, query: [URLQueryItem(name: "ownerUserId", value: project.ownerUserId)])
        let result = try JSONDecoder().decode(Result.self, from: data)
        guard generation == epoch, credentials?.token == session.token else { throw CocoaError(.userCancelled) }
        return result.meeting
    }
    func createProject(_ name: String) async throws {
        guard let api, let session = credentials else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        _ = try await api.request("PUT", "projects/" + UUID().uuidString.lowercased(), token: session.token, body: ["baseRevision": 0, "name": name])
        try await sync()
    }
    func createMeeting(_ title: String, project: PhoneProject?) async throws {
        guard let api, let session = credentials else { return }
        let now = Date(), formatter = ISO8601DateFormatter()
        var body: [String: Any] = ["title": title, "startAt": formatter.string(from: now), "endAt": formatter.string(from: now.addingTimeInterval(3600)), "baseRevision": 0, "mutationId": UUID().uuidString.lowercased(), "deleted": false]
        if let project, let name = project.name { body["project"] = ["id": project.id, "name": name] }
        _ = try await api.request("PUT", "meetings/" + UUID().uuidString.lowercased(), token: session.token, body: body)
        try await sync()
    }
    func transcript(_ meeting: PhoneMeeting, _ recording: PhoneRecording) async throws -> String {
        if let text = recording.transcript, !text.isEmpty { return text }
        guard let api, let session = credentials, UUID(uuidString: meeting.id) != nil, UUID(uuidString: recording.id) != nil else { throw CocoaError(.featureUnsupported) }
        let epoch = generation
        let data = try await api.request("GET", "meetings/\(meeting.id)/recordings/\(recording.id)/transcript", token: session.token)
        guard epoch == generation, credentials?.token == session.token, let text = String(data: data, encoding: .utf8) else { throw CocoaError(.userCancelled) }
        return text
    }
    func publish(_ meeting: Meeting, text: String, project: PhoneProject?) async throws {
        guard let api, let session = credentials, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CocoaError(.featureUnsupported) }
        let formatter = ISO8601DateFormatter()
        var body: [String: Any] = ["consent": true, "title": meeting.project, "startAt": formatter.string(from: meeting.date), "endAt": formatter.string(from: meeting.date.addingTimeInterval(1)), "transcript": text]
        if let project, let name = project.name { body["project"] = ["id": project.id, "name": name] }
        guard let id = UUID(uuidString: meeting.id.deletingPathExtension().lastPathComponent) else { throw CocoaError(.fileReadInvalidFileName) }
        _ = try await api.request("PUT", "transcript-archive/\(id.uuidString.lowercased())", token: session.token, body: body)
        try await sync()
    }
    func logout() async throws {
        let old = credentials; try clearSession()
        if let api, let old { _ = try? await api.request("POST", "auth/logout", token: old.token, body: [:]) }
    }
}

struct AccountView: View {
    @ObservedObject var account: PhoneAccount
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var projectName = ""
    @State private var meetingName = ""
    @State private var selectedProject = ""
    @State private var selectedMeeting: PhoneMeeting?
    @State private var selectedInvitation: PhoneInvitation?
    @State private var selectedShared: PhoneMembership?
    var body: some View {
        NavigationStack {
            Form {
                if account.api == nil { Text("Esta versión no tiene configurada la cuenta de Imba.") }
                else if account.credentials == nil {
                    Button("Continuar con Google") { Task { await account.perform { let url = try await account.startGoogle(); openURL(url) } } }
                    if account.browserToken != nil {
                        Text("Después de iniciar sesión en Google, escribe el código de ocho dígitos que aparece en el navegador.")
                        TextField("Código", text: $code).keyboardType(.numberPad)
                        Button("Entrar") { Task { await account.perform { try await account.finishGoogle(code) } } }
                    }
                } else {
                    Section("Cuenta") {
                        Button("Sincronizar") { Task { await account.perform { try await account.sync() } } }
                        Button("Cerrar sesión") { Task { await account.perform { try await account.logout(); dismiss() } } }
                    }
                    if !account.invitations.isEmpty {
                        Section("Invitaciones") {
                            ForEach(account.invitations) { invitation in
                                Button(invitation.projectName ?? "Proyecto") { selectedInvitation = invitation }
                            }
                        }
                    }
                    Section("Compartidos conmigo") {
                        if account.memberships.isEmpty { Text("Aún no hay proyectos compartidos contigo.") }
                        ForEach(account.memberships) { project in
                            Button {
                                if project.status == "active" { selectedShared = project }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(project.projectName.isEmpty ? "Proyecto" : project.projectName)
                                    Text(project.status == "active" ? "Compartido por \(project.sharedByName ?? project.sharedByEmail ?? "otra persona")" : "Esperando aprobación").font(.caption)
                                }
                            }.disabled(project.status != "active")
                        }
                    }
                    Section("Proyectos") {
                        ForEach(account.projects) { Text($0.name ?? "") }
                        TextField("Nombre del proyecto", text: $projectName)
                        Button("Crear proyecto") { Task { await account.perform { try await account.createProject(projectName); projectName = "" } } }.disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Section("Reuniones") {
                        TextField("Nombre de la reunión", text: $meetingName)
                        Picker("Proyecto", selection: $selectedProject) {
                            Text("Sin proyecto").tag("")
                            ForEach(account.projects) { Text($0.name ?? "").tag($0.id) }
                        }
                        Button("Crear reunión") { Task { await account.perform { try await account.createMeeting(meetingName, project: account.projects.first { $0.id == selectedProject }); meetingName = "" } } }.disabled(meetingName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        ForEach(account.meetings) { meeting in Button(meeting.title) { selectedMeeting = meeting } }
                    }
                }
                if account.busy { ProgressView() }
                if !account.message.isEmpty { Text(account.message) }
            }.disabled(account.busy).navigationTitle("Cuenta Imba")
                .toolbar { Button("Listo") { dismiss() } }
                .sheet(item: $selectedMeeting) { AccountMeetingView(account: account, meeting: $0) }
                .sheet(item: $selectedInvitation) { PhoneInvitationView(account: account, invitation: $0) }
                .sheet(item: $selectedShared) { PhoneSharedProjectView(account: account, project: $0) }
                .task { if account.credentials != nil { await account.perform { try await account.sync() } } }
        }
    }
}
struct AccountMeetingView: View {
    @ObservedObject var account: PhoneAccount
    let meeting: PhoneMeeting
    @State private var text = ""
    var body: some View {
        NavigationStack {
            ScrollView { VStack(alignment: .leading, spacing: 16) {
                Text(meeting.project?.name ?? "Sin proyecto")
                ForEach(meeting.recordings) { recording in
                    Button("Ver transcripción") { Task { await account.perform { text = try await account.transcript(meeting, recording) } } }
                }
                Text(text).textSelection(.enabled)
                if !account.message.isEmpty { Text(account.message) }
            }.padding() }.navigationTitle(meeting.title)
        }.onChange(of: account.credentials?.token) { text = "" }
    }
}


struct PhoneInvitationView: View {
    @ObservedObject var account: PhoneAccount
    let invitation: PhoneInvitation
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Text("\(invitation.inviterName ?? invitation.inviterEmail ?? "Una persona") te invita a \(invitation.projectName ?? "un proyecto").")
                Text("Invitación para \(invitation.targetEmail)")
                Text("Acceso: \(invitation.role == "admin" ? "coadministrador" : invitation.role == "guest" ? "invitado" : "miembro")")
                Text(invitation.sharesMeetings == true ? "Este proyecto comparte reuniones con sus miembros." : "El acceso a reuniones depende de lo que comparta la persona dueña del proyecto.")
                if invitation.requiresApproval { Text("La persona dueña debe aprobar tu acceso después de que te unas.") }
                Button("Unirme al proyecto") { Task { await account.perform { try await account.accept(invitation); dismiss() } } }.disabled(account.busy)
                if !account.message.isEmpty { Text(account.message) }
            }.navigationTitle("Revisar invitación").toolbar { Button("Cerrar") { dismiss() } }
        }
    }
}
struct PhoneSharedProjectView: View {
    @ObservedObject var account: PhoneAccount
    let project: PhoneMembership
    @Environment(\.dismiss) private var dismiss
    @State private var meetings: [PhoneSharedMeeting] = []
    @State private var selected: PhoneSharedMeeting?
    var body: some View {
        NavigationStack {
            List {
                if meetings.isEmpty { Text("No hay reuniones compartidas disponibles.") }
                ForEach(meetings) { meeting in Button(meeting.title ?? "Reunión") { selected = meeting } }
                if !account.message.isEmpty { Text(account.message) }
            }.navigationTitle(project.projectName).toolbar { Button("Listo") { dismiss() } }
                .task { await account.perform { meetings = try await account.sharedMeetings(project) } }
                .sheet(item: $selected) { PhoneSharedMeetingView(account: account, project: project, meeting: $0) }
                .onChange(of: account.credentials?.token) { meetings = []; selected = nil; dismiss() }
        }
    }
}
struct PhoneSharedMeetingView: View {
    @ObservedObject var account: PhoneAccount
    let project: PhoneMembership
    let meeting: PhoneSharedMeeting
    @Environment(\.dismiss) private var dismiss
    @State private var content: PhoneSharedText?
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let summary = content?.summaryMd, !summary.isEmpty { Text("Resumen").font(.headline); Text(summary).textSelection(.enabled) }
                    if let content { Text("Transcripción").font(.headline); Text(content.transcriptText).textSelection(.enabled) }
                    if !account.message.isEmpty { Text(account.message) }
                }.padding().frame(maxWidth: .infinity, alignment: .leading)
            }.navigationTitle(meeting.title ?? "Reunión").toolbar { Button("Listo") { dismiss() } }
                .task { await account.perform { content = try await account.sharedText(project, meeting: meeting) } }
                .onChange(of: account.credentials?.token) { content = nil; dismiss() }
        }
    }
}
