import SwiftUI
import GRDB

struct CalendarSettingsView: View {
    @State private var appState = AppState.shared
    @State private var calendarCloud = CalendarCloudState.shared

    /// Mac calendars have their own toggles in Calendar accounts; listing the
    /// pseudo-account here as well would be the same control in two places.
    private var accounts: [ConnectedAccount] {
        appState.accounts.filter { $0.email != MacCalendarProvider.accountID }
    }

    var body: some View {
        Form {
            if let owner = AccountAgendaModel.shared.partition, calendarCloud.owner == owner,
               let snapshot = calendarCloud.snapshot {
                CalendarCloudSection(owner: owner, snapshot: snapshot).id(owner)
            }
            if calendarCloud.problem {
                Section {
                    Text(PublicUICopy.text("Calendar protection status is unavailable. Try again when you're online.",
                                           "No se pudo comprobar la protección del horario. Inténtalo cuando tengas conexión."))
                        .foregroundStyle(.red)
                    Button(PublicUICopy.text("Refresh", "Actualizar")) {
                        Task { await calendarCloud.refresh(owner: AccountAgendaModel.shared.partition) }
                    }
                }
            }
            if accounts.isEmpty {
                if calendarCloud.snapshot == nil {
                    ContentUnavailableView(PublicUICopy.text("No calendar accounts", "Sin cuentas de calendario"),
                                           systemImage: "calendar.badge.exclamationmark",
                                           description: Text(PublicUICopy.text(
                                            "Connect an account before choosing calendars.",
                                            "Conecta una cuenta antes de elegir calendarios.")))
                }
            } else {
                if let owner = AccountAgendaModel.shared.partition,
                   calendarCloud.owner == owner, !calendarCloud.problem,
                   (calendarCloud.unavailable || calendarCloud.snapshot?.active == false || GoogleProtection.read(owner) != nil) {
                    let addresses = accounts.filter { $0.ownerPartition == owner }.map { $0.email.lowercased() }.sorted()
                    if !addresses.isEmpty || GoogleProtection.read(owner) != nil {
                        CalendarProtectionSection(owner: owner, emails: addresses).id(owner)
                    }
                }
                ForEach(accounts) { account in
                    Section(account.displayName ?? account.email) {
                        let calendars = appState.calendars(for: account.email)
                        if calendars.isEmpty {
                            Text(PublicUICopy.text("No calendars loaded. Reconnect this Google account in Account settings.",
                                                   "No se cargaron calendarios. Vuelve a conectar esta cuenta de Google en los ajustes de la cuenta."))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(calendars) { calendar in
                            Toggle(isOn: Binding(get: { calendar.isSelected }, set: { update(calendar, selected: $0) })) {
                                HStack { Circle().fill(Color(hex: calendar.colorHex ?? "") ?? .secondary).frame(width: 9, height: 9); Text(calendar.summary); if calendar.isPrimary { Text(PublicUICopy.text("Primary", "Principal")).font(.caption).foregroundStyle(.secondary) } }
                            }
                        }
                    }
                }
                Section { Button { Task { await SyncCoordinator.shared.syncAll() } } label: { Label(PublicUICopy.text("Refresh calendars", "Actualizar calendarios"), systemImage: "arrow.clockwise") }.disabled(appState.isSyncing) }
            }
        }.formStyle(.grouped)
    }
    private func update(_ source: CalendarSource, selected: Bool) {
        // Async write keeps SQLite I/O off the main actor (this runs in a
        // Toggle setter); the sync only starts once the row is persisted.
        Task {
            try? await AppDatabase.shared.dbQueue.write { db in
                try db.execute(sql: "UPDATE calendar_source SET isSelected = ? WHERE accountEmail = ? AND calendarId = ?", arguments: [selected, source.accountEmail, source.calendarId])
                if !selected {
                    try CalendarEvent.filter(CalendarEvent.Columns.accountEmail == source.accountEmail && CalendarEvent.Columns.calendarId == source.calendarId).deleteAll(db)
                }
            }
            // Turning one calendar off needs no network: rebuilding the derived
            // agenda drops its meetings and leaves every other account's browsed
            // months intact. Turning one on does need a fetch.
            if selected { await SyncCoordinator.shared.syncAll() }
            else { await SyncCoordinator.shared.rebuildAfterSourceChange() }
        }
    }
}
