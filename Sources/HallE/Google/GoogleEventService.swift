import Foundation
import GRDB

@MainActor
struct GoogleEventService {
    var accounts: () async throws -> [String]
    var calendars: (String) async throws -> [CalendarListEntry]
    var hasWrite: (String) async throws -> Bool
    var authorize: (String) async throws -> Void
    var pending: (String) throws -> GoogleEventRequest?
    var discard: (GoogleEventRequest) async throws -> Void
    var submit: (GoogleEventRequest, Bool) async throws -> Void

    static var live: Self {
        #if DEBUG
        if DebugFixtures.isActive { return GoogleEventPreview.service }
        #endif
        let db = AppDatabase.shared.dbQueue
        let model = AccountAgendaModel.shared
        let owner = model.partition
        func currentOwner() throws -> String {
            guard let owner else { throw AccountAgendaError.session }
            _ = try model.requireCalendarOwner(owner)
            return owner
        }
        return Self(accounts: {
            let owner = try currentOwner()
            let directory = model.cache.linkedCalendarEmails.map(Set.init)
            return try await db.read {
                try ConnectedAccount.fetchAll($0).filter { $0.ownerPartition == owner && directory?.contains($0.email.lowercased()) != false }.map(\.email).filter { $0 != MacCalendarProvider.accountID }.sorted()
            }
        }, calendars: { email in
            let owner = try currentOwner()
            guard let connected = try await db.read({ try ConnectedAccount.fetchOne($0, key: email) }), connected.ownerPartition == owner else {
                throw GoogleCreationError.permission
            }
            let entries = try await GoogleCalendarAPI(email: email, tokenStore: .shared).calendarList(includeHidden: true)
            guard entries.contains(where: { $0.primary == true && $0.id.caseInsensitiveCompare(email) == .orderedSame }) else {
                throw GoogleCreationError.invalid("Google returned a different account. Reconnect the chosen organizer.")
            }
            try await db.write { db in
                guard try ConnectedAccount.fetchOne(db, key: email)?.addedAt == connected.addedAt else {
                    throw GoogleCreationError.permission
                }
                try CalendarSource.updateGoogleList(entries, accountEmail: email, selectNewPrimary: false, in: db)
            }
            _ = try currentOwner()
            return entries.filter(\.permitsNewEvent)
        }, hasWrite: { email in
            let owner = try currentOwner()
            return try await db.read {
                guard let account = try ConnectedAccount.fetchOne($0, key: email) else { return false }
                return account.ownerPartition == owner && !account.needsReauth && GoogleOAuthClient.hasReadAndWrite(account.grantedScopes)
            }
        }, authorize: { _ = try currentOwner(); try await GoogleAccountManager.enableCalendarWriting(email: $0) },
           pending: { email in
               let owner = try currentOwner()
               guard let stored = try GoogleEventSubmission.pending(email, in: db) else { return nil }
               guard stored.ownerPartition == owner else {
                   throw GoogleCreationError.invalid("A saved request predates this Imba-Context account. Check the original Google calendar before starting a new event.")
               }
               return stored
           },
           discard: { try await GoogleEventSubmission.shared.discard($0) },
           submit: { request, retry in
               guard AppDatabase.shared.isPersistent else {
                   throw GoogleCreationError.invalid("Reopen Imba-Context with working local storage before creating a Google event.")
               }
               var scoped = request
               let owner = try currentOwner()
               guard !retry || scoped.ownerPartition == owner else { throw AccountAgendaError.session }
               scoped.ownerPartition = owner
               try await GoogleEventSubmission.shared.submit(scoped, retry: retry)
           })
    }
}

@MainActor
final class GoogleEventSubmission {
    static let shared = GoogleEventSubmission(database: AppDatabase.shared.dbQueue,
        writer: GoogleEventWriter(token: { try await TokenStore.shared.accessToken(for: $0) },
                                  invalidate: { await TokenStore.shared.invalidate($0) }),
        booking: .live, refresh: { request in
            await SyncCoordinator.shared.refreshCreatedEvent(request)
            await AccountAgendaModel.shared.run { try await AccountAgendaModel.shared.synchronize(force: true) }
        })

    let database: DatabaseQueue
    let writer: GoogleEventWriter
    let refresh: (GoogleEventRequest) async -> Void
    let booking: CalendarBookingActions?
    private var active = Set<String>()
    init(database: DatabaseQueue, writer: GoogleEventWriter, booking: CalendarBookingActions? = nil, refresh: @escaping (GoogleEventRequest) async -> Void) {
        self.database = database
        self.writer = writer
        self.booking = booking
        self.refresh = refresh
    }

    static func pending(_ email: String, in database: DatabaseQueue) throws -> GoogleEventRequest? {
        try database.read { db in
            guard let bytes = try Data.fetchOne(db, sql: "SELECT request FROM google_event_submission WHERE email = ?", arguments: [email]) else { return nil }
            return try JSONDecoder().decode(GoogleEventRequest.self, from: bytes)
        }
    }

    func submit(_ proposed: GoogleEventRequest, retry: Bool) async throws {
        let request = try proposed.validated()
        guard active.insert(request.email).inserted else { throw GoogleCreationError.invalid("This account already has a save in progress.") }
        defer { active.remove(request.email) }
        try await booking?.checkIdentity(request)
        let bytes = try JSONEncoder().encode(request)
        let previousAttempt = try await database.write { db -> Bool in
            guard let grant = try ConnectedAccount.fetchOne(db, key: request.email), grant.ownerPartition == request.ownerPartition, GoogleOAuthClient.hasReadAndWrite(grant.grantedScopes) else {
                throw GoogleCreationError.permission
            }
            let prior = try Data.fetchOne(db, sql: "SELECT request FROM google_event_submission WHERE email = ?", arguments: [request.email])
            if let prior {
                guard retry, try JSONDecoder().decode(GoogleEventRequest.self, from: prior) == request else {
                    throw GoogleCreationError.invalid("Check this organizer’s saved request first.")
                }
                return try Bool.fetchOne(db, sql: "SELECT insertAttempted FROM google_event_submission WHERE email = ?", arguments: [request.email]) ?? true
            } else {
                guard !retry else { throw GoogleCreationError.invalid("This saved request has already been resolved.") }
                try db.execute(sql: "INSERT INTO google_event_submission (email, request, insertAttempted) VALUES (?, ?, 0)", arguments: [request.email, bytes])
                return false
            }
        }
        let event: GEvent
        var googleConfirmed = false
        var reserved = false
        var committed = false
        do {
            if let booking {
                try await booking.checkIdentity(request)
                let state = try await booking.transition(request, "reserve", nil)
                if state == "cancelled" {
                    guard !previousAttempt else {
                        throw GoogleCreationError.invalid(PublicUICopy.text(
                            "Imba-Context released this time, but Google may already have sent invitations. Check the event in the original Google calendar.",
                            "Imba-Context liberó este horario, pero es posible que Google ya haya enviado las invitaciones. Comprueba el evento en el calendario de Google original."))
                    }
                    try await clear(request)
                    throw GoogleCreationError.invalid("This reservation was cancelled. Choose a time and create a new event.")
                }
                reserved = state == "reserved"
                committed = state == "committed"
                guard reserved || committed else { throw AccountAgendaError.invalidResponse }
            }
            event = try await writer.create(request, retry: retry || committed, lookupOnly: committed,
                beforeInsert: {
                    do { try await self.booking?.availability(request) }
                    catch AccountAgendaError.response(409, "schedule_conflict") where request.acceptScheduleConflict == true { }
                    try await self.database.write { db in
                        guard let stored = try Data.fetchOne(db, sql: "SELECT request FROM google_event_submission WHERE email = ?", arguments: [request.email]),
                              try JSONDecoder().decode(GoogleEventRequest.self, from: stored) == request else { throw GoogleCreationError.uncertain }
                        try db.execute(sql: "UPDATE google_event_submission SET insertAttempted = 1 WHERE email = ?", arguments: [request.email])
                        guard db.changesCount == 1 else { throw GoogleCreationError.uncertain }
                    }
                },
                checkIdentity: { try await self.booking?.checkIdentity(request) })
            googleConfirmed = true
            if let booking {
                guard try await booking.transition(request, "commit", EventMapper.meetingURL(for: event) ?? event.htmlLink) == "committed"
                else { throw GoogleCreationError.uncertain }
            }
        } catch {
            // A later retry may be reconciling a Google insert whose reply was lost. Keep its immutable draft.
            let conflict: Bool
            if case AccountAgendaError.response(409, "schedule_conflict") = error { conflict = true }
            else { conflict = false }
            let rejected: Bool
            switch error as? GoogleCreationError {
            case .permission, .invalid, .rejected: rejected = true
            default: rejected = false
            }
            if !previousAttempt && !googleConfirmed && !committed && (rejected || conflict) {
                if reserved, let booking {
                    guard try await booking.transition(request, "cancel", nil) == "cancelled" else { throw GoogleCreationError.uncertain }
                }
                try await clear(request)
            }
            throw error
        }
        try await database.write { db in
            guard let stored = try Data.fetchOne(db, sql: "SELECT request FROM google_event_submission WHERE email = ?", arguments: [request.email]),
                  try JSONDecoder().decode(GoogleEventRequest.self, from: stored) == request else { throw GoogleCreationError.uncertain }
            if try CalendarSource.fetchOne(db, key: ["accountEmail": request.email, "calendarId": request.calendarID])?.isSelected == true,
               let mapped = EventMapper.map(event, accountEmail: request.email, calendarId: request.calendarID, fetchedAt: Date()) {
                try mapped.save(db)
            }
            try db.execute(sql: "DELETE FROM google_event_submission WHERE email = ?", arguments: [request.email])
        }
        await refresh(request)
    }

    func discard(_ request: GoogleEventRequest) async throws {
        guard active.insert(request.email).inserted else { throw GoogleCreationError.invalid("Wait for the current save to finish.") }
        defer { active.remove(request.email) }
        try await booking?.checkIdentity(request)
        let attempted = try await database.read { db -> Bool? in
            guard let row = try Row.fetchOne(db, sql: "SELECT request, insertAttempted FROM google_event_submission WHERE email = ?", arguments: [request.email])
            else { return nil }
            let bytes: Data = row["request"]
            guard try JSONDecoder().decode(GoogleEventRequest.self, from: bytes) == request else {
                throw GoogleCreationError.invalid("Check this organizer’s saved request first.")
            }
            return row["insertAttempted"]
        }
        guard let attempted else { return }
        if let booking {
            guard !attempted else {
                throw GoogleCreationError.invalid("Use Check and retry to reconcile this reservation with Google and Imba-Context.")
            }
            let state = try await booking.transition(request, "cancel", nil)
            guard state == "cancelled" else { throw GoogleCreationError.uncertain }
        }
        try await clear(request)
    }

    private func clear(_ request: GoogleEventRequest) async throws {
        try await database.write { db in
            if let stored = try Data.fetchOne(db, sql: "SELECT request FROM google_event_submission WHERE email = ?", arguments: [request.email]),
               try JSONDecoder().decode(GoogleEventRequest.self, from: stored) == request {
                try db.execute(sql: "DELETE FROM google_event_submission WHERE email = ?", arguments: [request.email])
            }
        }
    }
}

#if DEBUG
/// Synthetic accounts for the existing isolated preview. Even consent and recipient capture stay on this Mac.
@MainActor
private enum GoogleEventPreview {
    static let emails = ["alex@example.test", "mara@example.test"]
    static var grants = Set<String>()
    static func target(_ email: String) -> CalendarListEntry {
        CalendarListEntry(id: email, summary: "Preview · " + email, summaryOverride: nil,
            primary: true, accessRole: "owner", backgroundColor: nil, selected: true)
    }
    static let submission = GoogleEventSubmission(database: AppDatabase.shared.dbQueue,
        writer: GoogleEventWriter(token: { $0 }, invalidate: { _ in }, transport: { req in
            let account = String((req.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst(7))
            guard emails.contains(account), let url = req.url else { throw GoogleCreationError.permission }
            let data: Data
            if req.httpMethod == "POST", let body = req.httpBody {
                data = body
            } else {
                data = try JSONEncoder().encode(target(account))
            }
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }), refresh: { request in
            try? await AppDatabase.shared.dbQueue.write { db in
                let rows = try CalendarEvent.filter(CalendarEvent.Columns.accountEmail == request.email
                    && CalendarEvent.Columns.calendarId == request.calendarID
                    && CalendarEvent.Columns.eventId == request.eventID).fetchAll(db)
                for event in EventDeduplicator.deduplicate(rows, primaryEmail: request.email, colorFor: { _, _ in nil }) {
                    try event.save(db)
                }
            }
        })
    static var service: GoogleEventService {
        GoogleEventService(accounts: { emails }, calendars: { [target($0)] },
            hasWrite: { grants.contains($0) }, authorize: { email in
                try await AppDatabase.shared.dbQueue.write { db in
                    try CalendarSource(accountEmail: email, calendarId: email, summary: "Preview",
                        isPrimary: true, accessRole: "owner", isSelected: true).save(db)
                    try db.execute(sql: "UPDATE connected_account SET grantedScopes = ? WHERE email = ?",
                        arguments: [GoogleOAuthClient.scope + " " + GoogleOAuthClient.writeScope, email])
                }
                grants.insert(email)
            }, pending: { try GoogleEventSubmission.pending($0, in: AppDatabase.shared.dbQueue) },
            discard: { try await submission.discard($0) },
            submit: { try await submission.submit($0, retry: $1) })
    }
}
#endif
