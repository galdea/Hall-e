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
        case .invalidCode: return tr("Ingresa exactamente 8 dígitos numéricos.", "Enter exactly 8 digits.")
        case .rejected: return tr("El código es incorrecto o venció. Inicia sesión en Google de nuevo.", "The code is wrong or expired. Sign in with Google again.")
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
        tr("La eliminación de tu cuenta comenzó, pero no se pudo borrar la sesión guardada en este iPhone. Tus grabaciones locales se conservaron.",
           "Your account deletion started, but the session saved on this iPhone couldn't be removed. Your local recordings were kept.")
    }
}

@MainActor final class PhoneAccount: ObservableObject {
    @Published var credentials: PhoneCredentials?
    @Published var projects: [PhoneProject] = []
    @Published var meetings: [PhoneMeeting] = []
    @Published var invitations: [PhoneInvitation] = []
    @Published var memberships: [PhoneMembership] = []
    @Published var message = ""
    /// Whether `message` reports a failure (red) or a confirmation.
    @Published var messageIsError = false
    /// Set after the first complete sync, so empty lists aren't shown as "nothing here" while loading.
    @Published var lastSynced: Date?
    /// Shared projects/invitations: kept on screen while a sync runs, so loading, failure and a real
    /// empty result are distinguishable.
    enum SharedState: Equatable { case idle, loading, loaded, failed }
    @Published private(set) var sharedState: SharedState = .idle
    @Published var browserToken: String?
    @Published var busy = false
    @Published var accountDeletionAvailable = false
    @Published var sharedProjectsAvailable = false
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
        try store(nil); generation += 1; credentials = nil; projects = []; meetings = []; invitations = []; memberships = []; browserToken = nil; accountDeletionAvailable = false; sharedProjectsAvailable = false; calendarSyncAvailable = false; calendarSyncStatus = nil; lastSynced = nil; sharedState = .idle
    }
    func expireIfNeeded() {
        guard let session = credentials, session.expiresAt <= Date().timeIntervalSince1970 * 1000 else { return }
        messageIsError = true
        do { try clearSession(); message = tr("Tu sesión venció. Vuelve a iniciar sesión.", "Your session expired. Sign in again.") }
        catch { message = tr("No se pudo borrar la sesión del llavero.", "The session couldn't be removed from the keychain.") }
    }
    func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }; busy = true; message = ""; messageIsError = false; defer { busy = false }
        do {
            if let session = credentials, session.expiresAt <= Date().timeIntervalSince1970 * 1000 { try clearSession(); throw PhoneHTTPError(status: 401) }
            try await action()
        } catch {
            if let http = error as? PhoneHTTPError, http.status == 401, credentials != nil { try? clearSession() }
            messageIsError = true
            message = error.localizedDescription
        }
    }
    /// Shows a confirmation (not an error) in the account message area.
    func report(_ text: String) {
        messageIsError = false
        message = text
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
        guard let session = credentials else { return }; let epoch = generation
        sharedState = .loading
        do {
            try await syncAll()
        } catch {
            if generation == epoch, credentials?.token == session.token { sharedState = .failed }
            throw error
        }
        // A superseded sync returns early without results; don't leave the section spinning.
        if sharedState == .loading, generation == epoch { sharedState = .idle }
    }
    private func syncAll() async throws {
        guard let api, let session = credentials else { return }; let epoch = generation
        struct Identity: Decodable {
            struct Features: Decodable {
                let accountDeletion: Bool?
                let sharedProjects: Bool?
            }
            let userId: String
            let expiresAt: Double
            let features: Features?
        }
        let identity = try JSONDecoder().decode(Identity.self, from: await api.request("GET", "auth/session", token: session.token))
        guard generation == epoch, credentials?.token == session.token else { return }
        guard identity.userId == session.userId, identity.expiresAt > Date().timeIntervalSince1970 * 1000 else { throw PhoneHTTPError(status: 401) }
        accountDeletionAvailable = identity.features?.accountDeletion == true
        let sharedEnabled = identity.features?.sharedProjects == true
        sharedProjectsAvailable = sharedEnabled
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
        if sharedEnabled {
            try await syncShared(session: session, epoch: epoch)
        } else {
            invitations = []
            memberships = []
            sharedState = .idle
        }
        guard generation == epoch, credentials?.token == session.token else { return }
        lastSynced = Date()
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
        // Keep the current lists until the server answers; clearing them first made a slow or failed
        // request look like "nothing shared with you".
        struct Page: Decodable { let invitations: [PhoneInvitation]; let nextCursor: String? }
        struct Memberships: Decodable { let memberships: [PhoneMembership] }
        do {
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
            sharedState = .loaded
        } catch let http as PhoneHTTPError where http.status == 403 && http.errorCode == "shared_projects_disabled" {
            guard generation == epoch, credentials?.token == session.token else { return }
            sharedProjectsAvailable = false
            invitations = []
            memberships = []
            sharedState = .idle
        }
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
    func sharedBundle(_ project: PhoneMembership) async throws -> PhoneProjectContextBundle {
        guard let api, let session = credentials, project.safe, project.status == "active" else { throw CocoaError(.userCancelled) }
        let epoch = generation
        let bundle = try await api.projectBundle(token: session.token, projectId: project.projectId, ownerUserId: project.ownerUserId)
        guard generation == epoch, credentials?.token == session.token else { throw CocoaError(.userCancelled) }
        return bundle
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
        var body: [String: Any] = ["consent": true, "title": meeting.displayTitle, "startAt": formatter.string(from: meeting.date), "endAt": formatter.string(from: meeting.date.addingTimeInterval(1)), "transcript": text]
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
            generation += 1; credentials = nil; projects = []; meetings = []; invitations = []; memberships = []; browserToken = nil; accountDeletionAvailable = false; sharedProjectsAvailable = false; calendarSyncAvailable = false; calendarSyncStatus = nil; lastSynced = nil; sharedState = .idle
            throw PhoneDeletionCleanupError()
        }
        report(tr("La cuenta se eliminó. Las grabaciones y transcripciones de este iPhone se conservaron.",
                  "The account was deleted. Recordings and transcripts on this iPhone were kept."))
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
    @State private var confirmingLogout = false
    @State private var deletionConfirmation = ""
    private enum Field: Hashable { case code, project, meeting }
    @FocusState private var focused: Field?
    /// The word typed to confirm deletion, in the UI language. The API always receives "DELETE".
    private var deletionWord: String { tr("ELIMINAR", "DELETE") }
    private var deletionConfirmed: Bool {
        deletionConfirmation.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == deletionWord
    }
    var body: some View {
        NavigationStack {
            Form {
                if audio.started != nil || audio.pausedByInterruption || audio.error != nil {
                    Section {
                        RecordingBanner(audio: audio)
                    }
                }
                TranscriptionSettingsSection()
                if account.api == nil {
                    Section(tr("Cuenta de Imba Context", "Imba Context account")) {
                        Text(tr("La cuenta no está disponible en esta versión. Tus grabaciones y transcripciones siguen en este iPhone.",
                                "The account isn't available in this version. Your recordings and transcripts stay on this iPhone."))
                            .foregroundStyle(.secondary)
                    }
                } else if account.credentials == nil {
                    Section(tr("Cuenta de Imba Context", "Imba Context account")) {
                        if account.browserToken == nil {
                            Text(tr("1. Continúa con Google en el navegador.\n2. Copia el código de 8 dígitos.\n3. Pégalo aquí para vincular este iPhone.",
                                    "1. Continue with Google in the browser.\n2. Copy the 8-digit code.\n3. Paste it here to link this iPhone."))
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button(tr("Continuar con Google", "Continue with Google")) { Task { await account.perform { let url = try await account.startGoogle(); openURL(url) } } }
                                .frame(minHeight: 44)
                        } else {
                            Text(tr("Escribe o pega el código de 8 dígitos que aparece en el navegador.",
                                    "Type or paste the 8-digit code shown in the browser."))
                                .font(.subheadline)
                            TextField("00000000", text: $code)
                                .keyboardType(.numberPad)
                                .textContentType(.oneTimeCode)
                                .focused($focused, equals: .code)
                                .onChange(of: code) { _, newValue in
                                    let filtered = String(newValue.filter(\.isNumber).prefix(8))
                                    if filtered != newValue { code = filtered }
                                }
                            Button(tr("Entrar", "Sign in")) {
                                focused = nil
                                Task { await account.perform { try await account.finishGoogle(code) } }
                            }
                            .disabled(code.count != 8)
                            .frame(minHeight: 44)
                            Button(tr("Volver a abrir Google", "Open Google again")) { Task { await account.perform { let url = try await account.startGoogle(); openURL(url) } } }
                                .font(.footnote)
                        }
                    }
                } else {
                    Section(tr("Cuenta de Imba Context", "Imba Context account")) {
                        LabeledContent(tr("Sesión iniciada", "Signed in as")) {
                            Text(account.credentials?.email ?? tr("Cuenta vinculada", "Linked account"))
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Button(tr("Sincronizar", "Sync")) { Task { await account.perform { try await account.sync() } } }
                        Button(tr("Cerrar sesión", "Sign out")) { confirmingLogout = true }
                        if account.accountDeletionAvailable {
                            Button(tr("Eliminar cuenta", "Delete account"), role: .destructive) { deletionConfirmation = ""; showingAccountDeletion = true }
                        }
                    }
                    Section(tr("Protección local", "Local protection")) {
                        Text(tr("Marca como ocupado el mismo horario en los calendarios Google y Outlook que elijas en Apple Calendar. No copia títulos ni invitados.",
                                "Marks the same time as busy in the Google and Outlook calendars you choose in Apple Calendar. It doesn't copy titles or guests."))
                            .font(.caption).foregroundStyle(.secondary)
                        if localProtection.cloudProtectionActive {
                            Text(tr("La protección de cuenta ya está activa. Para evitar bloques duplicados, la sincronización local de este iPhone está pausada.",
                                    "Account protection is already on. To avoid duplicate blocks, local sync on this iPhone is paused."))
                                .font(.caption).foregroundStyle(.secondary)
                        } else if !localProtection.isAuthorized {
                            Button(tr("Conectar calendarios", "Connect calendars")) { Task { await localProtection.requestPermissionAndEnable() } }
                                .frame(minHeight: 44)
                            #if os(iOS)
                            if EKEventStore.authorizationStatus(for: .event) == .denied {
                                Button(tr("Abrir Ajustes", "Open Settings")) {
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
                                        SelectionCheckmarkIcon(isSelected: selected)
                                        Text(calendar.label).foregroundStyle(.primary)
                                        Spacer()
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                            Toggle(tr("Mantener ocupados los horarios", "Keep times busy"), isOn: Binding(
                                get: { localProtection.enabled },
                                set: { value in Task { await localProtection.setEnabled(value) } }
                            ))
                            .disabled(!localProtection.enabled && localProtection.selectedCount < 2)
                            Text(tr("Solo funciona en este iPhone mientras Imba Context está abierto. Al volver a la app, se actualiza la agenda. Las invitaciones directas todavía pueden llegar.",
                                    "Only works on this iPhone while Imba Context is open. The calendar updates when you return to the app. Direct invitations can still arrive."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !localProtection.message.isEmpty {
                            StatusMessage(localProtection.message, kind: localProtection.messageIsError ? .error : .info)
                        }
                        if let date = localProtection.lastUpdated {
                            Text(tr("Actualizada \(date.formatted(date: .omitted, time: .shortened))", "Updated \(date.formatted(date: .omitted, time: .shortened))"))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    if account.calendarSyncAvailable, let status = account.calendarSyncStatus {
                        Section(tr("Protección del calendario", "Calendar protection")) {
                            Text(calendarSyncDescription(status))
                            if status.pending { Text(tr("Hay cambios pendientes de sincronizar.", "Some changes are waiting to sync.")).font(.caption).foregroundStyle(.secondary) }
                            if status.failed { StatusMessage(tr("No se pudo completar la última sincronización.", "The last sync couldn't finish."), kind: .error) }
                            if status.attention > 0 {
                                Text(status.attention == 1
                                     ? tr("Hay 1 elemento que requiere atención.", "1 item needs attention.")
                                     : tr("Hay \(status.attention) elementos que requieren atención.", "\(status.attention) items need attention."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Button(tr("Administrar protección", "Manage protection")) {
                                Task { await account.perform { openURL(try await account.calendarSyncManageURL()) } }
                            }
                        }
                    }
                    if !account.invitations.isEmpty {
                        Section(tr("Invitaciones", "Invitations")) {
                            ForEach(account.invitations) { invitation in
                                Button(invitation.projectName ?? tr("Proyecto", "Project")) { selectedInvitation = invitation }
                            }
                        }
                    }
                    if account.sharedProjectsAvailable || !account.memberships.isEmpty || account.sharedState != .idle {
                        Section(tr("Compartidos conmigo", "Shared with me")) {
                            switch account.sharedState {
                            case .loading:
                                if account.memberships.isEmpty { ProgressView() }
                            case .failed:
                                StatusMessage(account.memberships.isEmpty
                                              ? tr("No pudimos cargar los proyectos compartidos. Toca Sincronizar para intentarlo de nuevo.",
                                                   "We couldn't load shared projects. Tap Sync to try again.")
                                              : tr("No pudimos actualizar los proyectos compartidos. La lista puede estar desactualizada.",
                                                   "We couldn't refresh shared projects. The list may be out of date."),
                                              kind: .error)
                            case .loaded:
                                if account.memberships.isEmpty {
                                    Text(tr("Aún no hay proyectos compartidos contigo.", "No projects have been shared with you yet."))
                                        .foregroundStyle(.secondary)
                                }
                            case .idle:
                                EmptyView()
                            }
                            ForEach(account.memberships) { project in
                                Button {
                                    if project.status == "active" { selectedShared = project }
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(project.projectName.isEmpty ? tr("Proyecto", "Project") : project.projectName)
                                        Text(project.status == "active"
                                             ? tr("Compartido por \(project.sharedByName ?? project.sharedByEmail ?? "otra persona")",
                                                  "Shared by \(project.sharedByName ?? project.sharedByEmail ?? "someone else")")
                                             : tr("Esperando aprobación", "Waiting for approval")).font(.caption)
                                    }
                                }.disabled(project.status != "active")
                            }
                        }
                    }
                    Section(tr("Proyectos", "Projects")) {
                        ForEach(account.projects) { Text($0.name ?? "") }
                        TextField(tr("Nombre del proyecto", "Project name"), text: $projectName)
                            .focused($focused, equals: .project)
                        Button(tr("Crear proyecto", "Create project")) { focused = nil; Task { await account.perform { try await account.createProject(projectName); projectName = "" } } }.disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Section(tr("Reuniones", "Meetings")) {
                        TextField(tr("Nombre de la reunión", "Meeting name"), text: $meetingName)
                            .focused($focused, equals: .meeting)
                        Picker(tr("Proyecto", "Project"), selection: $selectedProject) {
                            Text(tr("Sin proyecto", "No project")).tag("")
                            ForEach(account.projects) { Text($0.name ?? "").tag($0.id) }
                        }
                        Button(tr("Crear reunión", "Create meeting")) { focused = nil; Task { await account.perform { try await account.createMeeting(meetingName, project: account.projects.first { $0.id == selectedProject }); meetingName = "" } } }.disabled(meetingName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        ForEach(account.meetings) { meeting in Button(meeting.title) { selectedMeeting = meeting } }
                    }
                }
                if account.busy { ProgressView() }
                if !account.message.isEmpty { StatusMessage(account.message, kind: account.messageIsError ? .error : .success) }
            }.disabled(account.busy).navigationTitle(tr("Ajustes", "Settings"))
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(tr("Listo", "Done")) { dismiss() }
                    }
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button { focused = nil } label: { Image(systemName: "keyboard.chevron.compact.down") }
                            .accessibilityLabel(tr("Ocultar teclado", "Hide keyboard"))
                    }
                }
                .sheet(item: $selectedMeeting) { AccountMeetingView(account: account, audio: audio, meeting: $0) }
                .sheet(item: $selectedInvitation) { PhoneInvitationView(account: account, invitation: $0) }
                .sheet(item: $selectedShared) { PhoneSharedProjectView(account: account, project: $0) }
                .confirmationDialog(tr("¿Cerrar sesión en este iPhone?", "Sign out on this iPhone?"), isPresented: $confirmingLogout, titleVisibility: .visible) {
                    Button(tr("Cerrar sesión", "Sign out"), role: .destructive) { Task { await account.perform { try await account.logout(); dismiss() } } }
                    Button(tr("Cancelar", "Cancel"), role: .cancel) { }
                } message: {
                    Text(tr("Tus grabaciones y transcripciones se quedan en este iPhone.", "Your recordings and transcripts stay on this iPhone."))
                }
                .alert(tr("¿Eliminar tu cuenta?", "Delete your account?"), isPresented: $showingAccountDeletion) {
                    TextField(tr("Escribe \(deletionWord)", "Type \(deletionWord)"), text: $deletionConfirmation)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    Button(tr("Cancelar", "Cancel"), role: .cancel) { }
                    Button(tr("Eliminar cuenta", "Delete account"), role: .destructive) {
                        // The service contract requires the literal "DELETE"; the person typed the word in their language.
                        guard deletionConfirmed else { return }
                        Task { await account.perform { try await account.deleteAccount(confirmation: "DELETE") } }
                    }.disabled(!deletionConfirmed)
                } message: {
                    Text(tr("Se eliminarán permanentemente tus reuniones y transcripciones de la cuenta y se cerrará la sesión en todos tus dispositivos. Las grabaciones y transcripciones guardadas en este iPhone permanecerán aquí. Escribe \(deletionWord) para confirmar.",
                            "Your meetings and transcripts in the account will be permanently deleted and you'll be signed out on all your devices. Recordings and transcripts saved on this iPhone stay here. Type \(deletionWord) to confirm."))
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
        case "off": mode = tr("Desactivada", "Off")
        case "notify": mode = tr("Avisar antes de aceptar un horario ocupado", "Warn before accepting a busy time")
        case "decline": mode = tr("Rechazar invitaciones que se cruzan", "Decline overlapping invitations")
        case "remove": mode = tr("Retirar los bloques privados de Imba al cancelar", "Remove private Imba blocks on cancel")
        default: mode = tr("Estado de protección no disponible", "Protection status unavailable")
        }
        guard let milliseconds = status.lastSync, milliseconds > 0 else { return mode }
        let date = Date(timeIntervalSince1970: milliseconds / 1000).formatted(date: .abbreviated, time: .shortened)
        return mode + " · " + tr("Última actualización: \(date)", "Last updated: \(date)")
    }
}
struct RecordingBanner: View {
    @ObservedObject var audio: Recorder
    var body: some View {
        // Recording errors raised while Settings is open appear here; closing Settings consumes them
        // so Home doesn't repeat them as an alert.
        if let error = audio.error {
            VStack(alignment: .leading, spacing: 8) {
                StatusMessage(error, kind: .error)
                #if os(iOS)
                if audio.permissionDenied {
                    Button(tr("Abrir Ajustes", "Open Settings")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
                #endif
            }
        }
        if let date = audio.started {
            HStack(spacing: 12) {
                Circle().fill(Color.record).frame(width: 10, height: 10)
                Text(tr("Grabando", "Recording"))
                    .font(.subheadline.bold())
                Text(date, style: .timer).font(.subheadline.monospacedDigit())
                Spacer()
                Button(tr("Detener", "Stop")) { audio.finish() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityLabel(tr("Detener y guardar grabación", "Stop and save recording"))
            }
        } else if audio.pausedByInterruption {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("Grabación en pausa", "Recording paused"))
                        .font(.subheadline.bold())
                    Text(Recorder.formatElapsed(audio.pausedElapsed ?? 0)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button(tr("Reanudar", "Resume")) {
                    Task { await audio.resumeAfterInterruption() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(audio.requesting)
            }
        }
    }
}

struct AccountMeetingView: View {
    @ObservedObject var account: PhoneAccount
    @ObservedObject var audio: Recorder
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    let meeting: PhoneMeeting
    @State private var text = ""
    var body: some View {
        NavigationStack {
            ScrollView { VStack(alignment: .leading, spacing: 16) {
                RecordingBanner(audio: audio)
                Text(meeting.project?.name ?? tr("Sin proyecto", "No project"))
                if let raw = meeting.meetingUrl, let url = MeetingLink.safeURL(raw) {
                    Button {
                        openURL(url)
                    } label: {
                        Text(tr("Abrir reunión", "Open meeting"))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.borderedProminent)
                    Text(tr("iPhone entrega el micrófono a Zoom, Meet o Teams durante la llamada, por lo que no puede grabar en paralelo.",
                            "During the call iPhone gives the microphone to Zoom, Meet or Teams, so it can't record at the same time."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(meeting.recordings) { recording in
                    Button(tr("Ver transcripción", "View transcript")) { Task { await account.perform { text = try await account.transcript(meeting, recording) } } }
                }
                Text(text).textSelection(.enabled)
                if !account.message.isEmpty { StatusMessage(account.message, kind: account.messageIsError ? .error : .success) }
            }.padding() }.navigationTitle(meeting.title)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(tr("Listo", "Done")) { dismiss() } } }
        }.onChange(of: account.credentials?.token) { text = "" }
    }
}


struct PhoneInvitationView: View {
    @ObservedObject var account: PhoneAccount
    let invitation: PhoneInvitation
    @Environment(\.dismiss) private var dismiss
    private var roleLabel: String {
        switch invitation.role {
        case "admin": return tr("coadministrador", "co-admin")
        case "guest": return tr("invitado", "guest")
        default: return tr("miembro", "member")
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                Text(tr("\(invitation.inviterName ?? invitation.inviterEmail ?? "Una persona") te invita a \(invitation.projectName ?? "un proyecto").",
                        "\(invitation.inviterName ?? invitation.inviterEmail ?? "Someone") invited you to \(invitation.projectName ?? "a project")."))
                Text(tr("Invitación para \(invitation.targetEmail)", "Invitation for \(invitation.targetEmail)"))
                Text(tr("Acceso: \(roleLabel)", "Access: \(roleLabel)"))
                Text(invitation.sharesMeetings == true
                     ? tr("Este proyecto comparte reuniones con sus miembros.", "This project shares meetings with its members.")
                     : tr("El acceso a reuniones depende de lo que comparta la persona dueña del proyecto.", "Meeting access depends on what the project owner shares."))
                if invitation.requiresApproval { Text(tr("La persona dueña debe aprobar tu acceso después de que te unas.", "The owner must approve your access after you join.")) }
                Button(tr("Unirme al proyecto", "Join project")) { Task { await account.perform { try await account.accept(invitation); dismiss() } } }.disabled(account.busy)
                if !account.message.isEmpty { StatusMessage(account.message, kind: account.messageIsError ? .error : .success) }
            }.navigationTitle(tr("Revisar invitación", "Review invitation"))
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(tr("Cerrar", "Close")) { dismiss() } } }
        }
    }
}
struct PhoneSharedProjectView: View {
    @ObservedObject var account: PhoneAccount
    let project: PhoneMembership
    @Environment(\.dismiss) private var dismiss
    @State private var meetings: [PhoneSharedMeeting] = []
    @State private var loaded = false
    @State private var selected: PhoneSharedMeeting?
    var body: some View {
        NavigationStack {
            List {
                if !loaded {
                    if account.message.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                } else if meetings.isEmpty {
                    Text(tr("No hay reuniones compartidas disponibles.", "No shared meetings available.")).foregroundStyle(.secondary)
                }
                ForEach(meetings) { meeting in Button(meeting.title ?? tr("Reunión", "Meeting")) { selected = meeting } }
                if !account.message.isEmpty { StatusMessage(account.message, kind: account.messageIsError ? .error : .success) }
            }.navigationTitle(project.projectName)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(tr("Listo", "Done")) { dismiss() } } }
                .task { await load() }
                .refreshable { await load() }
                .sheet(item: $selected) { PhoneSharedMeetingView(account: account, project: project, meeting: $0) }
                .onChange(of: account.credentials?.token) { meetings = []; selected = nil; dismiss() }
        }
    }
    private func load() async {
        await account.perform {
            meetings = try await account.sharedMeetings(project)
            loaded = true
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
                    if content == nil && account.message.isEmpty { ProgressView().frame(maxWidth: .infinity).padding(.top, 24) }
                    if let summary = content?.summaryMd, !summary.isEmpty {
                        Text(tr("Resumen", "Summary")).font(.headline)
                        MarkdownText(source: summary).textSelection(.enabled)
                    }
                    if let content { Text(tr("Transcripción", "Transcript")).font(.headline); Text(content.transcriptText).textSelection(.enabled) }
                    if !account.message.isEmpty { StatusMessage(account.message, kind: account.messageIsError ? .error : .success) }
                }.padding().frame(maxWidth: .infinity, alignment: .leading)
            }.navigationTitle(meeting.title ?? tr("Reunión", "Meeting"))
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(tr("Listo", "Done")) { dismiss() } } }
                .task { await account.perform { content = try await account.sharedText(project, meeting: meeting) } }
                .onChange(of: account.credentials?.token) { content = nil; dismiss() }
        }
    }
}
