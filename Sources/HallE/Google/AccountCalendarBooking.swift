import Foundation
import GRDB

extension AccountAgendaModel {
    func requireCalendarOwner(_ expected: String? = nil) throws -> AccountConnection {
        guard let account, !account.expired, let partition, expected == nil || expected == partition else {
            throw AccountAgendaError.session
        }
        return account
    }

    func calendarDirectory(account: AccountConnection) async throws -> Set<String> {
        struct Reply: Decodable { let emails: [String] }
        guard self.account == account, !account.expired else { throw AccountAgendaError.session }
        let response = try await api(account.origin).json(Reply.self, "GET", "calendar-accounts", token: account.credentials.token)
        guard self.account == account else { throw AccountAgendaError.session }
        let addresses = Set(response.emails.map { $0.lowercased() })
        if cacheReady, cache.linkedCalendarEmails != addresses.sorted() {
            var next = cache
            next.linkedCalendarEmails = addresses.sorted()
            try update(next)
        }
        return addresses
    }

    func changeCalendarDirectory(_ email: String, adding: Bool, account: AccountConnection) async throws {
        guard self.account == account, !account.expired else { throw AccountAgendaError.session }
        _ = try await api(account.origin).request(adding ? "PUT" : "DELETE", "calendar-accounts",
            token: account.credentials.token, body: ["email": email])
        guard self.account == account else { throw AccountAgendaError.session }
    }

    func googleBooking(_ request: GoogleEventRequest, action: String, meetingURL: String? = nil) async throws -> String {
        struct Reply: Decodable { let state: String }
        guard let owner = request.ownerPartition else { throw AccountAgendaError.session }
        let account = try requireCalendarOwner(owner)
        var body: [String: Any] = ["action": action]
        if action == "reserve" {
            if request.acceptScheduleConflict == true {
                struct Session: Decodable { let features: AccountFeatures? }
                let current = try await api(account.origin).json(Session.self, "GET", "auth/session", token: account.credentials.token)
                guard self.account == account, current.features?.scheduleConflictOverride == true else {
                    throw GoogleCreationError.invalid(PublicUICopy.text("This account service cannot confirm overlapping schedules yet.", "Este servicio aún no permite confirmar horarios superpuestos."))
                }
                body["acceptScheduleConflict"] = true
            }
            body["googleAccount"] = request.email.lowercased()
            body["googleCalendarId"] = request.calendarID
            body["googleEventId"] = request.eventID
            body["googleMarker"] = request.marker.uuidString.lowercased()
            body["title"] = request.title
            body["startAt"] = AccountMeeting.timestamp(request.start)
            body["endAt"] = AccountMeeting.timestamp(request.bookingEnd)
        }
        if action == "commit", let meetingURL, let c = URLComponents(string: meetingURL),
           c.scheme == "https", c.host != nil, c.user == nil, c.password == nil { body["meetingUrl"] = meetingURL }
        func send() async throws -> Reply {
            guard self.account == account else { throw AccountAgendaError.session }
            return try await api(account.origin).json(Reply.self, "PUT", "meetings/\(request.id.uuidString.lowercased())/google-booking",
                                                     token: account.credentials.token, body: body)
        }
        let reply: Reply
        do { reply = try await send() }
        catch AccountAgendaError.response(404, "not_found") where action == "cancel" {
            // A lost reserve reply may precede any insert attempt. An authoritative version of the
            // owner schedule must positively support book-data reads before retiring an unheld ID.
            struct Snapshot: Decodable { let meetings: [AccountMeeting]; let pendingGoogleBookings: [AccountGoogleHold] }
            let current = try await api(account.origin).json(Snapshot.self, "GET", "meetings", token: account.credentials.token,
                                                             query: [.init(name: "transcripts", value: "lazy")])
            guard self.account == account else { throw AccountAgendaError.session }
            let id = request.id.uuidString.lowercased()
            guard !current.meetings.contains(where: { $0.id.lowercased() == id }),
                  !current.pendingGoogleBookings.contains(where: { $0.id.lowercased() == id }) else { throw GoogleCreationError.uncertain }
            return "cancelled"
        }
        catch AccountAgendaError.response(409, "schedule_conflict") where action == "reserve" {
            guard try await refreshBookingConflicts(account: account, start: request.start, end: request.bookingEnd)
            else { throw AccountAgendaError.response(409, "schedule_conflict") }
            reply = try await send()
        } catch AccountAgendaError.response(404, _) where action == "reserve" {
            throw GoogleCreationError.invalid(PublicUICopy.text("Scheduling is temporarily unavailable. Try again later.", "Las reservas no están disponibles por el momento. Inténtalo más tarde."))
        }
        guard self.account == account else { throw AccountAgendaError.session }
        guard ["reserved", "committed", "cancelled"].contains(reply.state) else { throw AccountAgendaError.invalidResponse }
        return reply.state
    }

    func confirmGoogleAvailability(from start: Date, to end: Date, owner: String, organizer: String? = nil) async throws {
        try await confirmGoogleAvailability(
            from: start, to: end, owner: owner, organizer: organizer,
            beforeAvailability: { try await CalendarProtectionManager.shared.beforeAvailability(owner: owner) },
            fetchDirectory: { try await self.calendarDirectory(account: $0) },
            fetchConnectedAccounts: { owner in
                try await AppDatabase.shared.dbQueue.read { db in
                    try ConnectedAccount.fetchAll(db).filter { $0.ownerPartition == owner && $0.email != MacCalendarProvider.accountID }
                }
            },
            fetchCalendarList: { email in
                try await GoogleCalendarAPI(email: email, tokenStore: .shared).calendarList(includeHidden: true)
            },
            confirmGoogleFree: { email, ids, from, to in
                try await GoogleCalendarAPI(email: email, tokenStore: .shared).confirmFree(ids: ids, from: from, to: to)
            },
            fetchMacCalendarIDs: { owner in
                try await AppDatabase.shared.dbQueue.read { db in
                    try MacCalendarCache.bookingCalendarIDs(in: db, owner: owner)
                }
            },
            confirmMacAvailable: { ids, from, to in
                try MacCalendarProvider.shared.confirmAvailable(calendarIDs: ids, from: from, to: to)
            }
        )
    }

    func confirmGoogleAvailability(
        from start: Date,
        to end: Date,
        owner: String,
        organizer: String? = nil,
        beforeAvailability: () async throws -> Void,
        fetchDirectory: (AccountConnection) async throws -> Set<String>,
        fetchConnectedAccounts: (String) async throws -> [ConnectedAccount],
        fetchCalendarList: (String) async throws -> [CalendarListEntry],
        confirmGoogleFree: (String, [String], Date, Date) async throws -> Void,
        fetchMacCalendarIDs: (String) async throws -> [String],
        confirmMacAvailable: ([String], Date, Date) throws -> Void
    ) async throws {
        let account = try requireCalendarOwner(owner)
        try await beforeAvailability()
        let remote = try await fetchDirectory(account)
        let local = try await fetchConnectedAccounts(owner)
        let active = local.filter { remote.contains($0.email.lowercased()) }
        guard remote == Set(active.map { $0.email.lowercased() }), active.allSatisfy({ !$0.needsReauth }),
              organizer.map({ remote.contains($0.lowercased()) }) ?? true else {
            throw GoogleCreationError.invalid(PublicUICopy.text("Connect or reconnect every Google account linked to this Imba-Context account on this Mac before booking.", "Conecta en este Mac todas las cuentas de Google vinculadas a tu cuenta de Imba-Context antes de reservar."))
        }
        var conflict = false
        for grant in active {
            guard self.account == account else { throw AccountAgendaError.session }
            let list = try await fetchCalendarList(grant.email)
            guard list.contains(where: { $0.primary == true && $0.id.caseInsensitiveCompare(grant.email) == .orderedSame })
            else { throw GoogleCreationError.permission }
            let ids = Array(Set(list.map(\.id))).sorted()
            for index in stride(from: 0, to: ids.count, by: 50) {
                guard self.account == account else { throw AccountAgendaError.session }
                do { try await confirmGoogleFree(grant.email, Array(ids[index..<min(index + 50, ids.count)]), start, end) }
                catch AccountAgendaError.response(409, "schedule_conflict") { conflict = true }
            }
        }
        guard try await fetchDirectory(account) == remote else {
            throw GoogleCreationError.invalid(PublicUICopy.text("The linked calendar accounts changed. Check the time again.",
                                                                "Cambiaron las cuentas de calendario vinculadas. Vuelve a comprobar el horario."))
        }
        let macCalendars = try await fetchMacCalendarIDs(owner)
        guard self.account == account, !account.expired else { throw AccountAgendaError.session }
        do {
            try confirmMacAvailable(macCalendars, start, end)
        } catch AccountAgendaError.response(409, "schedule_conflict") {
            conflict = true
        } catch let error as MacCalendarProvider.CalendarAccessError {
            throw GoogleCreationError.invalid(error.localizedDescription)
        }
        if conflict { throw AccountAgendaError.response(409, "schedule_conflict") }
    }
}

struct GoogleBusyResponse: Decodable {
    struct CalendarResult: Decodable {
        struct Problem: Decodable { let reason: String? }
        struct Range: Decodable { let start: String; let end: String }
        let errors: [Problem]?
        let busy: [Range]?
    }
    let calendars: [String: CalendarResult]

    func confirm(_ ids: [String], start: Date, end: Date) throws {
        var conflict = false
        for id in ids {
            guard let cal = calendars[id], cal.errors?.isEmpty != false, let busy = cal.busy else {
                throw GoogleCreationError.invalid(PublicUICopy.text("Google could not check every linked calendar. Reconnect it and retry.", "Google no pudo comprobar todos los calendarios. Vuelve a conectarlos y reintenta."))
            }
            for range in busy {
                guard let from = AccountMeeting.date(range.start), let to = AccountMeeting.date(range.end), from < to
                else { throw AccountAgendaError.invalidResponse }
                if from < end && to > start { conflict = true }
            }
        }
        if conflict { throw AccountAgendaError.response(409, "schedule_conflict") }
    }
}

@MainActor
struct CalendarBookingActions {
    var checkIdentity: (GoogleEventRequest) async throws -> Void
    var transition: (GoogleEventRequest, String, String?) async throws -> String
    var availability: (GoogleEventRequest) async throws -> Void

    static var live: Self {
        let model = AccountAgendaModel.shared
        return Self(checkIdentity: { request in
            guard let owner = request.ownerPartition else { throw AccountAgendaError.session }
            _ = try model.requireCalendarOwner(owner)
            let grant = try await AppDatabase.shared.dbQueue.read { try ConnectedAccount.fetchOne($0, key: request.email) }
            guard grant?.ownerPartition == owner, grant?.needsReauth == false else { throw GoogleCreationError.permission }
            _ = try model.requireCalendarOwner(owner)
        }, transition: { try await model.googleBooking($0, action: $1, meetingURL: $2) }, availability: { request in
            guard let owner = request.ownerPartition else { throw AccountAgendaError.session }
            try await model.confirmGoogleAvailability(from: request.start, to: request.bookingEnd, owner: owner, organizer: request.email)
        })
    }
}

extension AccountAgendaModel {
    private func refreshBookingConflicts(account: AccountConnection, start: Date, end: Date) async throws -> Bool {
        struct Snapshot: Decodable { let meetings: [AccountMeeting]; let pendingGoogleBookings: [AccountGoogleHold]? }
        let reply = try await api(account.origin).json(Snapshot.self, "GET", "meetings", token: account.credentials.token,
                                                      query: [.init(name: "transcripts", value: "lazy")])
        let candidates = (reply.meetings + (reply.pendingGoogleBookings ?? []).map(\.occurrence)).filter {
            guard let from = AccountMeeting.date($0.startAt), let to = AccountMeeting.date($0.endAt) else { return false }
            return start < to && end > from
        }
        return try await reconcileGoogleBookings(candidates, account: account)
    }

    func recoverGoogleHolds(account: AccountConnection) async {
        guard let holds = cache.pendingGoogleBookings, !holds.isEmpty, Date() >= nextGoogleHoldCheck else { return }
        nextGoogleHoldCheck = Date().addingTimeInterval(300)
        _ = try? await reconcileGoogleBookings(holds.map(\.occurrence), account: account)
    }

    private func reconcileGoogleBookings(_ candidates: [AccountMeeting], account: AccountConnection) async throws -> Bool {
        guard self.account == account, let owner = partition else { throw AccountAgendaError.session }
        let local = try await AppDatabase.shared.dbQueue.read { db in
            try ConnectedAccount.fetchAll(db).filter { $0.ownerPartition == owner }
        }
        let directory = cache.linkedCalendarEmails.map(Set.init)
        var observed = false
        for meeting in candidates {
            guard UUID(uuidString: meeting.id) != nil, !meeting.deleted, let ref = meeting.googleBooking, directory?.contains(ref.account.lowercased()) != false,
                  let grant = local.first(where: { !$0.needsReauth && $0.email.caseInsensitiveCompare(ref.account) == .orderedSame }) else { continue }
            guard self.account == account else { throw AccountAgendaError.session }
            let google = GoogleCalendarAPI(email: grant.email, tokenStore: .shared)
            let event: GEvent
            do { event = try await google.bookingEvent(calendarID: ref.calendarId, eventID: ref.eventId) }
            catch GoogleCalendarAPI.APIError.http(404, _) { continue }
            if try await publishObservation(meeting: meeting, account: account, event: event, exactLookup: true) { observed = true }
        }
        return observed
    }

    func observeGoogleEvents(_ events: [GEvent], email: String, calendarID: String, owner: String?, window: Range<Date>) async {
        guard let owner, let account = try? requireCalendarOwner(owner) else { return }
        let matches = (cache.meetings + (cache.pendingGoogleBookings ?? []).map(\.occurrence)).filter {
            $0.googleBooking?.account.lowercased() == email.lowercased() && $0.googleBooking?.calendarId == calendarID && !$0.deleted
        }
        guard !matches.isEmpty else { return }
        let indexed = Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for meeting in matches {
            guard self.account == account else { return }
            guard let ref = meeting.googleBooking else { continue }
            if let event = indexed[ref.eventId] {
                _ = try? await publishObservation(meeting: meeting, account: account, event: event)
            } else if ref.status != "cancelled", meeting.revision > 0,
                      let start = AccountMeeting.date(meeting.startAt), let end = AccountMeeting.date(meeting.endAt),
                      start < window.upperBound, end > max(Date(), window.lowerBound) {
                // The list excludes deleted events. A missing row alone cannot release a slot.
                // Fetch this booking by provider ID and keep the existing version and marker checks.
                _ = try? await reconcileGoogleBookings([meeting], account: account)
            }
        }
    }

    private func publishObservation(meeting: AccountMeeting, account: AccountConnection, event: GEvent, exactLookup: Bool = false) async throws -> Bool {
        guard self.account == account, !account.expired, UUID(uuidString: meeting.id) != nil, let ref = meeting.googleBooking,
              ref.accepts(event, exactLookupOfCommittedEvent: exactLookup && meeting.revision > 0),
              let updated = event.updated, let status = event.status else { return false }
        var body: [String: Any] = ["action":"observe", "googleAccount":ref.account, "googleCalendarId":ref.calendarId,
                                   "googleEventId":ref.eventId, "googleMarker":ref.marker, "updatedAt":updated, "status":status]
        if status != "cancelled" {
            body["busy"] = event.transparency != "transparent" && event.attendees?.first(where: { $0.isSelf == true })?.responseStatus != "declined"
            guard let title = event.summary, !title.isEmpty else { return false }
            var zone: TimeZone?
            if event.start?.date != nil {
                let entries = try await GoogleCalendarAPI(email: ref.account, tokenStore: .shared).calendarList(includeHidden: true)
                zone = entries.first { $0.id == ref.calendarId }?.timeZone.flatMap(TimeZone.init(identifier:))
                guard zone != nil else { return false }
            }
            func timestamp(_ value: GEventDateTime?) -> String? {
                if let iso = value?.dateTime, AccountMeeting.date(iso) != nil { return iso }
                guard let raw = value?.date, let zone else { return nil }
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = zone; f.dateFormat = "yyyy-MM-dd"
                return f.date(from: raw).map(AccountMeeting.timestamp)
            }
            guard let from = timestamp(event.start), let until = timestamp(event.end) else { return false }
            body["title"] = title; body["startAt"] = from; body["endAt"] = until
            body["meetingUrl"] = NSNull()
            if let link = EventMapper.meetingURL(for: event) ?? event.htmlLink,
               let url = URLComponents(string: link), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil {
                body["meetingUrl"] = link
            }
        }
        guard self.account == account else { throw AccountAgendaError.session }
        _ = try await api(account.origin).request("PUT", "meetings/\(meeting.id)/google-booking", token: account.credentials.token, body: body)
        return true
    }
}

extension GoogleBookingReference {
    func accepts(_ event: GEvent, exactLookupOfCommittedEvent: Bool) -> Bool {
        guard event.id == eventId, let state = event.status, ["confirmed", "tentative", "cancelled"].contains(state),
              let timestamp = event.updated.flatMap(AccountMeeting.date) else { return false }
        if let markerValue = event.extendedProperties?["private"]?["halleRequest"] {
            guard markerValue.caseInsensitiveCompare(marker) == .orderedSame else { return false }
        } else {
            // A versioned observation ties an otherwise anonymous cancellation to this particular booking.
            guard exactLookupOfCommittedEvent && state == "cancelled", updatedAt != nil, status != "cancelled" else { return false }
        }
        guard let updatedAt else { return true }
        guard let previous = AccountMeeting.date(updatedAt) else { return false }
        return timestamp > previous || (timestamp == previous && state == "cancelled" && status != "cancelled")
    }
}
