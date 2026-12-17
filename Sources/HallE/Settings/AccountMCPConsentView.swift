import AppKit
import SwiftUI

// HAL-22: Consent card for `halle://mcp-consent?request=<requestId>`.
// Opening a link only ever shows the card; approving takes the person
// pressing "Allow" / "Permitir".

@MainActor
struct MCPConsentServices {
    var isSignedIn: () -> Bool
    var accountLabel: () -> String
    var fetch: (String) async throws -> AccountMCPConsentRequest
    var decide: (AccountMCPConsentRequest, Bool) async throws -> Void
    var onApproved: () -> Void = {}

    static var live: MCPConsentServices {
        let model = AccountAgendaModel.shared
        return MCPConsentServices(
            isSignedIn: {
                guard let account = model.account else { return false }
                return !account.expired
            },
            accountLabel: { model.ownerLabel },
            fetch: { requestId in
                try await model.mcpConsentRequest(requestId)
            },
            decide: { request, approve in
                try await model.decideMCPConsent(request, approve: approve)
            },
            onApproved: {
                NotificationCenter.default.post(name: .mcpClientGrantsDidChange, object: nil)
            }
        )
    }
}

extension Notification.Name {
    static let mcpClientGrantsDidChange = Notification.Name("AccountMCPClientGrantsDidChange")
}

enum MCPConsentFailure: Equatable {
    case brokenLink
    case expired(clientName: String?)
    case sessionExpired
    case unapprovable
    case failed(String)

    var title: String {
        switch self {
        case .brokenLink:
            return PublicUICopy.text("Invalid authorization link", "Enlace de autorización inválido")
        case .expired:
            return PublicUICopy.text("Request expired", "Solicitud caducada")
        case .sessionExpired:
            return PublicUICopy.text("Sign in again", "Vuelve a iniciar sesión")
        case .unapprovable:
            return PublicUICopy.text("Cannot authorize this request", "No se puede autorizar esta solicitud")
        case .failed:
            return PublicUICopy.text("Could not complete authorization", "No se pudo completar la autorización")
        }
    }

    var detail: String {
        switch self {
        case .brokenLink:
            return PublicUICopy.text("Open the connection flow again from your AI tool.",
                                     "Inicia la conexión de nuevo desde tu herramienta de IA.")
        case .expired(let clientName):
            let name = (clientName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? PublicUICopy.text("your AI tool", "tu herramienta de IA")
            return PublicUICopy.text("This request expired. Start the connection again from \(name).",
                                     "Esta solicitud caducó. Inicia la conexión de nuevo desde \(name).")
        case .sessionExpired:
            return PublicUICopy.text("Your Imba Context session ended. Sign in again in Account settings.",
                                     "Tu sesión de Imba Context terminó. Vuelve a iniciar sesión en Ajustes de cuenta.")
        case .unapprovable:
            return PublicUICopy.text("This request asks for an unsupported permission or destination.",
                                     "Esta solicitud pide un permiso o destino no compatible.")
        case .failed(let message):
            return message
        }
    }

    var canRetry: Bool {
        if case .failed = self { return true }
        return false
    }

    var needsAccountSettings: Bool {
        self == .sessionExpired
    }

    init(_ error: Error, clientName: String? = nil) {
        if case AccountAgendaError.session = error {
            self = .sessionExpired
            return
        }
        if case AccountAgendaError.response(let status, let code) = error {
            if status == 401 {
                self = .sessionExpired
                return
            }
            if status == 404 || status == 410 || ["consent_expired", "consent_not_found", "consent_already_decided", "consent_used"].contains(code) {
                self = .expired(clientName: clientName)
                return
            }
            self = .failed(AccountAgendaError.response(status, code).localizedDescription)
            return
        }
        self = .failed(error.localizedDescription)
    }
}

enum MCPConsentState: Equatable {
    case needsSignIn
    case loading
    case confirm(AccountMCPConsentRequest, accountLabel: String)
    case submitting(AccountMCPConsentRequest, approving: Bool, accountLabel: String)
    case decided(clientName: String, approved: Bool)
    case failed(MCPConsentFailure)
}

struct MCPConsentFlow: Equatable {
    enum Event {
        case arrived(signedIn: Bool)
        case loaded(AccountMCPConsentRequest, accountLabel: String)
        case loadFailed(MCPConsentFailure)
        case approvePressed
        case denyPressed
        case decideSucceeded(clientName: String, approved: Bool)
        case decideFailed(MCPConsentFailure)
        case retryPressed
    }

    enum Effect: Equatable {
        case none
        case load(String)
        case decide(AccountMCPConsentRequest, approve: Bool)
    }

    let requestId: String?
    private(set) var state: MCPConsentState

    init(requestId: String?) {
        self.requestId = requestId
        self.state = requestId == nil ? .failed(.brokenLink) : .needsSignIn
    }

    static func brokenLink() -> MCPConsentFlow {
        MCPConsentFlow(requestId: nil)
    }

    mutating func handle(_ event: Event) -> Effect {
        switch event {
        case .arrived(let signedIn):
            guard let requestId else {
                state = .failed(.brokenLink)
                return .none
            }
            // Don't interrupt an in-flight decision or already finished result unless signed out.
            if !signedIn {
                state = .needsSignIn
                return .none
            }
            switch state {
            case .submitting, .decided:
                return .none
            case .needsSignIn, .loading, .confirm, .failed:
                state = .loading
                return .load(requestId)
            }

        case .loaded(let request, let accountLabel):
            if request.isExpired() {
                state = .failed(.expired(clientName: request.displayName))
                return .none
            }
            if !request.isApprovable {
                state = .failed(.unapprovable)
                return .none
            }
            state = .confirm(request, accountLabel: accountLabel)
            return .none

        case .loadFailed(let failure):
            state = .failed(failure)
            return .none

        case .approvePressed:
            guard case .confirm(let request, let label) = state, request.isApprovable else { return .none }
            state = .submitting(request, approving: true, accountLabel: label)
            return .decide(request, approve: true)

        case .denyPressed:
            guard case .confirm(let request, let label) = state else { return .none }
            state = .submitting(request, approving: false, accountLabel: label)
            return .decide(request, approve: false)

        case .decideSucceeded(let clientName, let approved):
            state = .decided(clientName: clientName, approved: approved)
            return .none

        case .decideFailed(let failure):
            state = .failed(failure)
            return .none

        case .retryPressed:
            guard let requestId, case .failed(let failure) = state, failure.canRetry else { return .none }
            state = .loading
            return .load(requestId)
        }
    }
}

@MainActor
@Observable
final class MCPConsentModel {
    private(set) var flow: MCPConsentFlow
    @ObservationIgnored private let services: MCPConsentServices
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private(set) var work: Task<Void, Never>?

    var state: MCPConsentState { flow.state }

    init(flow: MCPConsentFlow, services: MCPConsentServices) {
        self.flow = flow
        self.services = services
    }

    func arrive() { run(flow.handle(.arrived(signedIn: services.isSignedIn()))) }
    func approve() { run(flow.handle(.approvePressed)) }
    func deny() { run(flow.handle(.denyPressed)) }
    func retry() { run(flow.handle(.retryPressed)) }

    private func run(_ effect: MCPConsentFlow.Effect) {
        switch effect {
        case .none:
            return
        case .load(let requestId):
            generation += 1
            let mine = generation
            work = Task { [services] in
                do {
                    let request = try await services.fetch(requestId)
                    guard mine == self.generation else { return }
                    _ = self.flow.handle(.loaded(request, accountLabel: services.accountLabel()))
                } catch {
                    guard mine == self.generation else { return }
                    _ = self.flow.handle(.loadFailed(MCPConsentFailure(error)))
                }
            }
        case .decide(let request, let approve):
            generation += 1
            let mine = generation
            work = Task { [services] in
                do {
                    try await services.decide(request, approve)
                    guard mine == self.generation else { return }
                    _ = self.flow.handle(.decideSucceeded(clientName: request.displayName, approved: approve))
                    if approve { services.onApproved() }
                } catch {
                    guard mine == self.generation else { return }
                    _ = self.flow.handle(.decideFailed(MCPConsentFailure(error, clientName: request.displayName)))
                }
            }
        }
    }
}

@MainActor
final class MCPConsentWindowController: NSWindowController {
    static let shared = MCPConsentWindowController()

    private init() { super.init(window: nil) }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(requestId: String) { present(MCPConsentFlow(requestId: requestId)) }

    func showBrokenLink() { present(.brokenLink()) }

    private func present(_ flow: MCPConsentFlow) {
        let model = MCPConsentModel(flow: flow, services: .live)
        let root = MCPConsentCard(model: model) { [weak self] in self?.close() }
        if window == nil {
            let window = NSWindow(
                // Resizable, with room for the longer Spanish copy: a fixed
                // 440×290 clipped the consent text and its buttons.
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 400),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 440, height: 290)
            window.center()
            self.window = window
        }
        window?.title = PublicUICopy.text("Connect AI tool", "Conectar herramienta de IA")
        window?.contentView = NSHostingView(rootView: root)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct MCPConsentCard: View {
    let model: MCPConsentModel
    let close: () -> Void
    @State private var accountModel = AccountAgendaModel.shared

    private var sessionKey: String {
        guard let account = accountModel.account else { return "" }
        return "\(account.origin.absoluteString)|\(account.credentials.userId)|\(account.credentials.token.hashValue)"
    }

    var body: some View {
        ScrollView { content }
            .frame(minWidth: 440, maxWidth: .infinity, minHeight: 290, maxHeight: .infinity, alignment: .topLeading)
            .background(Grafito.background)
            .grafitoPanel()
            .task(id: sessionKey) { model.arrive() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch model.state {
            case .needsSignIn:
                header("person.crop.circle.badge.questionmark",
                       PublicUICopy.text("Sign in to connect an AI tool", "Inicia sesión para conectar una herramienta de IA"))
                Text(PublicUICopy.text(
                    "Sign in to your Imba Context account first. Then you can review and allow this connection.",
                    "Inicia sesión primero en tu cuenta de Imba Context. Después podrás revisar y permitir esta conexión."
                ))
                .foregroundStyle(Grafito.muted)
                .fixedSize(horizontal: false, vertical: true)
                buttons {
                    Button(PublicUICopy.text("Cancel", "Cancelar")) { close() }
                        .buttonStyle(GrafitoAction(primary: false))
                    Button(PublicUICopy.text("Sign in", "Iniciar sesión")) { openAccountSettings() }
                        .buttonStyle(GrafitoAction())
                }

            case .loading:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(PublicUICopy.text("Checking authorization request…", "Revisando solicitud de autorización…"))
                }
                .frame(maxWidth: .infinity, minHeight: 200)

            case .confirm(let request, let accountLabel):
                consentDetails(request, accountLabel: accountLabel)
                buttons {
                    Button(PublicUICopy.text("Deny", "Denegar")) { model.deny() }
                        .buttonStyle(GrafitoAction(primary: false))
                    Button(PublicUICopy.text("Allow", "Permitir")) { model.approve() }
                        .buttonStyle(GrafitoAction())
                }

            case .submitting(let request, _, let accountLabel):
                consentDetails(request, accountLabel: accountLabel)
                buttons {
                    ProgressView().controlSize(.small)
                    Button(PublicUICopy.text("Deny", "Denegar")) {}
                        .buttonStyle(GrafitoAction(primary: false))
                        .disabled(true)
                    Button(PublicUICopy.text("Allow", "Permitir")) {}
                        .buttonStyle(GrafitoAction())
                        .disabled(true)
                }

            case .decided(let clientName, let approved):
                if approved {
                    header("checkmark.circle.fill",
                           PublicUICopy.text("Access approved", "Acceso autorizado"))
                    Text(verbatim: PublicUICopy.text(
                        "Return to \(clientName).",
                        "Ya puedes volver a \(clientName)."
                    ))
                    .foregroundStyle(Grafito.muted)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    header("xmark.circle",
                           PublicUICopy.text("Access denied", "Acceso denegado"))
                    Text(verbatim: PublicUICopy.text(
                        "\(clientName) was not granted access. You can return to \(clientName).",
                        "No se concedió acceso a \(clientName). Ya puedes volver a \(clientName)."
                    ))
                    .foregroundStyle(Grafito.muted)
                    .fixedSize(horizontal: false, vertical: true)
                }
                buttons {
                    Button(PublicUICopy.text("Close", "Cerrar")) { close() }
                        .buttonStyle(GrafitoAction())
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
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func header(_ symbol: String, _ title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).font(.title2).foregroundStyle(Grafito.accent)
            Text(verbatim: title).font(Grafito.font(19, .medium))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func consentDetails(_ request: AccountMCPConsentRequest, accountLabel: String) -> some View {
        let clientName = request.displayName
        return VStack(alignment: .leading, spacing: 10) {
            header(symbol(for: request.kind),
                   PublicUICopy.text("Allow \(clientName) to connect?", "¿Permitir que \(clientName) se conecte?"))
            Text(verbatim: PublicUICopy.text("Account: \(accountLabel)", "Cuenta: \(accountLabel)"))
                .font(Grafito.font(14, .medium))
                .foregroundStyle(Grafito.text)
            VStack(alignment: .leading, spacing: 4) {
                Text(AccountMCPScope.explanation(for: request.scopes))
                    .font(Grafito.font(14))
                    .foregroundStyle(Grafito.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Text(AccountMCPScope.detailExplanation(for: request.scopes))
                    .font(Grafito.font(13))
                    .foregroundStyle(Grafito.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if request.alreadyGranted {
                Text(AccountMCPScope.hasWrite(request.scopes)
                     ? PublicUICopy.text(
                        "This tool already has an active authorization on this account.",
                        "Esta herramienta ya tiene una autorización activa en esta cuenta."
                     )
                     : PublicUICopy.text(
                        "This tool already has an active read-only authorization on this account.",
                        "Esta herramienta ya tiene una autorización activa de solo lectura en esta cuenta."
                     ))
                .font(Grafito.font(13))
                .foregroundStyle(Grafito.accent)
                .fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: PublicUICopy.text("Redirects to \(request.redirectHost)", "Redirige a \(request.redirectHost)"))
                .font(Grafito.font(12))
                .foregroundStyle(Grafito.muted)
        }
    }

    private func symbol(for kind: AccountMCPClientKind) -> String {
        switch kind {
        case .codex: return "terminal"
        case .claude: return "chevron.left.forwardslash.chevron.right"
        case .antigravity: return "sparkles"
        case .other: return "puzzlepiece.extension"
        }
    }

    private func buttons<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack { Spacer(minLength: 0); HStack(spacing: 10) { Spacer(); content() } }
    }

    private func openAccountSettings() {
        SettingsWindowController.shared.show(section: .account)
    }
}
