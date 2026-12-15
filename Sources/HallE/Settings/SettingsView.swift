import SwiftUI

/// Settings in four places. The sidebar picks the place; a picker in the detail
/// picks the pane inside it. The route rules live in `SettingsNavigation`.
@MainActor
struct SettingsView: View {
    @State private var route: SettingsRoute
    @State private var searchQuery = ""
    @State private var language = AppLanguageStore.shared
    @State private var appState = AppState.shared
    @State private var accountAgenda = AccountAgendaModel.shared
    @State private var calendarCloud = CalendarCloudState.shared

    init(section: SettingsSection? = nil) {
        let requested = section
            ?? ProcessInfo.processInfo.environment["HALLE_DEBUG_SETTINGS_TAB"]
                .flatMap { SettingsSection.resolve(identifier: $0) }
        _route = State(initialValue: requested.map(SettingsRoute.init) ?? .default)
    }

    private var visibility: SettingsVisibility {
        // Mac calendars are chosen in Calendar accounts, so the pseudo-account
        // alone must not reveal a Calendars pane that would repeat them.
        let connected = appState.accounts.filter { $0.email != MacCalendarProvider.accountID }
        return SettingsVisibility(hasAccount: accountAgenda.account != nil,
                                  hasCalendarAccount: !connected.isEmpty || (calendarCloud.owner == accountAgenda.partition && calendarCloud.snapshot != nil))
    }

    /// Panes matching the search box, or every visible pane when it is empty.
    private var matches: [SettingsSection] {
        SettingsNavigation.search(searchQuery, visibility: visibility)
    }

    private var visibleGroups: [SettingsGroup] {
        SettingsGroup.allCases.filter { group in matches.contains { $0.group == group } }
    }

    private func panes(in group: SettingsGroup) -> [SettingsSection] {
        matches.filter { $0.group == group }
    }

    private var groupSelection: Binding<SettingsGroup?> {
        Binding(get: { route.group }, set: { newValue in
            guard let newValue, newValue != route.group else { return }
            if let first = panes(in: newValue).first { route = SettingsRoute(first) }
        })
    }

    @ViewBuilder var body: some View {
        AccountEntryView { signedInSettings }
    }

    private var signedInSettings: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 240)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 820, minHeight: 560)
        .environment(\.locale, language.locale)
        .id(language.language)
        // A deep link, a search, or an account disappearing can all leave the
        // selection outside what the detail picker offers. Normalising in one
        // place keeps the picker's selection among its own tags.
        .task(id: accountAgenda.partition) { await calendarCloud.refresh(owner: accountAgenda.partition) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await calendarCloud.refresh(owner: accountAgenda.partition) }
        }
        .onAppear { normalizeRoute() }
        .onChange(of: searchQuery) { _, _ in normalizeRoute() }
        .onChange(of: visibility) { _, _ in normalizeRoute() }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            TextField(PublicUICopy.text("Search", "Buscar"), text: $searchQuery)
                .textFieldStyle(.roundedBorder)
                .padding(10)
            Divider()
            if visibleGroups.isEmpty {
                Text(PublicUICopy.text("Nothing matches", "Sin resultados"))
                    .foregroundStyle(.secondary)
                    .padding()
                Spacer()
            } else {
                List(visibleGroups, selection: groupSelection) { group in
                    Label(group.title, systemImage: group.symbol).tag(group)
                }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        let siblings = panes(in: route.group)
        VStack(alignment: .leading, spacing: 0) {
            if siblings.count > 1 {
                Picker(PublicUICopy.text("Section", "Sección"), selection: $route.section) {
                    ForEach(siblings) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider()
            }
            pane
        }
        .navigationTitle(route.group.title)
    }

    @ViewBuilder private var pane: some View {
        switch route.section {
        case .general: GeneralSettingsView()
        case .recording: RecordingSettingsView()
        case .calls: BrowserCallsSettingsView()
        case .reminders: NotificationsSettingsView()
        case .transcription: TranscriptionSettingsView()
        case .ai: AISettingsView()
        case .calendars: CalendarSettingsView()
        case .account: PrivateAccountSettingsView { section in
            searchQuery = ""
            route = SettingsRoute(section)
        }
        case .devices: SharedMeetingsView()
        case .notes: NotesSettingsView()
        case .privacy: PrivacySettingsView()
        }
    }

    /// Moves the selection onto a pane that is both visible and showing.
    private func normalizeRoute() {
        let reconciled = SettingsNavigation.reconcile(route, visibility: visibility)
        if matches.contains(reconciled.section) {
            if reconciled != route { route = reconciled }
        } else if let first = matches.first {
            route = SettingsRoute(first)
        } else if reconciled != route {
            route = reconciled
        }
    }
}

/// Language, startup, the setup assistant, and what Imba-Context is. "About" was a
/// place of its own and is three rows; it reads better at the end of General.
private struct GeneralSettingsView: View {
    @State private var launchAtLogin = LaunchAtLogin.isEnabled
    @State private var launchError: String?
    @State private var language = AppLanguageStore.shared

    private func copy(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        Form {
            Section(copy("Language", "Idioma")) {
                Picker(copy("Language", "Idioma"), selection: $language.language) {
                    ForEach(AppLanguage.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
            }
            Section(copy("Startup", "Inicio")) {
                Toggle(copy("Open Imba-Context at login", "Abrir Imba-Context al iniciar sesión"), isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        do {
                            try LaunchAtLogin.set(newValue)
                            launchError = nil
                        } catch {
                            launchError = error.localizedDescription
                            launchAtLogin = LaunchAtLogin.isEnabled
                        }
                    }
                if let launchError {
                    Text(launchError).font(.caption).foregroundStyle(.red)
                }
                Button(copy("Run setup again…", "Volver a la configuración…")) {
                    OnboardingWindowController.shared.show()
                }
            }
            Section(copy("About", "Acerca de")) {
                LabeledContent(copy("Version", "Versión")) {
                    Text(Self.version)
                }
                Link(copy("Check for updates", "Buscar actualizaciones"), destination: CommunityLinks.latestRelease)
                Link(copy("Imba-Context on GitHub", "Imba-Context en GitHub"), destination: CommunityLinks.github)
                Link(copy("Support Imba-Context", "Apoya Imba-Context"), destination: CommunityLinks.support)
                Text(copy("Quit Imba-Context before replacing it in Applications. Your recordings and notes stay on this Mac.",
                          "Cierra Imba-Context antes de reemplazarlo en Aplicaciones. Tus grabaciones y notas permanecen en este Mac."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// Version and build read as one line; two rows for one fact was noise.
    static var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        guard let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty else {
            return short
        }
        return "\(short) (\(build))"
    }
}
