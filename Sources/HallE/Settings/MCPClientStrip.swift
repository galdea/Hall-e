import SwiftUI
import AppKit

enum MCPClientStatus: Equatable {
    case absent, available, needsConsent, unverified, connected, review

    static func resolve(_ kind: AccountMCPClientKind, installed: Bool, registration: MCPRegistration,
                        grants: [AccountMCPClientGrant]?, now: Date = Date()) -> Self {
        guard installed else { return .absent }
        switch registration {
        case .missing, .legacy: return .available
        case .conflict: return .review
        case .configured:
            guard let grants else { return .unverified }
            let matching = grants.filter {
                $0.isActive && $0.kind == kind && AccountMCPScope.isExplainable($0.scopes) && $0.scopes.contains(AccountMCPScope.contextRead)
            }
            guard !matching.isEmpty else { return .needsConsent }
            // Server evidence belongs to the account, never a claim about a particular Mac.
            guard let latestUse = matching.compactMap(\.activeUseAt).max(),
                  (0..<900).contains(now.timeIntervalSince(latestUse)) else { return .unverified }
            return .connected
        }
    }

    var label: String {
        switch self {
        case .absent: return PublicUICopy.text("Not detected", "No detectado")
        case .available: return PublicUICopy.text("Available", "Disponible")
        case .needsConsent: return PublicUICopy.text("Needs approval", "Falta autorizar")
        case .unverified: return PublicUICopy.text("Setup · unverified", "Config. sin verificar")
        case .connected: return PublicUICopy.text("Connected", "Conectado")
        case .review: return PublicUICopy.text("Check setup", "Revisar ajustes")
        }
    }
}

/// A one-shot choice, scoped to this launch. Nothing is installed during
/// detection. Closing onboarding without selecting a client queues no work.
@MainActor @Observable
final class MCPSetupIntent {
    static let shared = MCPSetupIntent()
    var selected: AccountMCPClientKind?
    var busy: AccountMCPClientKind?

    func take() -> AccountMCPClientKind? {
        guard busy == nil else { return nil }
        defer { selected = nil }
        return selected
    }
}

@MainActor
struct MCPClientStrip: View {
    enum Placement { case onboarding, calendar, settings }
    let placement: Placement
    @State private var model = AccountAgendaModel.shared
    @State private var clients: [AccountMCPClientKind: Client] = [:]
    @State private var grants: [AccountMCPClientGrant]?
    @State private var intent = MCPSetupIntent.shared
    @State private var messageKind: AccountMCPClientKind?
    private var busy: AccountMCPClientKind? { intent.busy }
    @State private var message: String?
    @State private var revision = 0
    @State private var loadedSession = ""

    private struct Client {
        var icon: NSImage?
        var cli: String?
        var installed: Bool
        var registration: MCPRegistration
    }

    private var session: String {
        guard let account = model.account, !account.expired else { return "" }
        return "\(account.origin.absoluteString)|\(account.credentials.userId)|\(model.features.mcpOAuth)"
    }
    private var enabled: Bool { !session.isEmpty && model.features.mcpOAuth }
    private let kinds: [AccountMCPClientKind] = [.codex, .antigravity, .claude]
    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if enabled || placement == .onboarding || DebugFixtures.isActive {
                if placement == .onboarding {
                    Text(t("Which AI tools can read your calendar?", "¿Qué herramientas de IA pueden leer tu calendario?")).font(.headline)
                    Text(t("Choose a tool to set up when you open the calendar after signing in. You approve read-only access separately.",
                           "Elige una herramienta para configurarla al abrir el calendario después de iniciar sesión. Tú autorizas el acceso de solo lectura."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack(alignment: .top, spacing: 6) {
                    ForEach(kinds) { kind in
                        if let client = clients[kind], loadedSession == session {
                            tile(kind, client)
                        }
                    }
                }
                if let message, loadedSession == session {
                    Text(message).font(.caption).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .task(id: "\(session)|\(revision)") { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .mcpClientGrantsDidChange)) { _ in revision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .hallePopoverWillShow)) { _ in
            if placement == .calendar { revision += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if placement != .calendar && busy == nil { revision += 1 }
        }
    }

    private func tile(_ kind: AccountMCPClientKind, _ client: Client) -> some View {
        let status = MCPClientStatus.resolve(kind, installed: client.installed, registration: client.registration, grants: grants)
        return HStack(alignment: .top, spacing: 5) {
            Group {
                if let icon = client.icon { Image(nsImage: icon).resizable() }
                else { Image(systemName: "terminal").resizable().scaledToFit().foregroundStyle(.secondary) }
            }.frame(width: 21, height: 21).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.caption.weight(.semibold))
                Text(status.label).font(.caption2).foregroundStyle(status == .connected ? HalleUI.successText : Color.secondary)
                if busy == kind {
                    ProgressView().controlSize(.mini)
                } else if placement == .onboarding && session.isEmpty && client.installed {
                    Button(intent.selected == kind ? t("Cancel", "Cancelar") : t("Set up", "Configurar")) {
                        intent.selected = intent.selected == kind ? nil : kind
                    }.buttonStyle(.link).font(.caption)
                } else if (enabled || (DebugFixtures.isActive && placement == .calendar)) && (status == .available || status == .needsConsent) {
                    Button(t("Connect", "Conectar")) { connect(kind, client) }
                        .font(.caption).buttonStyle(.link).disabled(busy != nil || model.busy)
                        .accessibilityIdentifier("mcpOAuth.connect.\(kind.rawValue)")
                        .accessibilityLabel(t("Connect \(kind.title)", "Conectar \(kind.title)"))
                } else if status == .unverified || status == .review {
                    Button(t("Details", "Detalles")) {
                        messageKind = kind
                        message = status == .review
                            ? AccountMCPConnector.Failure.unreadableConfig(kind.configPath).localizedDescription
                            : t("Try asking for today’s meetings. ", "Prueba a pedir las reuniones de hoy. ") + kind.instructions
                    }.font(.caption).buttonStyle(.link)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(status == .connected
              ? t("Recent use on this account, possibly on another Mac.", "Uso reciente en esta cuenta, posiblemente en otro Mac.")
              : status == .unverified ? kind.instructions : status.label)
    }

    private func application(_ kind: AccountMCPClientKind) -> URL? {
        let bundle: String
        switch kind {
        case .codex: bundle = "com.openai.codex"
        case .antigravity: bundle = "com.google.antigravity"
        case .claude, .other: return nil // Claude Desktop and Claude Code are different clients.
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
    }

    private func refresh() async {
        let key = session
        if loadedSession != key { grants = nil; message = nil; messageKind = nil }
        if DebugFixtures.isActive {
            #if DEBUG
            for kind in kinds {
                let icon = application(kind).map { NSWorkspace.shared.icon(forFile: $0.path) }
                clients[kind] = Client(icon: icon, installed: kind != .claude,
                                       registration: kind == .codex && placement != .onboarding ? .configured : .missing)
            }
            loadedSession = key
            #endif
            return
        }
        guard enabled || placement == .onboarding else { return }
        let origin = enabled ? model.account?.origin : nil
        let kinds = self.kinds
        let found = await Task.detached {
            let connector = AccountMCPConnector.live()
            let discovery = LocalCLIDiscovery(home: connector.home)
            let specs = kinds.map { kind in
                LocalCLIDiscovery.Spec(toolId: kind.rawValue, displayName: kind.title,
                    candidatePaths: ["/opt/homebrew/bin/", "/usr/local/bin/", connector.home.path + "/.local/bin/"].map { $0 + kind.command })
            }
            let paths = discovery.discover(specs: specs)
            return kinds.map { kind in
                (kind, paths.first { $0.toolId == kind.rawValue }?.executablePath,
                 origin.map { connector.registration(kind, origin: $0) } ?? .missing)
            }
        }.value
        guard !Task.isCancelled, key == session else { return }
        for (kind, path, registration) in found {
            let app = application(kind)
            let icon = app.map { NSWorkspace.shared.icon(forFile: $0.path) }
            let cli = path.flatMap { URL(fileURLWithPath: $0).lastPathComponent == kind.command ? $0 : nil }
            let bundled = kind == .codex ? app?.appendingPathComponent("Contents/Resources/codex-cli/bin/codex").path : nil
            let executable = cli ?? bundled.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
            clients[kind] = Client(icon: icon, cli: executable, installed: app != nil || path != nil, registration: registration)
        }
        loadedSession = key
        guard enabled else { return }
        let result = try? await model.mcpClientGrants()
        guard !Task.isCancelled, key == session else { return }
        grants = result
        if let kind = messageKind, let client = clients[kind],
           MCPClientStatus.resolve(kind, installed: client.installed, registration: client.registration, grants: result) == .connected {
            message = nil
        }
        if placement == .calendar, let kind = intent.take(), let client = clients[kind], client.installed {
            let status = MCPClientStatus.resolve(kind, installed: true, registration: client.registration, grants: result)
            if status == .available || status == .needsConsent { connect(kind, client) }
        }
    }

    private func connect(_ kind: AccountMCPClientKind, _ client: Client) {
        guard let account = model.account, enabled, busy == nil, !DebugFixtures.isActive else { return }
        let key = session
        intent.busy = kind
        messageKind = kind
        message = kind.instructions
        Task {
            defer { intent.busy = nil; revision += 1 }
            do {
                let metadata = try await MCPOAuthMetadata.discover(origin: account.origin, session: model.contextTransportSession)
                guard key == session, enabled else { return }
                let outcome = try await AccountMCPConnector.live().connect(
                    kind,
                    origin: account.origin,
                    executablePath: client.cli,
                    supportsWrite: metadata.supportsContextWrite
                )
                guard key == session else { return }
                switch outcome {
                case .configured(let next): message = next
                case .manual(let command, let next):
                    message = command.hasPrefix("\"") ? next + "\n" + command
                        : t("Run in Terminal", "Ejecuta en Terminal") + "\n" + command + "\n" + next
                }
            } catch {
                if key == session { message = error.localizedDescription }
            }
        }
    }
}
