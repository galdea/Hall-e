import AppKit
import SwiftUI
import SystemConfiguration

/// "Conectar IA" in the account settings (ADR 0012, S7a, and HAL-22 OAuth).
/// Absent on a service that offers neither `mcpOAuth` nor `mcp`.
///
/// When `features.mcpOAuth` is on, Codex, Claude Code, and Antigravity connect
/// in one step with per-client consent and revocable OAuth grants (no static
/// secret pasted into configs). Legacy `halle_at_*` tokens remain available to
/// revoke if any are still active, or as the fallback flow when `mcpOAuth` is
/// absent.
@MainActor
struct AccountAgentTokensSection: View {
    @State private var model = AccountAgendaModel.shared
    @State private var label = ""
    @State private var macName: String?
    @State private var tokens: [AccountAgentToken] = []
    @State private var mcpGrants: [AccountMCPClientGrant] = []
    @State private var discoveredTools: [String: DiscoveredTool] = [:]
    @State private var connectingKind: AccountMCPClientKind?
    @State private var connectResult: (kind: AccountMCPClientKind, outcome: AccountMCPConnector.Outcome)?
    @State private var copiedEndpoint = false
    @State private var copiedManualCommand = false
    @State private var created: AccountAgentTokenCreation?
    @State private var loading = false
    @State private var failure: String?
    @State private var copied: AccountAgentTool?
    @State private var revoking: AccountAgentToken?
    @State private var revokingGrant: AccountMCPClientGrant?

    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    private var sessionKey: String {
        guard let account = model.account else { return "" }
        return "\(account.origin.absoluteString)|\(account.credentials.userId)"
    }

    var body: some View {
        if let account = model.account, model.features.mcpOAuth || model.features.mcp {
            Section(t("Connect AI", "Conectar IA")) {
                if model.features.mcpOAuth {
                    oauthSection(account: account)
                } else {
                    legacyTokenSection(account: account)
                }
            }
            .task(id: sessionKey) {
                // Reset transient state from any previous account before loading.
                tokens = []
                mcpGrants = []
                created = nil
                connectResult = nil
                copied = nil
                copiedEndpoint = false
                copiedManualCommand = false
                failure = nil
                if macName == nil || discoveredTools.isEmpty {
                    let discovered = await Task.detached {
                        (Self.computerName(), Dictionary(uniqueKeysWithValues: LocalCLIDiscovery().discover().map { ($0.toolId, $0) }))
                    }.value
                    macName = discovered.0
                    discoveredTools = discovered.1
                    if label.isEmpty { label = AccountAgendaModel.defaultAgentTokenLabel(macName: discovered.0) }
                }
                await reload()
            }
            .onReceive(NotificationCenter.default.publisher(for: .mcpClientGrantsDidChange)) { _ in
                guard model.features.mcpOAuth else { return }
                Task { await reload() }
            }
            .confirmationDialog(t("Revoke this access?", "¿Revocar este acceso?"),
                                isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                                titleVisibility: .visible) {
                Button(t("Revoke", "Revocar"), role: .destructive) {
                    if let token = revoking { revoke(token) }
                    revoking = nil
                }
                Button(t("Cancel", "Cancelar"), role: .cancel) { revoking = nil }
            } message: {
                Text(t("The tool loses access immediately. Its saved configuration stops working.",
                       "La herramienta pierde el acceso de inmediato. Su configuración guardada deja de funcionar."))
            }
            .confirmationDialog(
                t("Revoke \(revokingGrant?.displayName ?? "")?", "¿Revocar \(revokingGrant?.displayName ?? "")?"),
                isPresented: Binding(get: { revokingGrant != nil }, set: { if !$0 { revokingGrant = nil } }),
                titleVisibility: .visible
            ) {
                Button(t("Revoke", "Revocar"), role: .destructive) {
                    if let grant = revokingGrant { revokeGrant(grant) }
                    revokingGrant = nil
                }
                Button(t("Cancel", "Cancelar"), role: .cancel) { revokingGrant = nil }
            } message: {
                Text(t("This tool loses access immediately.", "Esta herramienta pierde el acceso de inmediato."))
            }
        }
    }

    // MARK: - HAL-22 OAuth section

    @ViewBuilder private func oauthSection(account: AccountConnection) -> some View {
        Text(t("Connect Codex, Claude, or Antigravity with one-step sign-in (read-only). You can revoke any tool at any time.",
               "Conecta Codex, Claude o Antigravity en un paso (solo lectura). Puedes revocar cada herramienta cuando quieras."))
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        VStack(alignment: .leading, spacing: 2) {
            Text(t("Account: \(model.ownerLabel)", "Cuenta: \(model.ownerLabel)"))
                .font(.caption.weight(.medium))
            Text(AccountMCPScope.explanation)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        ForEach(AccountMCPClientKind.connectable) { kind in
            clientSetupRow(kind: kind, origin: account.origin)
        }

        if let result = connectResult {
            connectOutcomeView(result.kind, outcome: result.outcome)
        }

        if let endpoint = AccountMCPOAuthSetup.endpoint(origin: account.origin) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t("MCP endpoint", "Dirección MCP")).font(.caption.weight(.medium))
                    Text(endpoint).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button(copiedEndpoint ? t("Copied", "Copiado") : t("Copy URL", "Copiar URL")) {
                    copyToClipboard(endpoint)
                    copiedEndpoint = true
                }
                .controlSize(.small)
            }
        }

        if let failure { Text(failure).font(.callout).foregroundStyle(HalleUI.warningText) }

        if loading {
            ProgressView().controlSize(.small)
        } else if activeGrants.isEmpty {
            Text(t("No AI tool is connected.", "No hay ninguna herramienta de IA conectada."))
                .foregroundStyle(.secondary)
        } else {
            ForEach(activeGrants) { grant in grantRow(grant) }
        }

        if !active.isEmpty {
            DisclosureGroup(t("Legacy token accesses (\(active.count))", "Accesos heredados por token (\(active.count))")) {
                ForEach(active) { token in row(token) }
            }
        }
    }

    @ViewBuilder private func clientSetupRow(kind: AccountMCPClientKind, origin: URL) -> some View {
        let detected = kind.discoveryId.flatMap { discoveredTools[$0] }?.state == .detected
        let existingGrant = activeGrants.first { $0.kind == kind && $0.scopes.contains(AccountMCPScope.contextRead) }
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(kind.title).font(.headline)
                    if existingGrant != nil {
                        Text(t("Authorized", "Autorizado"))
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.green.opacity(0.15), in: Capsule())
                            .foregroundStyle(HalleUI.successText)
                    } else if detected {
                        Text(t("Installed · no access yet", "Instalado · sin acceso aún"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(t("Not detected", "No detectado"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if existingGrant != nil {
                    Text(t("Uses your active read-only authorization on \(model.ownerLabel).",
                           "Reutiliza tu autorización activa de solo lectura en \(model.ownerLabel)."))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if connectingKind == kind {
                ProgressView().controlSize(.small)
            } else {
                Button(existingGrant != nil ? t("Reconnect", "Reconfigurar") : t("Connect", "Conectar")) {
                    connectClient(kind, origin: origin)
                }
                .disabled(model.busy || connectingKind != nil)
                .accessibilityIdentifier("mcpOAuth.connect.\(kind.rawValue)")
            }
        }
    }

    @ViewBuilder private func connectOutcomeView(_ kind: AccountMCPClientKind, outcome: AccountMCPConnector.Outcome) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch outcome {
            case .configured(let nextStep):
                Text(t("\(kind.title) configured", "\(kind.title) configurado")).font(.subheadline.weight(.medium))
                Text(nextStep).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .manual(let command, let nextStep):
                Text(t("Finish connecting \(kind.title)", "Termina de conectar \(kind.title)")).font(.subheadline.weight(.medium))
                Text(nextStep).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(command).font(.caption.monospaced()).textSelection(.enabled)
                    .padding(6).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                Button(copiedManualCommand ? t("Copied", "Copiado") : t("Copy setup", "Copiar configuración")) {
                    copyToClipboard(command)
                    copiedManualCommand = true
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func grantRow(_ grant: AccountMCPClientGrant) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(grant.displayName)
                    Text(t("Read-only", "Solo lectura"))
                        .font(.caption2)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.secondary.opacity(0.15), in: Capsule())
                        .foregroundStyle(.secondary)
                }
                Text(lastUsed(grant.lastUsedAt)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(t("Revoke", "Revocar"), role: .destructive) { revokingGrant = grant }
                .accessibilityIdentifier("mcpOAuth.revoke.\(grant.grantId)")
                .accessibilityLabel(t("Revoke access for \(grant.displayName)",
                                      "Revocar acceso de \(grant.displayName)"))
        }.disabled(model.busy)
    }

    // MARK: - Legacy token section (when mcpOAuth is absent)

    @ViewBuilder private func legacyTokenSection(account: AccountConnection) -> some View {
        Text(t("Give an AI tool read-only access to your meetings and transcripts. You can revoke it at any time.",
               "Dale a una herramienta de IA acceso de solo lectura a tus reuniones y transcripciones. Puedes revocarlo cuando quieras."))
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        if let created {
            setup(created, origin: account.origin)
        } else {
            HStack {
                TextField(t("Name for this access", "Nombre para este acceso"), text: $label)
                    .accessibilityIdentifier("agentToken.label")
                    .accessibilityLabel(t("Name for this AI access", "Nombre para este acceso de IA"))
                Button(t("Create access", "Crear acceso")) { create() }
                    .disabled(model.busy || label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel(t("Create a read-only access token for an AI tool",
                                          "Crear un token de acceso de solo lectura para una herramienta de IA"))
            }
        }
        if let failure { Text(failure).font(.callout).foregroundStyle(HalleUI.warningText) }

        if loading {
            ProgressView().controlSize(.small)
        } else if active.isEmpty {
            Text(t("No AI tool is connected.", "No hay ninguna herramienta de IA conectada."))
                .foregroundStyle(.secondary)
        } else {
            ForEach(active) { token in row(token) }
        }
    }

    private var active: [AccountAgentToken] { tokens.filter(\.isActive) }
    private var activeGrants: [AccountMCPClientGrant] { mcpGrants.filter(\.isActive) }

    /// The one chance to see the token, and the three pastes that use it.
    @ViewBuilder private func setup(_ created: AccountAgentTokenCreation, origin: URL) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("Access created: \(created.label)", "Acceso creado: \(created.label)"))
            Text(t("This is the only time the token is shown. Copy the setup for your tool now.",
                   "Esta es la única vez que se muestra el token. Copia ahora la configuración de tu herramienta."))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let command = AccountAgentSetup.codexEnvironmentCommand(origin: origin) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("Codex: use a shell environment token", "Codex: usar el token en la terminal")).font(.headline)
                    Text(t("Copy the token, then run `read -rs HALLE_MCP_TOKEN; export HALLE_MCP_TOKEN` in your terminal. Paste the token and press Return; it will not appear as you type. Run the registration command below, then start Codex from that same terminal. The token is held in the shell environment and inherited by its child processes, not stored in the registration command; copying it places it on the clipboard.",
                           "Copia el token y ejecuta `read -rs HALLE_MCP_TOKEN; export HALLE_MCP_TOKEN` en la terminal. Pega el token y pulsa Retorno; no se verá al escribir. Ejecuta el comando de registro y abre Codex desde esa misma terminal. El token queda en el entorno de la terminal y lo heredan sus procesos hijos, no queda en el comando de registro; al copiarlo queda en el portapapeles."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(t("Copy token", "Copiar token")) { copyToClipboard(created.token) }
                        Button(t("Copy registration command", "Copiar comando de registro")) { copyToClipboard(command) }
                    }
                }
            }
            ForEach(AccountAgentTool.allCases) { tool in
                if let text = AccountAgentSetup.text(for: tool, origin: origin, token: created.token) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(tool.title).font(.headline)
                            Spacer()
                            Button(copied == tool ? t("Copied", "Copiado") : tool.copyTitle) {
                                copy(text, tool: tool)
                            }
                            .accessibilityIdentifier("agentToken.copy.\(tool.rawValue)")
                            .accessibilityLabel(copied == tool
                                ? t("\(tool.title) setup copied", "Configuración de \(tool.title) copiada")
                                : t("Copy the \(tool.title) setup", "Copiar la configuración de \(tool.title)"))
                        }
                        Text(tool.instruction).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Button(t("Done", "Listo")) {
                // The token leaves memory with the panel; nothing writes it to
                // disk, and it cannot be shown again.
                self.created = nil
                copied = nil
                label = AccountAgendaModel.defaultAgentTokenLabel(macName: macName)
                Task { await reload() }
            }
        }
    }

    @ViewBuilder private func row(_ token: AccountAgentToken) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(token.label.isEmpty ? t("Unnamed access", "Acceso sin nombre") : token.label)
                Text(lastUsed(token.lastUsedAt)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(t("Revoke", "Revocar"), role: .destructive) { revoking = token }
                .accessibilityLabel(t("Revoke the access named \(token.label)",
                                      "Revocar el acceso llamado \(token.label)"))
        }.disabled(model.busy)
    }

    /// "Nunca" is a fact worth stating: an access that was created and never used
    /// is the one most safely revoked.
    private func lastUsed(_ used: Date?) -> String {
        guard let used else { return t("Last used: never", "Último uso: nunca") }
        let stamp = used.formatted(date: .abbreviated, time: .shortened)
        return t("Last used: \(stamp)", "Último uso: \(stamp)")
    }

    private static func computerName() -> String? {
        SCDynamicStoreCopyComputerName(nil, nil) as String?
    }

    private func copy(_ text: String, tool: AccountAgentTool) {
        copyToClipboard(text)
        copied = tool
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = nil
        copiedManualCommand = false
    }

    private func connectClient(_ kind: AccountMCPClientKind, origin: URL) {
        connectingKind = kind
        copiedManualCommand = false
        failure = nil
        let executablePath = kind.discoveryId.flatMap { discoveredTools[$0]?.executablePath }
        let transport = model.contextTransportSession
        Task {
            defer { connectingKind = nil }
            do {
                _ = try await MCPOAuthMetadata.discover(origin: origin, session: transport)
                let outcome = try await AccountMCPConnector.live().connect(kind, origin: origin, executablePath: executablePath)
                connectResult = (kind: kind, outcome: outcome)
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func create() {
        Task {
            await model.run {
                do {
                    created = try await model.createAgentToken(label: label)
                    failure = nil
                } catch {
                    failure = error.localizedDescription
                }
            }
        }
    }

    private func reload() async {
        loading = true
        await model.run {
            do {
                if model.features.mcpOAuth {
                    mcpGrants = try await model.mcpClientGrants()
                    if model.features.mcp {
                        tokens = (try? await model.agentTokens()) ?? []
                    } else {
                        tokens = []
                    }
                } else if model.features.mcp {
                    tokens = try await model.agentTokens()
                    mcpGrants = []
                }
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
        }
        loading = false
    }

    private func revokeGrant(_ grant: AccountMCPClientGrant) {
        Task {
            await model.run {
                do {
                    try await model.revokeMCPClientGrant(grantId: grant.grantId)
                    mcpGrants.removeAll { $0.grantId == grant.grantId }
                    failure = nil
                } catch {
                    failure = error.localizedDescription
                }
            }
        }
    }

    private func revoke(_ token: AccountAgentToken) {
        Task {
            await model.run {
                do {
                    try await model.revokeAgentToken(tokenId: token.tokenId)
                    tokens.removeAll { $0.tokenId == token.tokenId }
                    failure = nil
                } catch {
                    failure = error.localizedDescription
                }
            }
        }
    }
}
