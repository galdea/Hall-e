import SwiftUI

/// In-app editor that creates one Google Calendar event for a chosen account.
/// `GoogleEventService.submit` saves the request before it posts it. A saved request that has not been
/// confirmed stays saved when the editor closes. It is shown read-only and is sent again only when the user asks.
@MainActor
struct GoogleEventEditor: View {
    private enum Phase { case editing, pending(GoogleEventRequest), done(GoogleEventRequest) }
    private static let zones = Array(Set(TimeZone.knownTimeZoneIdentifiers + [TimeZone.current.identifier])).sorted()

    private let service: GoogleEventService
    @Environment(\.dismiss) private var dismiss

    @State private var accounts: [String] = []
    @State private var email = ""
    @State private var canWrite: Bool? = nil
    @State private var calendars: [CalendarListEntry] = []
    @State private var calendarID = ""
    @State private var title = ""
    @State private var start: Date
    @State private var end: Date
    @State private var allDay = false
    @State private var zoneID = TimeZone.current.identifier
    @State private var guests = ""
    @State private var notes = ""
    @State private var phase = Phase.editing
    @State private var busy = false
    @State private var confirmingDiscard = false
    @State private var confirmingSchedule = false
    @State private var conflictRequest: GoogleEventRequest?
    @State private var conflictToken: UUID?
    @State private var message: String? = nil
    @State private var token = UUID() // Changes with the selected identity; async results for an older token are dropped.

    init(day: Date, service: GoogleEventService? = nil) {
        self.service = service ?? .live
        let local = Calendar.current
        _start = State(initialValue: local.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day)
        _end = State(initialValue: local.date(bySettingHour: 10, minute: 0, second: 0, of: day) ?? day)
    }

    private var calendar: Calendar {
        var calendar = Calendar.current
        calendar.timeZone = TimeZone(identifier: zoneID) ?? .current
        return calendar
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker(PublicUICopy.text("Google organizer", "Cuenta organizadora de Google"),
                           selection: Binding(get: { email }, set: { select($0) })) {
                        Text(PublicUICopy.text("Choose an account", "Elegir cuenta")).tag("")
                        ForEach(accounts, id: \.self) { Text($0).tag($0) }
                    }.accessibilityIdentifier("event.accounts")
                    if accounts.isEmpty {
                        Text(PublicUICopy.text("Link a Google calendar account in Imba-Context to create an event.",
                            "Vincula una cuenta de Google Calendar en Imba-Context para crear un evento."))
                    }
                }
                if AccountAgendaModel.shared.account != nil {
                    Button(PublicUICopy.text("Manage Google accounts", "Administrar cuentas de Google")) {
                        SettingsWindowController.shared.show(section: .account)
                    }
                }
                switch phase {
                case .editing:
                    fields.disabled(email.isEmpty)
                case .pending(let request):
                    Section(PublicUICopy.text("Saved but not confirmed. Retrying checks for this same event first.", "Guardado pero sin confirmar. Al reintentar se busca primero este mismo evento.")) {
                        summary(request).accessibilityIdentifier("event.pending")
                        Button(PublicUICopy.text("Forget saved request…", "Descartar solicitud guardada…")) { confirmingDiscard = true }
                            .confirmationDialog(PublicUICopy.text("Have you checked this calendar?", "¿Revisaste este calendario?"),
                                isPresented: $confirmingDiscard, titleVisibility: .visible) {
                                Button(PublicUICopy.text("Forget request", "Descartar solicitud"), role: .destructive) {
                                    busy = true
                                    Task {
                                        do { try await service.discard(request); dismiss() }
                                        catch { message = error.localizedDescription }
                                        busy = false
                                    }
                                }
                            } message: {
                                Text(PublicUICopy.text("This clears the local retry record. Google keeps any event or invitation it already created.",
                                    "Esto borra el reintento local. Google conserva el evento y las invitaciones si ya los creó."))
                            }
                    }
                case .done(let request):
                    Section(PublicUICopy.text("Event created", "Evento creado")) {
                        summary(request).accessibilityIdentifier("event.receipt")
                    }
                }
                if let message {
                    Section {
                        Text(message).foregroundStyle(.secondary).accessibilityIdentifier("event.message")
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(busy)
            Divider()
            actions.padding(12)
        }
        .frame(minWidth: 550, idealWidth: 620, minHeight: 560)
        .alert(PublicUICopy.text("Time already occupied", "Horario ocupado"), isPresented: $confirmingSchedule) {
            Button(PublicUICopy.text("Review time", "Revisar horario"), role: .cancel) { conflictRequest = nil }
            Button(PublicUICopy.text("Book anyway", "Reservar de todos modos")) {
                guard var request = conflictRequest, conflictToken == token, request.email == email else {
                    conflictRequest = nil
                    message = PublicUICopy.text("The account changed. Review the event and try again.", "La cuenta cambió. Revisa el evento e inténtalo de nuevo.")
                    return
                }
                conflictRequest = nil
                request.id = UUID(); request.marker = UUID(); request.acceptScheduleConflict = true
                submit(request, newConfirmedRequest: true)
            }
        } message: {
            Text(PublicUICopy.text("Another activity overlaps this time. Book it anyway?", "Ya tienes otra actividad en ese horario. ¿Quieres reservarlo de todos modos?"))
        }
        .onChange(of: AppState.shared.accounts) { _, _ in
            Task { accounts = (try? await service.accounts()) ?? [] }
        }
        .navigationTitle(PublicUICopy.text("New event", "Nuevo evento"))
        .task {
            do { accounts = try await service.accounts() }
            catch { if email.isEmpty { message = error.localizedDescription } }
        }
        .onChange(of: zoneID) { old, new in
            // Keep the times the user picked and read them in the new zone.
            var from = Calendar.current, to = Calendar.current
            from.timeZone = TimeZone(identifier: old) ?? .current
            to.timeZone = TimeZone(identifier: new) ?? .current
            let keep: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute]
            start = to.date(from: from.dateComponents(keep, from: start)) ?? start
            end = to.date(from: from.dateComponents(keep, from: end)) ?? end
        }
        .onChange(of: start) { _, new in
            if end < new { end = allDay ? new : new.addingTimeInterval(3600) }
        }
        .onChange(of: allDay) { _, on in
            if !on && end <= start { end = start.addingTimeInterval(3600) }
        }
    }

    @ViewBuilder private var fields: some View {
        let parts: DatePickerComponents = allDay ? .date : [.date, .hourAndMinute]
        Section {
            Picker(PublicUICopy.text("Calendar", "Calendario"), selection: $calendarID) {
                Text(PublicUICopy.text("Choose a calendar", "Elige un calendario")).tag("")
                ForEach(calendars, id: \.id) { entry in
                    Text(verbatim: "\(entry.summaryOverride ?? entry.summary ?? entry.id) · \(entry.id)").tag(entry.id)
                }
            }
            .accessibilityIdentifier("event.calendar")
            if !calendarID.isEmpty {
                Text(PublicUICopy.text("Shown in Imba-Context when this calendar is enabled in Settings.",
                    "Visible en Imba-Context cuando este calendario está activado en Configuración."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextField(PublicUICopy.text("Title", "Título"), text: $title)
                .accessibilityIdentifier("event.title")
        }
        Section {
            Toggle(PublicUICopy.text("All day", "Todo el día"), isOn: $allDay)
                .accessibilityIdentifier("event.allDay")
            DatePicker(allDay ? PublicUICopy.text("First day", "Primer día") : PublicUICopy.text("Starts", "Inicio"), selection: $start, displayedComponents: parts)
                .accessibilityIdentifier("event.start")
            DatePicker(allDay ? PublicUICopy.text("Last day", "Último día") : PublicUICopy.text("Ends", "Fin"), selection: $end, displayedComponents: parts)
                .accessibilityIdentifier("event.end")
            Picker(PublicUICopy.text("Time zone", "Zona horaria"), selection: $zoneID) {
                ForEach(Self.zones, id: \.self) { Text($0).tag($0) }
            }
            .accessibilityIdentifier("event.zone")
        }
        .environment(\.timeZone, calendar.timeZone)
        .environment(\.calendar, calendar)
        Section {
            TextField(PublicUICopy.text("Guests", "Invitados"), text: $guests,
                      prompt: Text(PublicUICopy.text("Emails separated by comma, semicolon or new line", "Correos separados por coma, punto y coma o salto de línea")),
                      axis: .vertical)
                .lineLimit(1...4)
                .accessibilityIdentifier("event.guests")
            TextField(PublicUICopy.text("Description (optional)", "Descripción (opcional)"), text: $notes, axis: .vertical)
                .lineLimit(2...6)
                .accessibilityIdentifier("event.notes")
        }
    }

    private var actions: some View {
        HStack {
            // Closing never submits; a saved request stays saved for the next time the editor opens.
            Button(PublicUICopy.text("Close", "Cerrar")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("event.close")
            if busy { ProgressView().controlSize(.small).accessibilityIdentifier("event.busy") }
            Spacer()
            if !email.isEmpty, canWrite == false {
                Button(PublicUICopy.text("Authorize access", "Autorizar acceso")) { authorize() }
                    .disabled(busy)
                    .accessibilityIdentifier("event.authorize")
            }
            switch phase {
            case .editing:
                Button(PublicUICopy.text("Create event and invite guests", "Crear evento e invitar")) { submit(nil) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || canWrite != true || calendarID.isEmpty)
                    .accessibilityIdentifier("event.submit")
            case .pending(let request):
                Button(PublicUICopy.text("Check and retry", "Comprobar y reintentar")) { submit(request) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || canWrite != true)
                    .accessibilityIdentifier("event.retry")
            case .done:
                Button(PublicUICopy.text("New event", "Nuevo evento")) {
                    title = ""; guests = ""; notes = ""; message = nil; phase = .editing
                }
                .disabled(busy)
                .accessibilityIdentifier("event.new")
            }
        }
    }

    private func summary(_ request: GoogleEventRequest) -> some View {
        let zone = TimeZone(identifier: request.timeZoneID) ?? .current
        let style = Date.FormatStyle(date: .abbreviated, time: request.allDay ? .omitted : .shortened, timeZone: zone)
        let target = calendars.first { $0.id == request.calendarID }
        return VStack(alignment: .leading, spacing: 4) {
            Text(request.title).font(.headline)
            Text(verbatim: "\(request.start.formatted(style)) – \(request.end.formatted(style))")
            Text(verbatim: "\(request.timeZoneID) · \(request.email)").foregroundStyle(.secondary)
            Text(target.map { $0.summaryOverride ?? $0.summary ?? $0.id } ?? request.calendarID)
            if !request.guests.isEmpty { Text(request.guests) }
            if !request.notes.isEmpty { Text(request.notes).foregroundStyle(.secondary) }
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
    }

    private func select(_ input: String) {
        let account = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard account.isEmpty || accounts.contains(account) else { return }
        guard account != email else { return }
        // New identity: clear everything tied to the previous account, including guests and description.
        token = UUID()
        email = account
        canWrite = nil; calendars = []; calendarID = ""
        title = ""; guests = ""; notes = ""
        phase = .editing; message = nil; busy = false
        guard !account.isEmpty else { return }
        Task { await load() }
    }

    private func load() async {
        let account = email, run = token
        busy = true
        defer { if run == token { busy = false } }
        do {
            if let stored = try service.pending(account) { phase = .pending(stored) }
            let write = try await service.hasWrite(account)
            guard run == token else { return }
            canWrite = write
            guard write else {
                message = PublicUICopy.text("Calendar write access is missing or was revoked. Authorize again to continue.",
                                            "Falta el permiso para escribir en el calendario o fue revocado. Vuelve a autorizar para continuar.")
                return
            }
            let list = try await service.calendars(account)
            guard run == token else { return }
            calendars = list
            if !list.contains(where: { $0.id == calendarID }) { calendarID = "" }
            if list.isEmpty {
                message = PublicUICopy.text("This account has no calendars you can add events to.",
                                            "Esta cuenta no tiene calendarios donde puedas añadir eventos.")
            }
        } catch {
            guard run == token else { return }
            canWrite = false
            message = error.localizedDescription
        }
    }

    private func authorize() {
        let account = email, run = token
        busy = true
        message = nil
        Task {
            do {
                try await service.authorize(account)
                accounts = (try? await service.accounts()) ?? accounts
            } catch {
                if run == token { busy = false; message = error.localizedDescription }
                return
            }
            if run == token { await load() }
        }
    }

    /// Sends a new request from the form (`frozen == nil`), or checks and retries the saved request with the same ID.
    private func submit(_ frozen: GoogleEventRequest?, newConfirmedRequest: Bool = false) {
        guard !busy else { return }
        let account = email, run = token
        busy = true
        message = nil
        Task {
            defer { if run == token { busy = false } }
            var attempted: GoogleEventRequest?
            do {
                let request = try frozen ?? GoogleEventRequest(
                    email: account, calendarID: calendarID, title: title,
                    start: allDay ? calendar.startOfDay(for: start) : start,
                    end: allDay ? calendar.startOfDay(for: end) : end, // Last day is inclusive; the request model makes it exclusive.
                    timeZoneID: zoneID, allDay: allDay, notes: notes, guests: guests
                ).validated()
                attempted = request
                try await service.submit(request, frozen != nil && !newConfirmedRequest)
                guard run == token else { return }
                phase = .done(request)
            } catch {
                guard run == token else { return }
                message = error.localizedDescription
                // The service may have saved the request before it failed. Show that request read-only instead of the form.
                if let stored = try? service.pending(account) { phase = .pending(stored) }
                else if case AccountAgendaError.response(409, "schedule_conflict") = error,
                        !newConfirmedRequest, frozen == nil, let attempted {
                    conflictRequest = attempted
                    conflictToken = run
                    confirmingSchedule = true
                }
                else if frozen != nil { phase = .editing }
                let write = try? await service.hasWrite(account)
                guard run == token else { return }
                if case GoogleCreationError.permission = error { canWrite = false }
                else if case GoogleOAuthClient.OAuthError.invalidGrant = error { canWrite = false }
                else { canWrite = write ?? false }
            }
        }
    }
}
