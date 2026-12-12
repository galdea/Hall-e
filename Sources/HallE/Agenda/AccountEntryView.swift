import SwiftUI

/// The workspace and Settings share this entry. A calendar choice on one window
/// applies to the same Imba Context owner on every window of this Mac.
@MainActor
struct AccountEntryView<Content: View>: View {
    @State private var model = AccountAgendaModel.shared
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group {
            if DebugFixtures.bypassSignIn {
                content()
            } else if let account = model.account, let owner = model.partition {
                SignedInAccountEntry(account: account, partition: owner, content: content).id(owner)
            } else {
                AccountSignInView()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if DebugFixtures.accountFlow {
                Text("Imba Context Test · synthetic accounts only")
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                    .foregroundStyle(.black).background(Color.yellow)
                    .accessibilityIdentifier("accountQA.banner")
            }
        }
        .task { await model.run(background: true) {} }
    }
}

@MainActor
private struct SignedInAccountEntry<Content: View>: View {
    let account: AccountConnection
    let content: () -> Content
    @AppStorage private var completed: Bool
    private var calendarFallback: Bool {
        !DebugFixtures.isActive && GoogleClientConfig.load()?.canExchange != true
    }

    init(account: AccountConnection, partition: String, @ViewBuilder content: @escaping () -> Content) {
        self.account = account
        self.content = content
        _completed = AppStorage(wrappedValue: false, AccountSetupPreference.key(partition),
            store: DebugFixtures.isActive ? UserDefaults(suiteName: "cl.gabriel.hall-e.debug-fixtures") : .standard)
    }

    var body: some View {
        if completed {
            content()
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(PublicUICopy.text("Connect your calendars", "Conecta tus calendarios")).font(.title.bold())
                    Text(AccountAgendaModel.shared.ownerLabel).foregroundStyle(.secondary).textSelection(.enabled)
                    Text(calendarFallback
                         ? PublicUICopy.text("Choose calendars already connected to this Mac. You can add Google or Microsoft accounts in macOS Internet Accounts.",
                                             "Elige calendarios que ya estén conectados a este Mac. Puedes agregar cuentas de Google o Microsoft en Cuentas de Internet de macOS.")
                         : PublicUICopy.text("Add the Google accounts you want in your schedule. You can also add them later in Account settings.",
                                             "Añade las cuentas de Google que quieras ver en tu agenda. También puedes añadirlas después en los ajustes de la cuenta."))
                    if calendarFallback {
                        MacCalendarSettingsSection(onboardingAccount: account)
                    } else {
                        LinkedGoogleCalendarsView(account: account)
                    }
                    Button(PublicUICopy.text("Continue", "Continuar")) { completed = true }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("accountSetup.continue")
                }
                .padding(32).frame(maxWidth: 610, alignment: .leading)
            }
            .frame(minWidth: 620, minHeight: 420)
        }
    }
}

enum AccountSetupPreference {
    static func key(_ partition: String) -> String { "completed-account-calendar-setup-v1." + partition }
}

@MainActor
struct AccountSignInView: View {
    @State private var showWaitHelp = false
    @State private var model = AccountAgendaModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(PublicUICopy.text("Sign in to Imba Context", "Iniciar sesión en Imba Context")).font(.title.bold())
            Text(PublicUICopy.text("Use the same Google account on your Mac and phone to see your projects, meetings and transcripts.",
                                   "Usa la misma cuenta de Google en tu Mac y en tu teléfono para ver tus proyectos, reuniones y transcripciones."))
            Text(PublicUICopy.text("During the pilot, syncing keeps audio on this Mac. Choosing an external transcription service sends audio to that provider.",
                                   "En el piloto, la sincronización deja el audio en este Mac. Si eliges un servicio externo para transcribir, se enviará el audio a ese proveedor."))
                .font(.caption).foregroundStyle(.secondary)
            if model.endpoint.isEmpty {
                Text(PublicUICopy.text("This build can’t connect to Imba Context accounts. Update Imba Context and reopen the app. Your existing local recordings stay on this Mac.",
                                       "Esta versión no puede conectarse a las cuentas de Imba Context. Actualiza Imba Context y vuelve a abrir la aplicación. Tus grabaciones locales se conservan en este Mac."))
                if !DistributionCapabilities.isMacAppStore {
                    Link(PublicUICopy.text("Check for updates", "Buscar actualizaciones"), destination: CommunityLinks.latestRelease)
                } else {
                    // The App Store edition has no release link to follow, so say where the update is.
                    Text(PublicUICopy.text("Update Imba Context from the Mac App Store. Your local recordings stay on this Mac.",
                                           "Actualiza Imba Context desde la Mac App Store. Tus grabaciones locales se conservan en este Mac."))
                    Button(PublicUICopy.text("Open the Mac App Store", "Abrir la Mac App Store")) {
                        if let url = URL(string: "macappstore://") { NSWorkspace.shared.open(url) }
                    }
                }
            } else {
                AccountSignInControls(linking: false)
            }
            if model.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    if showWaitHelp {
                        Text(PublicUICopy.text("If macOS is asking for Keychain access, review the prompt to continue.",
                                               "Si macOS pide acceso al llavero, revisa el aviso para continuar."))
                            .font(.callout)
                    }
                }
                .task {
                    showWaitHelp = false
                    try? await Task.sleep(for: .seconds(5))
                    if !Task.isCancelled { showWaitHelp = true }
                }
            }
            if !model.message.isEmpty { Text(model.message).font(.callout).textSelection(.enabled) }
        }
        .padding(32).frame(maxWidth: 610, alignment: .leading)
        .frame(minWidth: 620, minHeight: 420)
    }
}

@MainActor
struct AccountSignInControls: View {
    @State private var model = AccountAgendaModel.shared
    let linking: Bool
    @State private var methods: AccountSignInMethods?
    @State private var failedToCheck = false
    @State private var attempt = 0
    /// The email-code path, opened by "Usar otro correo". Starts open when
    /// there is no provider button to open it from, so the staging mailbox and
    /// a service with no browser sign-in show the field directly.
    @State private var showEmail = false

    private func label(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.waitingForBrowser {
                browserAttempt
            } else if model.challenge == nil {
                if let methods {
                    let providers = methods.browserProviders(staging: model.usesStagingMailbox)
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(providers, id: \.self) { provider in
                            Button(linking ? provider.linkTitle : provider.buttonTitle) {
                                Task { await model.run { try await model.startBrowserSignIn(provider) } }
                            }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            .accessibilityIdentifier("accountSignIn.\(provider.rawValue)")
                            .accessibilityLabel(linking ? provider.linkTitle : provider.buttonTitle)
                        }
                        if methods.email {
                            if providers.isEmpty || showEmail {
                                emailForm(staging: model.usesStagingMailbox)
                            } else {
                                // Secondary by design: the picker is the path
                                // nearly everyone takes, and the code in the
                                // mail is the one for everyone else.
                                Button(label("Use another email", "Usar otro correo")) { showEmail = true }
                                    .buttonStyle(.link)
                                    .accessibilityIdentifier("accountSignIn.useEmail")
                                    .accessibilityLabel(label("Sign in with an email code instead",
                                                              "Iniciar sesión con un código enviado al correo"))
                            }
                        }
                    }.disabled(model.busy)
                    if providers.isEmpty && !methods.email {
                        Text(label("Sign-in methods are temporarily unavailable.", "Los métodos de inicio de sesión no están disponibles por el momento."))
                        Button(label("Try again", "Reintentar")) { attempt += 1 }
                    } else if providers.isEmpty && !model.usesStagingMailbox {
                        Text(label("Sign-in with Google or Microsoft is unavailable. Use your email to receive a code.",
                                   "El inicio de sesión con Google o Microsoft no está disponible. Usa tu correo para recibir un código."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if methods.email && model.usesStagingMailbox {
                        Text(label("Request one code per device. Open Imba-Context Staging Code.command on the Mac to read it.",
                                   "Solicita un código por dispositivo. Abre Imba-Context Staging Code.command en el Mac para verlo.")).font(.callout)
                    }
                } else if failedToCheck {
                    Text(label("Couldn’t check available sign-in methods. Check your connection and try again.",
                               "No se pudieron consultar los métodos de inicio de sesión. Comprueba la conexión y vuelve a intentarlo."))
                    Button(label("Try again", "Reintentar")) { attempt += 1 }
                } else {
                    ProgressView(label("Checking sign-in methods…", "Consultando métodos de inicio de sesión…"))
                }
            } else {
                // The code never arrives for some people until they look in the spam folder, and the
                // address it went to is the other half of that answer. The staging mailbox sends no
                // mail at all, and says so in `model.message` instead.
                if !model.usesStagingMailbox {
                    Text(label("We sent a code to \(model.email). Check your inbox and your spam folder.",
                               "Te enviamos un código a \(model.email). Revisa tu bandeja y el spam."))
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                HStack {
                    // Not a secret worth hiding, and hiding it costs the autofill of the code macOS
                    // offers from the Mail message.
                    TextField(label("Email code", "Código del correo"), text: $model.code)
                        .textContentType(.oneTimeCode)
                    Button(linking ? label("Confirm link", "Confirmar vínculo") : label("Sign in", "Iniciar sesión")) {
                        Task { await model.run { try await model.finishEmail() } }
                    }.disabled(model.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(label("Send another code", "Enviar otro código")) {
                        Task { await model.run { try await model.startEmail() } }
                    }
                    Button(label("Cancel", "Cancelar")) { model.resetChallenge() }
                }.disabled(model.busy)
            }
        }
        .task(id: "\(model.endpoint)|\(attempt)") {
            let endpoint = model.endpoint
            methods = nil
            failedToCheck = false
            do {
                let available = try await model.signInMethods(endpoint: endpoint)
                guard !Task.isCancelled, model.endpoint == endpoint else { return }
                methods = available
            } catch {
                guard !Task.isCancelled, model.endpoint == endpoint else { return }
                failedToCheck = true
            }
        }
        .onChange(of: model.usesStagingMailbox, initial: true) { _, staging in
            let tester = "halle-owner@example.test"
            if staging && !linking && model.email.isEmpty { model.email = tester }
            else if !staging && AppPaths.isStaging && model.email == tester { model.email = "" }
        }
    }

    /// What the user sees while a browser attempt is open. The typed code is
    /// always reachable here, not only after the session is dismissed: a
    /// blocked or ignored `ASWebAuthenticationSession` ends in no callback at
    /// all, and the fallback has to be on screen before that is apparent.
    @ViewBuilder private var browserAttempt: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.browserSessionOpen {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(label("Finish signing in in the window that opened.",
                               "Termina de iniciar sesión en la ventana que se abrió."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Text(label("Didn’t come back to Imba Context? Enter the code.",
                       "¿No volviste a Imba Context? Ingresa el código."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                TextField(label("8-digit code from browser", "Código de 8 dígitos del navegador"),
                          text: $model.confirmationCode)
                    .textContentType(.oneTimeCode)
                    .accessibilityIdentifier("accountSignIn.confirmationCode")
                    .accessibilityLabel(label("Eight-digit confirmation code from the browser",
                                              "Código de confirmación de ocho dígitos del navegador"))
                Button(label("Confirm", "Confirmar")) {
                    Task { await model.run { try await model.finishGoogle() } }
                }
                .disabled(model.confirmationCode.count != 8)
                .accessibilityLabel(label("Confirm the code and finish signing in",
                                          "Confirmar el código y terminar de iniciar sesión"))
                Button(label("Cancel", "Cancelar")) { model.resetChallenge() }
                    .accessibilityLabel(label("Cancel this sign-in attempt", "Cancelar este intento de inicio de sesión"))
            }.disabled(model.busy)
        }
    }

    @ViewBuilder private func emailForm(staging: Bool) -> some View {
        HStack {
            TextField(label("Email address", "Correo electrónico"), text: $model.email)
                .accessibilityIdentifier("accountSignIn.email")
                .accessibilityLabel(label("Email address for a sign-in code", "Correo electrónico para recibir un código"))
            Button(linking ? label("Link email", "Vincular correo") : label("Send code", "Enviar código")) {
                Task { await model.run { try await model.startEmail() } }
            }
            .disabled(model.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel(linking ? label("Link this email address", "Vincular este correo electrónico")
                                        : label("Send a sign-in code to this address", "Enviar un código de acceso a esta dirección"))
        }
    }
}

struct AccountSignInMethods: Decodable, Equatable {
    let google: Bool
    let email: Bool
    /// Added by ADR 0012 revision 3. A service that does not advertise it does
    /// not have it, so the button never appears against a server that would
    /// answer `auth/browser/start` with `provider:"microsoft"` by failing.
    let microsoft: Bool

    init(google: Bool, email: Bool, microsoft: Bool = false) {
        self.google = google
        self.email = email
        self.microsoft = microsoft
    }

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case google, email, microsoft }
        let c = try decoder.container(keyedBy: Keys.self)
        google = (try? c.decodeIfPresent(Bool.self, forKey: .google)) == true
        email = (try? c.decodeIfPresent(Bool.self, forKey: .email)) == true
        microsoft = (try? c.decodeIfPresent(Bool.self, forKey: .microsoft)) == true
    }

    /// The providers to show a button for, in the order the buttons appear.
    func browserProviders(staging: Bool) -> [AccountSignInProvider] {
        // The staging mailbox exists so a tester can sign in without a real
        // provider account; its email path is the whole point there.
        guard !staging else { return [] }
        return AccountSignInProvider.allCases.filter { self[$0] }
    }

    subscript(_ provider: AccountSignInProvider) -> Bool {
        switch provider {
        case .google: return google
        case .microsoft: return microsoft
        }
    }
}

extension AccountAgendaModel {
    func signInMethods(endpoint: String) async throws -> AccountSignInMethods {
        let api = api(try AccountAPI.origin(endpoint))
        do {
            return try await api.json(AccountSignInMethods.self, "GET", "auth/methods")
        } catch AccountAgendaError.response(404, _) {
            // Older coordinators have the original sign-in routes and do not advertise methods.
            return .init(google: true, email: true)
        }
    }
}
