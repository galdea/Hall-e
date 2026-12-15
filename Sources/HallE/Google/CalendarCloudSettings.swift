import AppKit
import SwiftUI

struct CalendarCloudSnapshot: Decodable, Equatable {
    struct CalendarAccount: Decodable, Equatable, Identifiable {
        let id: String
        let email: String
        let provider: String
    }
    let accounts: [CalendarAccount]
    let mode: String
    let targets: [String]
    let lastSync: Double?
    let attention: Int
    let pending: Bool
    let failed: Bool
    var trial: Bool? = nil
    var outlookResponses: Bool? = nil
    var availableProviders: [String]? = nil
    var active: Bool { mode != "off" }
    var valid: Bool {
        ["off", "notify", "decline", "remove"].contains(mode)
            && accounts.allSatisfy { !$0.id.isEmpty && ["google", "outlook"].contains($0.provider) }
            && Set(accounts.map(\.id)).count == accounts.count
            && targets.allSatisfy { id in accounts.contains { $0.id == id } }
    }
}

/// One place for the settings route and its form to share the availability check.
@MainActor @Observable
final class CalendarCloudState {
    static let shared = CalendarCloudState()
    private(set) var snapshot: CalendarCloudSnapshot?
    private(set) var owner: String?
    private(set) var unavailable = false
    private(set) var problem = false
    private var generation = 0
    private var loading = false

    static func fetch(_ account: AccountConnection) async throws -> CalendarCloudSnapshot? {
        do {
            let response = try await AccountAgendaModel.shared.api(account.origin).json(
                CalendarCloudSnapshot.self, "GET", "calendar-sync", token: account.credentials.token)
            guard response.valid else { throw AccountAgendaError.invalidResponse }
            return response
        } catch AccountAgendaError.response(404, _) {
            return nil
        }
    }

    func refresh(owner expected: String?) async {
        guard let expected, let account = try? AccountAgendaModel.shared.requireCalendarOwner(expected) else {
            owner = nil; snapshot = nil; unavailable = false; problem = false
            generation += 1
            return
        }
        if owner != expected {
            owner = expected; snapshot = nil; unavailable = false; problem = false
            generation += 1; loading = false
        }
        guard !loading else { return }
        loading = true
        let current = generation
        defer { if generation == current { loading = false } }
        do {
            let result = try await Self.fetch(account)
            guard owner == expected, generation == current, AccountAgendaModel.shared.account == account else { return }
            snapshot = result; unavailable = result == nil; problem = false
        } catch AccountAgendaError.response(401, _) {
            guard owner == expected, generation == current else { return }
            snapshot = nil; unavailable = true; problem = false
        } catch {
            guard owner == expected, generation == current else { return }
            // An uncertain server mode must not enable the old local protection.
            problem = true
        }
    }

    func post(owner expected: String, path: String, body: [String: Any]) async throws -> Data {
        let model = AccountAgendaModel.shared
        let account = try model.requireCalendarOwner(expected)
        let (_, data) = try await model.api(account.origin).request(
            "POST", path, token: account.credentials.token, body: body)
        guard model.account == account, owner == expected else { throw AccountAgendaError.session }
        return data
    }
}

@MainActor
struct CalendarCloudSection: View {
    let owner: String
    let snapshot: CalendarCloudSnapshot
    @State private var cloud = CalendarCloudState.shared
    @State private var local = CalendarProtectionManager.shared
    @State private var chosen = Set<String>()
    @State private var mode = "notify"
    @State private var waiting = false
    @State private var message = ""
    private let timer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()
    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }
    private var notifyOnly: Bool {
        snapshot.trial == true || (snapshot.outlookResponses != true &&
            snapshot.accounts.contains { $0.provider == "outlook" && chosen.contains($0.id) })
    }
    private var localActive: Bool { GoogleProtection.read(owner) != nil }

    var body: some View {
        let _ = local.revision
        Section(t("Protect my time", "Proteger mi horario")) {
            Text(t("Keep your availability aligned across Google and Outlook, even when Imba is closed. Only busy times are copied.",
                   "Mantén tu disponibilidad coordinada entre Google y Outlook, aunque Imba esté cerrada. Solo se copian los horarios ocupados."))
                .font(.callout)
            ForEach(snapshot.accounts) { account in
                HStack {
                    Toggle(isOn: Binding(
                        get: { snapshot.active ? snapshot.targets.contains(account.id) : chosen.contains(account.id) },
                        set: { selected in
                            if selected { chosen.insert(account.id) } else { chosen.remove(account.id) }
                        })) {
                        VStack(alignment: .leading) {
                            Text(account.email)
                            Text(account.provider == "google" ? "Google" : "Outlook").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(snapshot.active || snapshot.pending || waiting)
                    if !snapshot.active && !snapshot.pending {
                        Button(t("Disconnect", "Desconectar")) { disconnect(account) }
                            .disabled(waiting)
                            .accessibilityLabel(t("Disconnect " + account.email, "Desconectar " + account.email))
                    }
                }
            }
            HStack {
                if snapshot.availableProviders?.contains("google") != false {
                    Button(t("Connect Google", "Conectar Google")) { connect("google") }
                }
                if snapshot.availableProviders?.contains("outlook") != false {
                    Button(t("Connect Outlook", "Conectar Outlook")) { connect("outlook") }
                }
            }.disabled(waiting || snapshot.pending)
            if notifyOnly {
                Text(snapshot.trial == true
                     ? t("Test meetings only. No responses will be sent.", "Solo reuniones de prueba. No se enviarán respuestas.")
                     : t("Outlook will only alert you to conflicts.", "Con Outlook solo recibirás avisos de cruces."))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Picker(t("When a new invitation overlaps", "Si llega una invitación que se cruza"), selection: $mode) {
                    Text(t("Decline and notify the organizer", "Rechazar y avisar al organizador")).tag("decline")
                    Text(t("Only alert me", "Solo avisarme")).tag("notify")
                }.disabled(snapshot.mode == "remove" || snapshot.pending || waiting)
            }
            if localActive {
                if snapshot.active {
                    Text(t("Removing this Mac's old busy blocks…", "Quitando los bloques anteriores de este Mac…"))
                        .font(.callout).foregroundStyle(.secondary)
                    Button(t("Retry removal", "Reintentar limpieza")) {
                        Task { await SyncCoordinator.shared.syncAll() }
                    }
                } else {
                    Text(t("First turn off the protection on this Mac and wait until its blocks are removed.",
                           "Primero desactiva la protección de este Mac y espera a que se retiren sus bloques."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if snapshot.mode == "remove" {
                Text(t("Removing the busy blocks…", "Quitando los bloques de ocupado…"))
                if snapshot.failed {
                    Text(t("The cleanup needs attention. Try again.", "La limpieza necesita atención. Inténtalo de nuevo.")).foregroundStyle(.red)
                    Button(t("Retry", "Reintentar")) { save("remove") }.disabled(waiting || snapshot.pending)
                }
            } else {
                HStack {
                    Button(snapshot.active ? t("Apply", "Aplicar") : t("Enable protection", "Activar protección")) { save(notifyOnly ? "notify" : mode) }
                        .disabled(waiting || localActive || snapshot.pending || chosen.count < 2 || chosen.count > 5
                                  || (snapshot.active && snapshot.mode == (notifyOnly ? "notify" : mode)))
                    if snapshot.active {
                        Button(t("Turn off and remove blocks", "Desactivar y quitar bloques")) { save("remove") }
                            .disabled(waiting || snapshot.pending)
                    }
                }
            }
            if snapshot.pending { Text(t("Updating calendars…", "Actualizando calendarios…")).font(.caption) }
            if snapshot.failed { Text(t("The calendars need attention. Check the connections and try again.", "Los calendarios necesitan atención. Revisa las conexiones e inténtalo de nuevo.")).foregroundStyle(.red) }
            if snapshot.attention > 0 {
                Text(t("Some overlaps need your review.", "Algunos cruces necesitan tu revisión.")).foregroundStyle(.secondary)
            }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.red) }
        }
        .task(id: owner) { adopt(snapshot) }
        .onChange(of: snapshot) { _, value in adopt(value) }
        .onReceive(timer) { _ in
            if snapshot.pending { Task { await cloud.refresh(owner: owner) } }
        }
    }

    private func adopt(_ value: CalendarCloudSnapshot) {
        if value.active {
            chosen = Set(value.targets)
            if value.mode == "decline" || value.mode == "notify" { mode = value.mode }
        } else {
            chosen.formIntersection(Set(value.accounts.map(\.id)))
        }
    }

    private func connect(_ provider: String) {
        waiting = true
        Task {
            defer { waiting = false }
            do {
                let data = try await cloud.post(owner: owner, path: "calendar-sync/connect", body: ["provider": provider])
                struct Link: Decodable { let url: URL }
                let url = try JSONDecoder().decode(Link.self, from: data).url
                let signer: AccountSignInProvider = provider == "google" ? .google : .microsoft
                guard signer.accepts(url), NSWorkspace.shared.open(url) else { throw AccountAgendaError.browser }
                message = ""
            } catch { message = t("Could not connect this calendar. Please try again.", "No se pudo conectar este calendario. Inténtalo de nuevo.") }
        }
    }

    private func save(_ desiredMode: String) {
        waiting = true
        Task {
            defer { waiting = false }
            do {
                // Re-read the local setting at action time so a setting changed in
                // another window cannot start both engines simultaneously.
                guard GoogleProtection.read(owner) == nil || desiredMode == "remove" else { throw AccountAgendaError.pending }
                let targets = snapshot.active ? snapshot.targets : snapshot.accounts.map(\.id).filter { chosen.contains($0) }
                _ = try await cloud.post(owner: owner, path: "calendar-sync", body: ["mode": desiredMode, "targets": targets])
                await cloud.refresh(owner: owner)
                message = ""
            } catch { message = t("Could not update protection. Please try again.", "No se pudo actualizar la protección. Inténtalo de nuevo.") }
        }
    }

    private func disconnect(_ account: CalendarCloudSnapshot.CalendarAccount) {
        waiting = true
        Task {
            defer { waiting = false }
            do {
                _ = try await cloud.post(owner: owner, path: "calendar-sync/disconnect", body: ["id": account.id])
                await cloud.refresh(owner: owner)
                message = ""
            } catch { message = t("Could not disconnect this calendar.", "No se pudo desconectar este calendario.") }
        }
    }
}
