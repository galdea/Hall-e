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
        return Self(accounts: {
            try await db.read {
                try ConnectedAccount.fetchAll($0).map(\.email).filter { $0 != MacCalendarProvider.accountID }.sorted()
            }
        }, calendars: { email in
            guard let connected = try await db.read({ try ConnectedAccount.fetchOne($0, key: email) }) else {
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
            return entries.filter(\.permitsNewEvent)
        }, hasWrite: { email in
            try await db.read {
                guard let account = try ConnectedAccount.fetchOne($0, key: email) else { return false }
                return !account.needsReauth && GoogleOAuthClient.hasReadAndWrite(account.grantedScopes)
            }
        }, authorize: { try await GoogleAccountManager.enableCalendarWriting(email: $0) },
           pending: { try GoogleEventSubmission.pending($0, in: db) },
           discard: { try await GoogleEventSubmission.shared.discard($0) },
           submit: { request, retry in
               guard AppDatabase.shared.isPersistent else {
                   throw GoogleCreationError.invalid("Reopen Hall-e with working local storage before creating a Google event.")
               }
               try await GoogleEventSubmission.shared.submit(request, retry: retry)
           })
    }
}

@MainActor
final class GoogleEventSubmission {
    static let shared = GoogleEventSubmission(database: AppDatabase.shared.dbQueue,
        writer: GoogleEventWriter(token: { try await TokenStore.shared.accessToken(for: $0) },
                                  invalidate: { await TokenStore.shared.invalidate($0) }),
        refresh: { request in await SyncCoordinator.shared.refreshCreatedEvent(request) })

    let database: DatabaseQueue
    let writer: GoogleEventWriter
    let refresh: (GoogleEventRequest) async -> Void
    private var active = Set<String>()
    init(database: DatabaseQueue, writer: GoogleEventWriter, refresh: @escaping (GoogleEventRequest) async -> Void) {
        self.database = database
        self.writer = writer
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
        let bytes = try JSONEncoder().encode(request)
        try await database.write { db in
            guard GoogleOAuthClient.hasReadAndWrite(try ConnectedAccount.fetchOne(db, key: request.email)?.grantedScopes) else {
                throw GoogleCreationError.permission
            }
            let prior = try Data.fetchOne(db, sql: "SELECT request FROM google_event_submission WHERE email = ?", arguments: [request.email])
            if let prior {
                guard retry, try JSONDecoder().decode(GoogleEventRequest.self, from: prior) == request else {
                    throw GoogleCreationError.invalid("Check this organizer’s saved request first.")
                }
            } else {
                guard !retry else { throw GoogleCreationError.invalid("This saved request has already been resolved.") }
                try db.execute(sql: "INSERT INTO google_event_submission (email, request) VALUES (?, ?)", arguments: [request.email, bytes])
            }
        }
        let event: GEvent
        do { event = try await writer.create(request, retry: retry) }
        catch {
            if !retry, let issue = error as? GoogleCreationError {
                switch issue {
                case .permission, .invalid, .rejected:
                    try await clear(request)
                case .uncertain: break
                }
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
        guard !active.contains(request.email) else { throw GoogleCreationError.invalid("Wait for the current save to finish.") }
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
