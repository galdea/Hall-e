import CryptoKit
import Foundation
import SwiftUI

/// Local to the Mac and the exact set of Google accounts the owner approved.
struct GoogleProtection: Codable, Equatable {
    enum Mode: String, Codable { case notify, decline }
    var mode: Mode
    var since: Date
    var targets: [String]
    var marker: String = UUID().uuidString.lowercased()
    var removing = false
    var exchangeCalendarIDs: [String]? = nil

    // Existing installations have always mirrored the primary calendar.
    // A selected secondary calendar must never silently fall back to primary.
    var selectedGoogleIDs: [String:String]? = nil
    func calendarID(_ email: String) -> String { selectedGoogleIDs?[email] ?? email }
    var usesSecondary: Bool { targets.contains { calendarID($0) != $0 } }

    static func key(_ owner: String) -> String {
        "calendarProtection." + Data(SHA256.hash(data: Data(owner.utf8))).base64EncodedString()
    }
    static func read(_ owner: String) -> Self? {
        guard let data = UserDefaults.standard.data(forKey: key(owner)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
    func save(_ owner: String) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: Self.key(owner))
    }

    struct Slot: Hashable {
        let start: Date
        let end: Date
        func overlaps(_ other: Slot) -> Bool { start < other.end && end > other.start }
    }
    struct Entry {
        let email: String
        let event: GEvent
        let slot: Slot
        let response: String?
        init?(_ event: GEvent, email: String) {
            guard event.status != "cancelled", event.transparency != "transparent",
                  let start = EventMapper.parseDateTime(event.start), !start.isAllDay,
                  let end = EventMapper.parseDateTime(event.end), !end.isAllDay, start.date < end.date,
                  !event.isProtectionBlock else { return nil }
            self.event = event
            self.email = email
            self.slot = Slot(start: start.date, end: end.date)
            response = event.attendees?.first(where: { $0.isSelf == true })?.responseStatus
            if response == "declined" { return nil }
        }
        var committed: Bool {
            response == "accepted" || event.organizer?.isSelf == true ||
                (response == nil && event.attendees?.isEmpty != false && event.organizer?.email?.lowercased() == email.lowercased())
        }
    }

    func shouldDecline(_ invitation: Entry, commitments: [Entry], now: Date) -> Bool {
        let event = invitation.event
        guard !removing, mode == .decline, !usesSecondary, (exchangeCalendarIDs ?? []).isEmpty, invitation.response == "needsAction", invitation.slot.start > now,
              let created = event.created.flatMap(AccountMeeting.date), created > since, created <= now,
              event.recurringEventId == nil, let uid = event.iCalUID, !uid.isEmpty,
              let organizer = event.organizer?.email?.lowercased(), event.organizer?.isSelf != true,
              !targets.contains(organizer), event.etag?.isEmpty == false,
              event.attendees?.contains(where: { $0.isSelf == true && $0.email?.lowercased() == invitation.email.lowercased() }) == true
        else { return false }
        return commitments.contains { booked in
            guard booked.committed, let other = booked.event.iCalUID, !other.isEmpty, other != uid,
                  let updated = booked.event.updated.flatMap(AccountMeeting.date), updated < created else { return false }
            return booked.slot.overlaps(invitation.slot)
        }
    }

    func blocks(for target: String, commitments: [Entry], now: Date) -> Set<Slot> {
        guard !removing else { return [] }
        let existing = Set(commitments.filter { $0.email == target && $0.committed }.map(\.slot))
        return Set(commitments.filter { row in
            row.email != target && row.committed && row.slot.end > now &&
                !existing.contains { $0.start <= row.slot.start && $0.end >= row.slot.end }
        }.map(\.slot))
    }

    /// A cancellation can remove a block only when no other source still needs it.
    /// Ignore copies the user edited, recurring series and blocks owned by a different configuration.
    func obsolete(_ event: GEvent, ledger: [String: String], desired: Set<Slot>) -> Bool {
        guard event.isProtectionBlock, event.extendedProperties?["private"]?["imbaBusy"] == marker,
              let tag = event.etag, !tag.isEmpty, ledger[event.id] == tag,
              event.description == nil, event.location == nil, event.recurringEventId == nil,
              let start = EventMapper.parseDateTime(event.start), let end = EventMapper.parseDateTime(event.end)
        else { return false }
        return !desired.contains(Slot(start: start.date, end: end.date))
    }

    func block(_ slot: Slot, id: String) -> [String: Any] {
        ["id": id, "summary": "Ocupado", "visibility": "private", "transparency": "opaque",
         "start": ["dateTime": AccountMeeting.timestamp(slot.start)], "end": ["dateTime": AccountMeeting.timestamp(slot.end)],
         "reminders": ["useDefault": false, "overrides": []] as [String: Any],
         "extendedProperties": ["private": ["imbaBusy": marker]]]
    }
}

extension GEvent {
    var isProtectionBlock: Bool {
        extendedProperties?["private"]?["imbaBusy"] != nil && id.hasPrefix("1bba") &&
        summary == "Ocupado" && attendees?.isEmpty != false && organizer?.isSelf == true
    }
}

@MainActor @Observable
final class CalendarProtectionManager {
    static let shared = CalendarProtectionManager()
    private(set) var issueOwner: String?
    private(set) var revision = 0
    private var running = false

    func apply(owner: String, settings: GoogleProtection) throws {
        _ = try AccountAgendaModel.shared.requireCalendarOwner(owner)
        try settings.save(owner)
        revision += 1
        Task { await SyncCoordinator.shared.syncAll() }
    }

    private var probing = false
    private var lastCheck: (marker: String, date: Date)?

    /// Short poll for a change signal only. Do not download the full agenda on every tick.
    func checkChanges() async {
        let model = AccountAgendaModel.shared
        guard !running, !probing, let owner = model.partition,
              let settings = GoogleProtection.read(owner), let account = try? model.requireCalendarOwner(owner),
              let linked = model.cache.linkedCalendarEmails, Set(settings.targets).isSubset(of: Set(linked)) else { return }
        if settings.usesSecondary || !(settings.exchangeCalendarIDs ?? []).isEmpty {
            await SyncCoordinator.shared.syncAll()
            return
        }
        probing = true
        defer { probing = false }
        let began = Date()
        if let lastCheck, lastCheck.marker == settings.marker, lastCheck.date <= began,
           began.timeIntervalSince(lastCheck.date) < 300 {
            do {
                for email in settings.targets {
                    guard model.account == account, GoogleProtection.read(owner) == settings else { return }
                    let api = GoogleCalendarAPI(email: email, tokenStore: .shared)
                    if try await api.hasChanges(since: lastCheck.date.addingTimeInterval(-5)) {
                        await SyncCoordinator.shared.syncAll()
                        return
                    }
                }
                self.lastCheck = (settings.marker, began)
                return
            } catch { return } // Keep the previous cursor for retry.
        }
        await SyncCoordinator.shared.syncAll()
    }

    /// Never answer invitations as a side effect of checking a time in the editor.
    func beforeAvailability(owner: String) async throws {
        guard GoogleProtection.read(owner) != nil else { return }
        while running { try await Task.sleep(nanoseconds: 100_000_000) }
        _ = try AccountAgendaModel.shared.requireCalendarOwner(owner)
        _ = await refresh(owner: owner, now: Date(), releaseOnly: true)
    }

    /// The ledger stores only opaque provider IDs and ETags. A modified event is never deleted.
    func refresh(owner: String, now: Date, releaseOnly: Bool = false) async -> Set<String> {
        guard !running, var config = GoogleProtection.read(owner) else { return [] }
        running = true
        defer { running = false }
        var declined = Set<String>()
        let model = AccountAgendaModel.shared
        let ledgerKey = GoogleProtection.key(owner) + ".blocks"
        var ledger = UserDefaults.standard.dictionary(forKey: ledgerKey) as? [String: String] ?? [:]
        func check() throws {
            _ = try model.requireCalendarOwner(owner)
            guard GoogleProtection.read(owner) == config, !Task.isCancelled else { throw AccountAgendaError.session }
        }
        do {
            let account = try model.requireCalendarOwner(owner)
            // A server configured for cloud protection may be changed from
            // another device. Retire this Mac's blocks before it writes again.
            // A 404 means an older server with no cloud feature. Network errors
            // leave the old blocks untouched and retry on the next sync.
            if let cloud = try await CalendarCloudState.fetch(account), cloud.active, !config.removing {
                guard model.account == account, GoogleProtection.read(owner) == config else { throw AccountAgendaError.session }
                config.removing = true
                try config.save(owner)
                revision += 1
            }
            let directory = try await model.calendarDirectory(account: account)
            guard Set(config.targets).isSubset(of: directory) else { throw GoogleCreationError.permission }
            let service = GoogleEventService.live
            let until = now.addingTimeInterval(21 * 86400)
            var entries = [GoogleProtection.Entry]()
            var existing = [String: [GEvent]]()
            for email in config.targets {
                try check()
                guard try await service.hasWrite(email) else { throw GoogleCreationError.permission }
                let api = GoogleCalendarAPI(email: email, tokenStore: .shared)
                let calendarID = config.calendarID(email)
                if calendarID != email {
                    let calendars = try await api.calendarList(includeHidden: true)
                    guard calendars.contains(where: { $0.id == calendarID && $0.accessRole == "owner" }) else {
                        throw GoogleCreationError.permission
                    }
                }
                let events = try await api.events(calendarId: calendarID, timeMin: now, timeMax: until)
                existing[email] = events.filter { $0.isProtectionBlock && $0.extendedProperties?["private"]?["imbaBusy"] == config.marker }
                entries += events.compactMap { GoogleProtection.Entry($0, email: email) }
            }
            try check()
            guard try await model.calendarDirectory(account: account) == directory else { throw AccountAgendaError.session }
            let exchangeIDs = config.exchangeCalendarIDs ?? []
            let exchange = LocalExchangeProtection.shared
            let exchangeIdPrefix = "eventkit-id:"
            let exchangeTracked = Set(ledger.keys.filter { $0.hasPrefix(exchangeIdPrefix) }.map { String($0.dropFirst(exchangeIdPrefix.count)) })
            let exchangeSnapshot = try exchange.snapshot(ids: exchangeIDs, marker: config.marker, start: now, end: until, trackedIDs: exchangeTracked)
            for item in exchangeSnapshot.entries {
                let key = "eventkit:" + item.calendarID
                let value: [String: Any] = [
                    "id": item.eventID, "organizer": ["email": key, "self": true],
                    "start": ["dateTime": AccountMeeting.timestamp(item.start)],
                    "end": ["dateTime": AccountMeeting.timestamp(item.end)]
                ]
                let data = try JSONSerialization.data(withJSONObject: value)
                let event = try JSONDecoder().decode(GEvent.self, from: data)
                if let entry = GoogleProtection.Entry(event, email: key) { entries.append(entry) }
            }
            let commitments = entries.filter(\.committed)
            // Finish all releases before any insertion or RSVP can fail.
            var missing: [String: Set<GoogleProtection.Slot>] = [:]
            var releaseFailed = false
            for email in config.targets {
                let api = GoogleCalendarAPI(email: email, tokenStore: .shared)
                let desired = config.blocks(for: email, commitments: commitments, now: now)
                missing[email] = desired
                for event in existing[email] ?? [] {
                    guard let start = EventMapper.parseDateTime(event.start), let end = EventMapper.parseDateTime(event.end),
                          let tag = event.etag else { continue }
                    missing[email]?.remove(.init(start: start.date, end: end.date))
                    guard config.obsolete(event, ledger: ledger, desired: desired) else {
                        if config.removing { releaseFailed = true }
                        continue
                    }
                    do {
                        _ = try await api.protectionWrite("DELETE", calendarID: config.calendarID(email), id: event.id, etag: tag, body: nil, validate: check)
                        ledger.removeValue(forKey: event.id)
                        UserDefaults.standard.set(ledger, forKey: ledgerKey)
                    } catch {
                        try check()
                        releaseFailed = true
                    }
                }
            }
            var exchangeMissing = [String: Set<GoogleProtection.Slot>]()
            let exchangePrefix = "eventkit-ledger:"
            for id in exchangeIDs {
                let desired = config.blocks(for: "eventkit:" + id, commitments: commitments, now: now)
                exchangeMissing[id] = desired
                for event in exchangeSnapshot.blocks[id] ?? [] {
                    guard exchange.safe(event, calendar: id, marker: config.marker), let note = event.notes else {
                        releaseFailed = true
                        continue
                    }
                    let slot = GoogleProtection.Slot(start: event.startDate, end: event.endDate)
                    let key = exchangePrefix + note
                    guard let fingerprint = exchange.fingerprint(event, calendar: id, marker: config.marker),
                          ledger[key] == fingerprint else {
                        // Never adopt an unrecorded or user-modified block.
                        releaseFailed = true
                        continue
                    }
                    exchangeMissing[id]?.remove(slot)
                    guard !desired.contains(slot) else { continue }
                    do {
                        try check()
                        try exchange.remove(event, calendar: id, marker: config.marker, expected: fingerprint)
                        ledger.removeValue(forKey: key)
                        ledger.removeValue(forKey: exchangeIdPrefix + event.eventIdentifier)
                        UserDefaults.standard.set(ledger, forKey: ledgerKey)
                    } catch {
                        try check()
                        releaseFailed = true
                    }
                }
            }
            if releaseFailed { throw AccountAgendaError.invalidResponse }
            if releaseOnly { return [] }
            for email in config.targets {
                let api = GoogleCalendarAPI(email: email, tokenStore: .shared)
                let desired = missing[email] ?? []
                for slot in desired {
                    let id = "1bba" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                    let result = try await api.protectionWrite("POST", calendarID: config.calendarID(email), id: nil, etag: nil,
                        body: config.block(slot, id: id), validate: check)
                    guard result?.id == id, let tag = result?.etag else { throw AccountAgendaError.invalidResponse }
                    ledger[id] = tag
                    UserDefaults.standard.set(ledger, forKey: ledgerKey)
                }
            }
            for id in exchangeIDs {
                for slot in exchangeMissing[id] ?? [] {
                    try check()
                    let block = try exchange.create(calendar: id, marker: config.marker, start: slot.start, end: slot.end)
                    guard let note = block.notes,
                          let fingerprint = exchange.fingerprint(block, calendar: id, marker: config.marker) else {
                        throw AccountAgendaError.invalidResponse
                    }
                    ledger[exchangePrefix + note] = fingerprint
                    ledger[exchangeIdPrefix + block.eventIdentifier] = note
                    UserDefaults.standard.set(ledger, forKey: ledgerKey)
                }
            }
            for invite in entries where config.shouldDecline(invite, commitments: commitments, now: now) {
                guard let etag = invite.event.etag else { continue }
                let api = GoogleCalendarAPI(email: invite.email, tokenStore: .shared)
                let body: [String: Any] = ["attendeesOmitted": true,
                    "attendees": [["email": invite.email, "responseStatus": "declined"]]]
                _ = try await api.protectionWrite("PATCH", id: invite.event.id, etag: etag, body: body, validate: check)
                declined.insert(invite.email + "\u{1F}" + invite.email + "\u{1F}" + invite.event.id)
            }
            try check()
            lastCheck = (config.marker, now)
            if config.removing {
                UserDefaults.standard.removeObject(forKey: GoogleProtection.key(owner))
                UserDefaults.standard.removeObject(forKey: ledgerKey)
                revision += 1
            }
            issueOwner = nil
        } catch { issueOwner = owner; lastCheck = nil }
        return declined
    }
}

extension GoogleCalendarAPI {
    @MainActor
    func protectionWrite(_ method: String, calendarID: String? = nil, id: String?, etag: String?, body: [String: Any]?,
                         validate: () throws -> Void) async throws -> GEvent? {
        let token = try await tokenStore.accessToken(for: email)
        try validate()
        var url = URL(string: "https://www.googleapis.com/calendar/v3/calendars")!
            .appendingPathComponent(calendarID ?? email).appendingPathComponent("events")
        if let id {
            guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
                  let etag, !etag.isEmpty else { throw AccountAgendaError.invalidResponse }
            url.appendPathComponent(id)
        }
        url.append(queryItems: [.init(name: "sendUpdates", value: method == "PATCH" ? "all" : "none")])
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(etag, forHTTPHeaderField: "If-Match")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await PrivateHTTP.session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode)
        else { throw AccountAgendaError.invalidResponse }
        if method == "DELETE" { return nil }
        return try JSONDecoder().decode(GEvent.self, from: data)
    }
}

@MainActor
struct CalendarProtectionSection: View {
    let owner: String
    let emails: [String]
    @State private var mode = GoogleProtection.Mode.notify
    @State private var googleChoices: [String:String] = [:]
    private func ownedCalendars(_ email: String) -> [CalendarSource] {
        AppState.shared.calendars(for: email).filter { !$0.isPrimary && $0.accessRole == "owner" }
    }
    private var selectedAccounts: [String] { emails.filter { googleChoices[$0] != "" } }
    private var secondary: Bool { selectedAccounts.contains { (googleChoices[$0] ?? $0) != $0 } }

    @ViewBuilder private func googleSelection(_ config: GoogleProtection?) -> some View {
        ForEach(config?.targets ?? emails, id: \.self) { email in
            let calendars = ownedCalendars(email)
            if let config {
                let selected = config.calendarID(email)
                Text(email + " · " + (selected == email ? t("Primary", "Principal") :
                    calendars.first(where: { $0.calendarId == selected })?.summary ?? t("Unavailable", "No disponible")))
            } else {
                Picker(email, selection: Binding(get: { googleChoices[email] ?? email },
                                                 set: { googleChoices[email] = $0 })) {
                    Text(t("Primary", "Principal")).tag(email)
                    ForEach(calendars) { calendar in Text(calendar.summary).tag(calendar.calendarId) }
                    Text(t("Do not include", "No incluir")).tag("")
                }
            }
        }
        if config?.usesSecondary ?? secondary {
            Text(t("Only the selected calendar will receive blocks. A secondary calendar may not affect your main booking availability.",
                   "Los bloques se crearán solo en el calendario elegido. Un calendario secundario puede no afectar las reservas del principal."))
                .font(.caption)
        }
    }
    @State private var exchangeIDs = Set<String>()
    @State private var exchangeChoices = [LocalExchangeProtection.CalendarChoice]()
    @State private var waiting = false
    @State private var error = false
    private let manager = CalendarProtectionManager.shared
    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        let _ = manager.revision
        let config = GoogleProtection.read(owner)
        Section(t("Protect my time", "Proteger mi horario")) {
            Text(t("While Imba is running on this Mac, it marks busy times across your selected calendars for the next 21 days. Only times are copied.",
                   "Mientras Imba esté abierta en este Mac, marcará los horarios ocupados en los calendarios seleccionados durante los próximos 21 días. Solo copiará los horarios."))
                .font(.callout)
            googleSelection(config)
            if config == nil {
                Button(t("Add Outlook calendar from this Mac", "Agregar calendario de Outlook de este Mac")) {
                    waiting = true
                    Task {
                        defer { waiting = false }
                        do { exchangeChoices = try await LocalExchangeProtection.shared.choices(request: true); error = false }
                        catch { self.error = true }
                    }
                }
                ForEach(exchangeChoices) { choice in
                    Toggle(choice.source + " · " + choice.title, isOn: Binding(
                        get: { exchangeIDs.contains(choice.id) },
                        set: { if $0 { exchangeIDs.insert(choice.id) } else { exchangeIDs.remove(choice.id) } }))
                }
            } else if !(config?.exchangeCalendarIDs ?? []).isEmpty {
                Text(t("Outlook calendar on this Mac is included.", "Se incluye el calendario de Outlook de este Mac."))
            }
            if !(config?.exchangeCalendarIDs ?? Array(exchangeIDs)).isEmpty {
                Text(t("Outlook receives a Busy event with no meeting details. macOS cannot mark it private. Protection runs while Imba and this Mac are awake.",
                       "Outlook recibe un evento «Ocupado» sin detalles. macOS no permite marcarlo privado. La protección funciona mientras Imba y este Mac estén activos."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker(t("When a new invitation overlaps", "Si llega una invitación que se cruza"), selection: $mode) {
                Text(t("Decline and notify the organizer", "Rechazar y avisar al organizador")).tag(GoogleProtection.Mode.decline)
                Text(t("Only alert me", "Solo avisarme")).tag(GoogleProtection.Mode.notify)
            }
            .disabled((config?.usesSecondary ?? secondary) || !(config?.exchangeCalendarIDs ?? Array(exchangeIDs)).isEmpty)
            Text(t("Repeating invitations and uncertain conflicts are left for you to review. All-day events are excluded from automatic changes.",
                   "Las invitaciones recurrentes y los cruces dudosos quedan para tu revisión. Los eventos de día completo se excluyen de los cambios automáticos."))
                .font(.caption).foregroundStyle(.secondary)
            if config?.removing == true {
                Text(t("Removing private blocks…", "Quitando los bloques privados…"))
                Button(t("Retry", "Reintentar")) { Task { await SyncCoordinator.shared.syncAll() } }
            } else {
                HStack {
                    if config?.mode != mode || manager.issueOwner == owner {
                        Button(config == nil ? t("Enable protection", "Activar protección") : t("Apply", "Aplicar")) {
                            let selected = mode
                            let approved = config?.targets ?? selectedAccounts
                            waiting = true
                            Task {
                                defer { waiting = false }
                                do {
                                    guard !approved.isEmpty, approved.count + (config?.exchangeCalendarIDs?.count ?? exchangeIDs.count) >= 2 else {
                                        throw AccountAgendaError.invalidResponse
                                    }
                                    let service = GoogleEventService.live
                                    for email in approved {
                                        if try await !service.hasWrite(email) { try await service.authorize(email) }
                                    }
                                    var settings = config ?? GoogleProtection(mode: selected, since: Date(), targets: approved)
                                    if config == nil {
                                        settings.exchangeCalendarIDs = Array(exchangeIDs).sorted()
                                        settings.selectedGoogleIDs = googleChoices.filter { approved.contains($0.key) }
                                    }
                                    guard approved.count + (settings.exchangeCalendarIDs?.count ?? 0) >= 2 else {
                                        throw AccountAgendaError.invalidResponse
                                    }
                                    settings.mode = !settings.usesSecondary && (settings.exchangeCalendarIDs ?? []).isEmpty ? selected : .notify
                                    settings.since = Date()
                                    try manager.apply(owner: owner, settings: settings)
                                    error = false
                                } catch { self.error = true }
                            }
                        }
                    } else {
                        Label(t("Protection enabled", "Protección activa"), systemImage: "checkmark.circle")
                    }
                    if var settings = config {
                        Button(t("Turn off and remove blocks", "Desactivar y quitar bloques")) {
                            settings.removing = true
                            do { try manager.apply(owner: owner, settings: settings) } catch { self.error = true }
                        }
                    }
                    if waiting { ProgressView().controlSize(.small) }
                }
            }
            if error || manager.issueOwner == owner {
                Text(t("Protection is incomplete. Check that all listed accounts are connected with editing permission.",
                       "La protección está incompleta. Comprueba que las cuentas indicadas estén conectadas con permiso de edición.")).foregroundStyle(.red)
            }
        }.disabled(waiting).task(id: owner) {
            mode = GoogleProtection.read(owner)?.mode ?? .notify
            guard GoogleProtection.read(owner) == nil else { return }
            let service = GoogleEventService.live
            for email in emails {
                guard !Task.isCancelled, AccountAgendaModel.shared.partition == owner else { return }
                // Fetch calendars added since sign-in without changing agenda visibility.
                _ = try? await service.calendars(email)
            }
        }
    }
}
