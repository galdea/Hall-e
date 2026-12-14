import Foundation
import SwiftUI
import Security
#if os(iOS)
import EventKit
#endif

private enum PhonePairingError: LocalizedError {
    case invalidCode
    case rejected
    var errorDescription: String? {
        switch self {
        case .invalidCode: return "Ingresa exactamente 8 dígitos numéricos."
        case .rejected: return "El código es incorrecto o venció. Inicia sesión en Google de nuevo."
        }
    }
}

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
    let meetingUrl: String?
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
struct PhoneCalendarSyncStatus: Decodable {
    let mode: String
    let pending: Bool
    let failed: Bool
    let attention: Int
    let lastSync: Double?
}
struct PhoneDeletionCleanupError: LocalizedError {
    var errorDescription: String? {
        "La eliminación de tu cuenta comenzó, pero no se pudo borrar la sesión guardada en este iPhone. Tus grabaciones locales se conservaron."
    }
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
    @Published var accountDeletionAvailable = false
    @Published var calendarSyncAvailable = false
    @Published var calendarSyncStatus: PhoneCalendarSyncStatus?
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
        try store(nil); generation += 1; credentials = nil; projects = []; meetings = []; invitations = []; memberships = []; browserToken = nil; accountDeletionAvailable = false; calendarSyncAvailable = false; calendarSyncStatus = nil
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
    func finishGoogle(_ rawCode: String) async throws {
        let code = String(rawCode.filter(\.isNumber).prefix(8))
        guard let api, let browserToken else { throw CocoaError(.featureUnsupported) }
        guard code.count == 8 else { throw PhonePairingError.invalidCode }
        let data: Data
        do {
            data = try await api.request("POST", "auth/browser/finish", body: ["pollToken": browserToken, "confirmationCode": code])
        } catch let http as PhoneHTTPError where http.status == 400 || http.status == 401 || http.status == 404 || http.status == 410 {
            throw PhonePairingError.rejected
        }
        let value = try JSONDecoder().decode(PhoneCredentials.self, from: data)
        guard !value.token.isEmpty, !value.userId.isEmpty, value.expiresAt > Date().timeIntervalSince1970 * 1000 else { throw PhoneHTTPError(status: 401) }
        try store(value); credentials = value; self.browserToken = nil; try await sync()
    }
    func sync() async throws {
        guard let api, let session = credentials else { return }; let epoch = generation
        struct Identity: Decodable {
            struct Features: Decodable { let accountDeletion: Bool? }
            let userId: String
            let expiresAt: Double
            let features: Features?
        }
        let identity = try JSONDecoder().decode(Identity.self, from: await api.request("GET", "auth/session", token: session.token))
        guard generation == epoch, credentials?.token == session.token else { return }
        guard identity.userId == session.userId, identity.expiresAt > Date().timeIntervalSince1970 * 1000 else { throw PhoneHTTPError(status: 401) }
        accountDeletionAvailable = identity.features?.accountDeletion == true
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
    func refreshCalendarSync() async throws {
        guard let api, let session = credentials else {
            calendarSyncAvailable = false
            calendarSyncStatus = nil
            return
        }
        let epoch = generation
        do {
            let data = try await api.request("GET", "calendar-sync", token: session.token)
            let status = try JSONDecoder().decode(PhoneCalendarSyncStatus.self, from: data)
            guard generation == epoch, credentials?.token == session.token else { return }
            calendarSyncStatus = status
            calendarSyncAvailable = true
        } catch let error as PhoneHTTPError where error.status == 404 {
            guard generation == epoch, credentials?.token == session.token else { return }
            calendarSyncStatus = nil
            calendarSyncAvailable = false
        }
    }
    func calendarSyncManageURL() async throws -> URL {
        guard let api, let session = credentials else { throw PhoneHTTPError(status: 401) }
        struct Manage: Decodable { let url: URL }
        let data = try await api.request("POST", "calendar-sync/manage", token: session.token, body: [:])
        let result = try JSONDecoder().decode(Manage.self, from: data)
        guard let components = URLComponents(url: result.url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == api.origin.host?.lowercased(),
              (components.port ?? 443) == (api.origin.port ?? 443),
              components.user == nil, components.password == nil,
              components.query == nil, components.path == "/calendar-sync/manage",
              components.fragment?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            throw CocoaError(.featureUnsupported)
        }
        return result.url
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
    func deleteAccount(confirmation: String) async throws {
        guard let api, let session = credentials, accountDeletionAvailable else { throw CocoaError(.featureUnsupported) }
        let epoch = generation
        try await api.deleteAccount(token: session.token, confirmation: confirmation)
        guard epoch == generation, credentials?.token == session.token else { throw CocoaError(.userCancelled) }
        do { try clearSession() }
        catch {
            generation += 1; credentials = nil; projects = []; meetings = []; invitations = []; memberships = []; browserToken = nil; accountDeletionAvailable = false; calendarSyncAvailable = false; calendarSyncStatus = nil
            throw PhoneDeletionCleanupError()
        }
        message = "La cuenta se eliminó. Las grabaciones y transcripciones de este iPhone se conservaron."
    }
}

struct AccountView: View {
    @ObservedObject var audio: Recorder
    @ObservedObject var account: PhoneAccount
    @ObservedObject var localProtection: LocalCalendarProtection
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var code = ""
    @State private var projectName = ""
    @State private var meetingName = ""
    @State private var selectedProject = ""
    @State private var selectedMeeting: PhoneMeeting?
    @State private var selectedInvitation: PhoneInvitation?
    @State private var selectedShared: PhoneMembership?
    @State private var showingAccountDeletion = false
    @State private var deletionConfirmation = ""
    @FocusState private var codeFocused: Bool
    var body: some View {
        NavigationStack {
            Form {
                if audio.started != nil || audio.pausedByInterruption {
                    Section {
                        RecordingBanner(audio: audio)
                    }
                }
                if account.api == nil { Text("Esta versión no tiene configurada la cuenta de Imba.") }
                else if account.credentials == nil {
                    if account.browserToken == nil {
                        Text("1. Continúa con Google en el navegador.\n2. Copia el código de 8 dígitos.\n3. Pégalo aquí para vincular este iPhone.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button("Continuar con Google") { Task { await account.perform { let url = try await account.startGoogle(); openURL(url) } } }
                            .frame(minHeight: 44)
                    } else {
                        Text("Escribe o pega el código de 8 dígitos que aparece en el navegador.")
                            .font(.subheadline)
                        TextField("00000000", text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .focused($codeFocused)
                            .onChange(of: code) { _, newValue in
                                let filtered = String(newValue.filter(\.isNumber).prefix(8))
                                if filtered != newValue { code = filtered }
                            }
                        Button("Entrar") {
                            codeFocused = false
                            Task { await account.perform { try await account.finishGoogle(code) } }
                        }
                        .disabled(code.count != 8)
                        .frame(minHeight: 44)
                        Button("Volver a abrir Google") { Task { await account.perform { let url = try await account.startGoogle(); openURL(url) } } }
                            .font(.footnote)
                    }
                } else {
                    Section("Cuenta") {
                        Button("Sincronizar") { Task { await account.perform { try await account.sync() } } }
                        Button("Cerrar sesión") { Task { await account.perform { try await account.logout(); dismiss() } } }
                        if account.accountDeletionAvailable {
                            Button("Eliminar cuenta", role: .destructive) { deletionConfirmation = ""; showingAccountDeletion = true }
                        }
                    }
                    Section("Protección local") {
                        Text("Marca como ocupado el mismo horario en los calendarios Google y Outlook que elijas en Apple Calendar. No copia títulos ni invitados.")
                            .font(.caption).foregroundStyle(.secondary)
                        if localProtection.cloudProtectionActive {
                            Text("La protección de cuenta ya está activa. Para evitar bloques duplicados, la sincronización local de este iPhone está pausada.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if !localProtection.isAuthorized {
                            Button("Conectar calendarios") { Task { await localProtection.requestPermissionAndEnable() } }
                                .frame(minHeight: 44)
                            #if os(iOS)
                            if EKEventStore.authorizationStatus(for: .event) == .denied {
                                Button("Abrir Ajustes") {
                                    if let url = URL(string: UIApplication.openSettingsURLString) {
                                        UIApplication.shared.open(url)
                                    }
                                }
                            }
                            #endif
                        } else {
                            ForEach(localProtection.calendars) { calendar in
                                let selected = localProtection.isSelected(calendar.id)
                                Button { Task { await localProtection.toggleCalendar(calendar.id) } } label: {
                                    HStack {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                        Text(calendar.label).foregroundStyle(.primary)
                                        Spacer()
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                            Toggle("Mantener ocupados los horarios", isOn: Binding(
                                get: { localProtection.enabled },
                                set: { value in Task { await localProtection.setEnabled(value) } }
                            ))
                            .disabled(!localProtection.enabled && localProtection.selectedCount < 2)
                            Text("Solo funciona en este iPhone mientras Imba Context está abierto. Al volver a la app, se actualiza la agenda. Las invitaciones directas todavía pueden llegar.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !localProtection.message.isEmpty { Text(localProtection.message).font(.caption).foregroundStyle(.secondary) }
                        if let date = localProtection.lastUpdated {
                            Text("Actualizada \(date.formatted(date: .omitted, time: .shortened))")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    if account.calendarSyncAvailable, let status = account.calendarSyncStatus {
                        Section("Protección del calendario") {
                            Text(calendarSyncDescription(status))
                            if status.pending { Text("Hay cambios pendientes de sincronizar.").font(.caption).foregroundStyle(.secondary) }
                            if status.failed { Text("No se pudo completar la última sincronización.").font(.caption).foregroundStyle(.red) }
                            if status.attention > 0 {
                                Text(status.attention == 1 ? "Hay 1 elemento que requiere atención." : "Hay \(status.attention) elementos que requieren atención.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Button("Administrar protección") {
                                Task { await account.perform { openURL(try await account.calendarSyncManageURL()) } }
                            }
                        }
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
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Listo") { dismiss() }
                    }
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("Listo") { codeFocused = false }
                    }
                }
                .sheet(item: $selectedMeeting) { AccountMeetingView(account: account, audio: audio, meeting: $0) }
                .sheet(item: $selectedInvitation) { PhoneInvitationView(account: account, invitation: $0) }
                .sheet(item: $selectedShared) { PhoneSharedProjectView(account: account, project: $0) }
                .alert("¿Eliminar tu cuenta?", isPresented: $showingAccountDeletion) {
                    TextField("Escribe DELETE", text: $deletionConfirmation)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    Button("Cancelar", role: .cancel) { }
                    Button("Eliminar cuenta", role: .destructive) {
                        Task { await account.perform { try await account.deleteAccount(confirmation: deletionConfirmation) } }
                    }.disabled(deletionConfirmation.trimmingCharacters(in: .whitespacesAndNewlines) != "DELETE")
                } message: {
                    Text("Se eliminarán permanentemente tus reuniones y transcripciones de la cuenta y se cerrará la sesión en todos tus dispositivos. Las grabaciones y transcripciones guardadas en este iPhone permanecerán aquí. Escribe DELETE para confirmar.")
                }
                .task {
                    await localProtection.prepare()
                    await localProtection.configure(ownerID: account.credentials?.userId, isActive: scenePhase == .active, cloudProtectionActive: account.calendarSyncStatus.map { $0.mode != "off" } ?? false)
                    guard account.credentials != nil else { return }
                    await account.perform { try await account.sync() }
                    await account.perform { try await account.refreshCalendarSync() }
                    await localProtection.configure(ownerID: account.credentials?.userId, isActive: scenePhase == .active, cloudProtectionActive: account.calendarSyncStatus.map { $0.mode != "off" } ?? false)
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active, account.credentials != nil else { return }
                    Task {
                        await localProtection.configure(ownerID: account.credentials?.userId, isActive: true, cloudProtectionActive: account.calendarSyncStatus.map { $0.mode != "off" } ?? false)
                        await localProtection.refresh()
                        await account.perform { try await account.refreshCalendarSync() }
                    }
                }
        }
    }
    private func calendarSyncDescription(_ status: PhoneCalendarSyncStatus) -> String {
        let mode: String
        switch status.mode {
        case "off": mode = "Desactivada"
        case "notify": mode = "Avisar antes de aceptar un horario ocupado"
        case "decline": mode = "Rechazar invitaciones que se cruzan"
        case "remove": mode = "Retirar los bloques privados de Imba al cancelar"
        default: mode = "Estado de protección no disponible"
        }
        guard let milliseconds = status.lastSync, milliseconds > 0 else { return mode }
        let date = Date(timeIntervalSince1970: milliseconds / 1000)
        return "\(mode) · Última actualización: \(date.formatted(date: .abbreviated, time: .shortened))"
    }
}
struct RecordingBanner: View {
    @ObservedObject var audio: Recorder
    var body: some View {
        if let date = audio.started {
            HStack(spacing: 12) {
                Circle().fill(Color(rgb: 0xe53935)).frame(width: 10, height: 10)
                Text("Grabando")
                    .font(.subheadline.bold())
                Text(date, style: .timer).font(.subheadline.monospacedDigit())
                Spacer()
                Button("Detener") { audio.finish() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .accessibilityElement(children: .combine)
        } else if audio.pausedByInterruption {
            HStack(spacing: 12) {
                Text("Grabación en pausa")
                    .font(.subheadline.bold())
                Spacer()
                Button("Reanudar") {
                    Task { await audio.resumeAfterInterruption() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }
}

struct AccountMeetingView: View {
    @ObservedObject var account: PhoneAccount
    @ObservedObject var audio: Recorder
    @Environment(\.openURL) private var openURL
    let meeting: PhoneMeeting
    @State private var text = ""
    var body: some View {
        NavigationStack {
            ScrollView { VStack(alignment: .leading, spacing: 16) {
                RecordingBanner(audio: audio)
                Text(meeting.project?.name ?? "Sin proyecto")
                if let raw = meeting.meetingUrl, let url = MeetingLink.safeURL(raw) {
                    Button {
                        openURL(url)
                    } label: {
                        Text("Abrir reunión")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.borderedProminent)
                    Text("iPhone entrega el micrófono a Zoom, Meet o Teams durante la llamada, por lo que no puede grabar en paralelo.")
                        .font(.caption).foregroundStyle(.secondary)
                }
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
