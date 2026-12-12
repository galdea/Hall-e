import SwiftUI
import EventKit
import GRDB

struct MacCalendarSettingsSection: View {
    @State private var appState = AppState.shared
    @State private var connected: Bool
    @State private var passiveDiscovery = MacCalendarProvider.passiveDiscoveryStatus()
    @State private var busy = false
    @State private var error: String?
    private let onboardingAccount: AccountConnection?

    init(onboardingAccount: AccountConnection? = nil) {
        self.onboardingAccount = onboardingAccount
        let owner = onboardingAccount.map { AccountCalendarCache.partition($0.origin, $0.credentials.userId) }
            ?? AccountAgendaModel.shared.partition
        _connected = State(initialValue: Self.isConnected(owner: owner))
    }

    private var expectedOwner: String? {
        onboardingAccount.map { AccountCalendarCache.partition($0.origin, $0.credentials.userId) }
            ?? AccountAgendaModel.shared.partition
    }
    private var accountIsCurrent: Bool {
        guard let onboardingAccount else { return AccountAgendaModel.shared.partition != nil }
        let model = AccountAgendaModel.shared
        return !onboardingAccount.expired && model.account == onboardingAccount && model.partition == expectedOwner
    }
    private static func isConnected(owner: String?) -> Bool {
        guard let owner else { return false }
        return MacCalendarProvider.enabled && MacCalendarProvider.authorized &&
            AppState.shared.accounts.contains(where: { $0.email == MacCalendarProvider.accountID && $0.ownerPartition == owner })
    }

    var body: some View {
        Section(PublicUICopy.text("Calendars on this Mac", "Calendarios de este Mac")) {
            if passiveDiscovery.first?.state == .denied {
                Text(PublicUICopy.text("Allow Imba Context to read calendars in System Settings.",
                                       "Permite que Imba Context lea tus calendarios en Ajustes del Sistema."))
                Button(PublicUICopy.text("Open Calendar privacy settings", "Abrir permisos de Calendario")) {
                    SystemSettingsOpener.openCalendarPrivacy()
                }
            } else {
                if !connected {
                    Text(PublicUICopy.text("macOS asks for full access. Imba Context only reads the calendars you choose.",
                                           "macOS pide acceso total. Imba Context solo lee los calendarios que elijas."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Button(connected ? PublicUICopy.text("Refresh calendars", "Actualizar calendarios")
                                     : PublicUICopy.text("Use calendars on this Mac", "Usar calendarios de este Mac")) {
                        Task { await connectOrRefresh() }
                    }.disabled(busy)
                    if busy { ProgressView().controlSize(.small) }
                }
            }
            Button(PublicUICopy.text("Add Google or Outlook to this Mac…", "Agregar Google u Outlook a este Mac…")) {
                SystemSettingsOpener.openInternetAccounts()
            }
        }
        // Re-reading the authorization flag costs nothing and is what makes the
        // pane catch up after a trip to System Settings. Re-importing every
        // calendar and syncing does not belong on app activation: switching back
        // to Imba Context for any reason used to spend an EventKit refresh plus a full
        // sync while this pane happened to be open. The pane refreshes when it
        // appears, and "Refresh connected calendars" is the explicit way to ask.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            connected = Self.isConnected(owner: expectedOwner)
            passiveDiscovery = MacCalendarProvider.passiveDiscoveryStatus()
        }
        .onChange(of: expectedOwner) { _, owner in
            connected = Self.isConnected(owner: owner)
        }
        // An unstructured Task, as before: a `.task` here would cancel the sync
        // half-way through when the pane closes, which surfaces as a sync error.
        .onAppear {
            passiveDiscovery = MacCalendarProvider.passiveDiscoveryStatus()
            guard MacCalendarProvider.enabled, accountIsCurrent else { return }
            Task { await refresh() }
        }
        if connected {
            Section(PublicUICopy.text("Choose calendars for Imba Context", "Elige los calendarios para Imba Context")) {
                let calendars = appState.calendars(for: MacCalendarProvider.accountID)
                if calendars.isEmpty {
                    Text(PublicUICopy.text("No calendars found yet. Open Apple Calendar and check that your account has finished syncing, then return and refresh.",
                                           "Aún no se encontraron calendarios. Abre Calendario de Apple y revisa que tu cuenta haya terminado de sincronizar; luego vuelve y actualiza."))
                        .foregroundStyle(.secondary)
                    Button(PublicUICopy.text("Open Apple Calendar", "Abrir Calendario de Apple")) { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app")) }
                }
                ForEach(calendars) { calendar in
                    Toggle(calendar.summary, isOn: Binding(get: { calendar.isSelected }, set: { value in
                        Task { await select(calendar, value: value) }
                    })).disabled(busy || !accountIsCurrent)
                }
                let count = calendars.filter(\.isSelected).count
                Text(count == 0 ? PublicUICopy.text("Choose at least one calendar to show meetings.",
                                                    "Elige al menos un calendario para ver reuniones.")
                                : PublicUICopy.text(count == 1 ? "1 calendar selected" : "\(count) calendars selected",
                                                    count == 1 ? "1 calendario seleccionado" : "\(count) calendarios seleccionados"))
                    .font(.caption).foregroundStyle(.secondary)
                Text(PublicUICopy.text("If you also connected a Google account, select each calendar through only one connection to avoid duplicate meetings.",
                                       "Si también conectaste una cuenta de Google, selecciona cada calendario por una sola conexión para evitar reuniones duplicadas."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if onboardingAccount == nil && MacCalendarProvider.enabled && appState.accounts.contains(where: { $0.email == MacCalendarProvider.accountID && $0.ownerPartition == expectedOwner }) {
            Section {
                Button(PublicUICopy.text("Disconnect Mac calendars from Imba Context",
                                         "Desconectar de Imba Context los calendarios del Mac"), role: .destructive) {
                    Task {
                        busy = true
                        defer { busy = false }
                        do { try await MacCalendarProvider.shared.disconnect(); connected = false }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(busy)
                Text(PublicUICopy.text("Disconnecting removes the calendars Imba Context imported. Your accounts and events stay in macOS.",
                                       "Al desconectar se eliminan los calendarios que Imba Context importó. Tus cuentas y eventos siguen en macOS."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if let error {
            Section { Text(error).foregroundStyle(.red).font(.callout) }
        }

    }

    private func connectOrRefresh() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            guard accountIsCurrent, let expectedOwner else { throw AccountAgendaError.session }
            if Self.isConnected(owner: expectedOwner) {
                try await MacCalendarProvider.shared.refreshSources()
                guard accountIsCurrent, AccountAgendaModel.shared.partition == expectedOwner else { throw AccountAgendaError.session }
                await SyncCoordinator.shared.syncAll()
            } else {
                try await MacCalendarProvider.shared.connect()
            }
            guard accountIsCurrent, AccountAgendaModel.shared.partition == expectedOwner else { throw AccountAgendaError.session }
            connected = Self.isConnected(owner: expectedOwner)
        } catch { self.error = error.localizedDescription }
    }
    private func refresh() async {
        guard !busy, accountIsCurrent else { return }
        busy = true
        defer { busy = false }
        do {
            try await MacCalendarProvider.shared.refreshSources()
            guard accountIsCurrent else { throw AccountAgendaError.session }
            await SyncCoordinator.shared.syncAll()
        } catch { self.error = error.localizedDescription }
    }
    private func select(_ calendar: CalendarSource, value: Bool) async {
        busy = true; error = nil
        defer { busy = false }
        do {
            guard accountIsCurrent, let owner = expectedOwner else { throw AccountAgendaError.session }
            try await AppDatabase.shared.dbQueue.write { db in
                guard try ConnectedAccount.fetchOne(db, key: calendar.accountEmail)?.ownerPartition == owner else { throw AccountAgendaError.session }
                try db.execute(sql: "UPDATE calendar_source SET isSelected = ? WHERE accountEmail = ? AND calendarId = ?",
                               arguments: [value, calendar.accountEmail, calendar.calendarId])
                if !value {
                    try CalendarEvent.filter(CalendarEvent.Columns.accountEmail == calendar.accountEmail
                        && CalendarEvent.Columns.calendarId == calendar.calendarId).deleteAll(db)
                }
            }
            guard accountIsCurrent, AccountAgendaModel.shared.partition == owner else { throw AccountAgendaError.session }
            // Turning one calendar off needs no network: rebuilding the derived
            // agenda drops its meetings and leaves every other account's browsed
            // months intact. Turning one on does need a fetch.
            if value { await SyncCoordinator.shared.syncAll() }
            else { await SyncCoordinator.shared.rebuildAfterSourceChange() }
        } catch { self.error = error.localizedDescription }
    }
}
