import SwiftUI
import EventKit
import GRDB

struct MacCalendarSettingsSection: View {
    @State private var appState = AppState.shared
    @State private var connected = MacCalendarProvider.enabled && MacCalendarProvider.authorized && AppState.shared.accounts.contains(where: { $0.email == MacCalendarProvider.accountID })
    @State private var passiveDiscovery = MacCalendarProvider.passiveDiscoveryStatus()
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Section(PublicUICopy.text("Calendars on this Mac", "Calendarios de este Mac")) {
            if let primary = passiveDiscovery.first {
                HStack(spacing: 8) {
                    Text(PublicUICopy.text("EventKit status", "Estado de EventKit"))
                        .font(.caption.weight(.medium))
                    HalleStatusBadge(
                        text: primary.state.uiLabel,
                        tone: primary.state == .ready ? .success : (primary.state == .denied ? .error : .warning)
                    )
                    Spacer()
                    if primary.state == .ready {
                        Text(PublicUICopy.text("\(passiveDiscovery.count) read-only", "\(passiveDiscovery.count) solo lectura"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Text(PublicUICopy.text("Show calendars from Apple Calendar, including Outlook and iCloud, in this Mac’s schedule.",
                                   "Muestra en la agenda de este Mac los calendarios de Calendario de Apple, incluidos los de Outlook y iCloud."))
            Text(PublicUICopy.text("1. Open Internet Accounts. Add Google for Gmail/Workspace, or Microsoft Exchange for your work or school Outlook/Microsoft 365 account. Enable Calendars. Already added? Check that Calendars is on.",
                                   "1. Abre Cuentas de Internet. Agrega Google para Gmail/Workspace, o Microsoft Exchange para tu cuenta de Outlook/Microsoft 365 del trabajo o de la escuela. Activa Calendarios. ¿Ya la agregaste? Revisa que Calendarios esté activado."))
                .font(.callout).foregroundStyle(.secondary)
            Button(PublicUICopy.text("Open Internet Accounts…", "Abrir Cuentas de Internet…")) { SystemSettingsOpener.openInternetAccounts() }
            Link(PublicUICopy.text("Apple account setup guide ↗", "Guía de configuración de cuentas de Apple ↗"),
                 destination: URL(string: "https://support.apple.com/guide/mac-help/add-an-internet-account-mh43559/mac")!)
            Text(PublicUICopy.text("2. Return here and allow Calendar access. macOS calls this Full Access; Hall-e only reads selected calendars and never edits events.",
                                   "2. Vuelve aquí y permite el acceso a Calendario. macOS lo llama Acceso total; Hall-e solo lee los calendarios seleccionados y nunca edita eventos."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button(connected ? PublicUICopy.text("Refresh connected calendars", "Actualizar calendarios conectados")
                                 : PublicUICopy.text("Allow Calendar access", "Permitir acceso a Calendario")) {
                    Task { await connectOrRefresh() }
                }.disabled(busy)
                if busy { ProgressView().controlSize(.small) }
                Button(PublicUICopy.text("Calendar privacy settings…", "Privacidad de Calendario…")) { SystemSettingsOpener.openCalendarPrivacy() }
            }
            Text(PublicUICopy.text("Teams invitations come from your Microsoft calendar; no separate Teams sign-in is needed. Hall-e imports meeting links, not Teams chats or email messages. Only calendars visible in Apple Calendar can be imported; some organizations restrict this, and a standalone Outlook app sign-in is not enough.",
                                   "Las invitaciones de Teams llegan desde tu calendario de Microsoft; no hace falta iniciar sesión en Teams por separado. Hall-e importa enlaces de reunión, no chats de Teams ni mensajes de correo. Solo se pueden importar los calendarios visibles en Calendario de Apple; algunas organizaciones lo restringen, y no basta con iniciar sesión en la app de Outlook por su cuenta."))
                .font(.caption).foregroundStyle(.secondary)
        }
        // Re-reading the authorization flag costs nothing and is what makes the
        // pane catch up after a trip to System Settings. Re-importing every
        // calendar and syncing does not belong on app activation: switching back
        // to Hall-e for any reason used to spend an EventKit refresh plus a full
        // sync while this pane happened to be open. The pane refreshes when it
        // appears, and "Refresh connected calendars" is the explicit way to ask.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            connected = MacCalendarProvider.enabled && MacCalendarProvider.authorized && AppState.shared.accounts.contains(where: { $0.email == MacCalendarProvider.accountID })
            passiveDiscovery = MacCalendarProvider.passiveDiscoveryStatus()
        }
        // An unstructured Task, as before: a `.task` here would cancel the sync
        // half-way through when the pane closes, which surfaces as a sync error.
        .onAppear {
            passiveDiscovery = MacCalendarProvider.passiveDiscoveryStatus()
            guard MacCalendarProvider.enabled else { return }
            Task { await refresh() }
        }
        if connected {
            Section(PublicUICopy.text("3. Choose calendars for Hall-e", "3. Elige los calendarios para Hall-e")) {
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
                    })).disabled(busy)
                }
                let count = calendars.filter(\.isSelected).count
                Label(count == 0 ? PublicUICopy.text("Choose at least one calendar to show meetings.",
                                                     "Elige al menos un calendario para ver reuniones.")
                                 : PublicUICopy.text("\(count) calendars selected · meetings appear in your workspace.",
                                                     count == 1
                                                     ? "1 calendario seleccionado · las reuniones aparecen en tu espacio de trabajo."
                                                     : "\(count) calendarios seleccionados · las reuniones aparecen en tu espacio de trabajo."),
                      systemImage: count == 0 ? "calendar" : "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(count == 0 ? Color.secondary : Color.green)
                Text(PublicUICopy.text("If you also connected a Google account, select each calendar through only one connection to avoid duplicate meetings.",
                                       "Si también conectaste una cuenta de Google, selecciona cada calendario por una sola conexión para evitar reuniones duplicadas."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if MacCalendarProvider.enabled && appState.accounts.contains(where: { $0.email == MacCalendarProvider.accountID && $0.ownerPartition == AccountAgendaModel.shared.partition }) {
            Section {
                Button(PublicUICopy.text("Disconnect Mac calendars from Hall-e",
                                         "Desconectar de Hall-e los calendarios del Mac"), role: .destructive) {
                    Task {
                        busy = true
                        defer { busy = false }
                        do { try await MacCalendarProvider.shared.disconnect(); connected = false }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(busy)
                Text(PublicUICopy.text("Disconnecting removes Hall-e’s imported calendar cache. Your accounts and events remain in macOS.",
                                       "Al desconectar se elimina la caché de calendarios importados de Hall-e. Tus cuentas y eventos siguen en macOS."))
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
            if MacCalendarProvider.enabled && MacCalendarProvider.authorized && AppState.shared.accounts.contains(where: { $0.email == MacCalendarProvider.accountID }) {
                try await MacCalendarProvider.shared.refreshSources()
                await SyncCoordinator.shared.syncAll()
            } else { try await MacCalendarProvider.shared.connect() }
            connected = MacCalendarProvider.enabled && MacCalendarProvider.authorized && AppState.shared.accounts.contains(where: { $0.email == MacCalendarProvider.accountID })
        } catch { self.error = error.localizedDescription }
    }
    private func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await MacCalendarProvider.shared.refreshSources()
            await SyncCoordinator.shared.syncAll()
        } catch { self.error = error.localizedDescription }
    }
    private func select(_ calendar: CalendarSource, value: Bool) async {
        busy = true; error = nil
        defer { busy = false }
        do {
            guard let owner = AccountAgendaModel.shared.partition else { throw AccountAgendaError.session }
            try await AppDatabase.shared.dbQueue.write { db in
                guard try ConnectedAccount.fetchOne(db, key: calendar.accountEmail)?.ownerPartition == owner else { throw AccountAgendaError.session }
                try db.execute(sql: "UPDATE calendar_source SET isSelected = ? WHERE accountEmail = ? AND calendarId = ?",
                               arguments: [value, calendar.accountEmail, calendar.calendarId])
                if !value {
                    try CalendarEvent.filter(CalendarEvent.Columns.accountEmail == calendar.accountEmail
                        && CalendarEvent.Columns.calendarId == calendar.calendarId).deleteAll(db)
                }
            }
            // Turning one calendar off needs no network: rebuilding the derived
            // agenda drops its meetings and leaves every other account's browsed
            // months intact. Turning one on does need a fetch.
            if value { await SyncCoordinator.shared.syncAll() }
            else { await SyncCoordinator.shared.rebuildAfterSourceChange() }
        } catch { self.error = error.localizedDescription }
    }
}
