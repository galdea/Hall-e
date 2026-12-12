import Foundation
import GRDB

/// Orchestrates connecting/removing Google accounts:
/// interactive OAuth → identify the account via its primary calendar →
/// persist account + calendar sources + refresh token (Keychain).
@MainActor
enum GoogleAccountManager {
    private static let palette = ["#3B82F6", "#10B981", "#F59E0B", "#EF4444", "#8B5CF6", "#EC4899", "#14B8A6"]

    // Removal supersedes an authorization that is waiting in the browser or Keychain.
    private static var updates: [String: UUID] = [:]

    private static func beginUpdate(_ email: String) throws -> UUID {
        guard updates[email] == nil else {
            throw GoogleCreationError.invalid("An account change is already in progress. Wait for it to finish and try again.")
        }
        let id = UUID()
        updates[email] = id
        return id
    }

    private static func finishUpdate(_ email: String, _ id: UUID) {
        if updates[email] == id { updates[email] = nil }
    }

    enum AccountError: Error, LocalizedError {
        case noRefreshToken
        case cannotIdentifyAccount
        var errorDescription: String? {
            switch self {
            case .noRefreshToken: "Google did not return a refresh token. Remove the app's access in your Google account and reconnect."
            case .cannotIdentifyAccount: "Could not read the account's primary calendar to identify it."
            }
        }
    }

    /// Runs the full add-account flow. Returns the connected account's email.
    @discardableResult
    static func addAccount(expectedEmail: String? = nil, includeGmail: Bool = false) async throws -> String {
        let model = AccountAgendaModel.shared
        let account = try model.requireCalendarOwner()
        guard let owner = model.partition else { throw AccountAgendaError.session }
        // A client that cannot exchange its code would only send the user through Google's consent
        // screen to fail at the end of it, so it counts as no client at all.
        guard let config = GoogleClientConfig.load(), config.canExchange else {
            throw GoogleClientConfig.ConfigError.notImported
        }
        let requested = includeGmail ? GoogleOAuthClient.gmailScopeRequest(existing: nil) : [GoogleOAuthClient.scope]
        let client = GoogleOAuthClient(config: config, requestedScopes: requested.sorted().joined(separator: " "), loginHint: expectedEmail)
        let tokens = try await client.authorize()
        if includeGmail {
            let granted = Set((tokens.scope ?? "").split(separator: " ").map(String.init))
            guard requested.isSubset(of: granted) else { throw GoogleCreationError.permission }
        }
        guard let refresh = tokens.refreshToken else { throw AccountError.noRefreshToken }

        // Identify the account: prime the token cache, then read calendarList and
        // find the primary calendar (its id is the account email).
        let (email, calendars) = try await identifyCalendars(accessToken: tokens.accessToken,
                                                              expiresIn: tokens.expiresIn)
        if let expectedEmail, email.caseInsensitiveCompare(expectedEmail) != .orderedSame {
            throw GoogleCreationError.invalid(PublicUICopy.text("Choose the Google account you want to reconnect: " + expectedEmail,
                                                              "Elige la cuenta de Google que quieres volver a conectar: " + expectedEmail))
        }
        let update = try beginUpdate(email)
        defer { finishUpdate(email, update) }
        let existing = try await AppDatabase.shared.dbQueue.read { try ConnectedAccount.fetchOne($0, key: email) }
        guard existing?.ownerPartition == nil || existing?.ownerPartition == owner else {
            throw GoogleCreationError.invalid("This calendar connection is already in use on this Mac.")
        }
        if includeGmail, let existing {
            let prior = Set((existing.grantedScopes ?? "").split(separator: " ").map(String.init))
            let granted = Set((tokens.scope ?? "").split(separator: " ").map(String.init))
            guard prior.isSubset(of: granted) else { throw GoogleCreationError.permission }
        }
        try await model.changeCalendarDirectory(email, adding: true, account: account)
        guard model.account == account, updates[email] == update else { throw AccountAgendaError.session }
        // Persist only after the account service acknowledged this owner's link.
        try await KeychainStore.setAsync(refresh, account: KeychainStore.googleRefreshAccount(email: email))
        guard model.account == account, updates[email] == update else { throw GoogleCreationError.permission }
        await TokenStore.shared.seed(email: email, accessToken: tokens.accessToken, expiresIn: tokens.expiresIn)
        guard updates[email] == update else { throw GoogleCreationError.permission }
        guard model.account == account else { throw AccountAgendaError.session }
        try await persistAccount(email: email, owner: owner, scopes: tokens.scope, calendars: calendars)
        await SyncCoordinator.shared.syncAll()
        Log.oauth.info("Connected Google account \(email, privacy: .private)")
        return email
    }

    /// Called only from the explicit Enable writing button. No background scope upgrades.
    static func enableCalendarWriting(email: String) async throws {
        let model = AccountAgendaModel.shared
        let hallAccount = try model.requireCalendarOwner()
        guard let owner = model.partition else { throw AccountAgendaError.session }
        guard let config = GoogleClientConfig.load(), config.canExchange else { throw GoogleClientConfig.ConfigError.notImported }
        let update = try beginUpdate(email)
        defer { finishUpdate(email, update) }
        let connected = try await AppDatabase.shared.dbQueue.read { try ConnectedAccount.fetchOne($0, key: email) }
        guard let connected, connected.ownerPartition == owner else { throw GoogleCreationError.permission }
        let requested = GoogleOAuthClient.calendarWritingScopeRequest(existing: connected.grantedScopes)
        let client = GoogleOAuthClient(config: config, requestedScopes: requested.sorted().joined(separator: " "), loginHint: email)
        let tokens = try await client.authorize()
        let granted = Set((tokens.scope ?? "").split(separator: " ").map(String.init))
        guard requested.isSubset(of: granted) else {
            throw GoogleCreationError.permission
        }
        let placeholder = "write-consent-\(UUID().uuidString)"
        await TokenStore.shared.seed(email: placeholder, accessToken: tokens.accessToken, expiresIn: tokens.expiresIn)
        defer { Task { await TokenStore.shared.invalidate(placeholder) } }
        let entries = try await GoogleCalendarAPI(email: placeholder, tokenStore: .shared).calendarList()
        guard let identified = entries.first(where: { $0.primary == true })?.id,
              identified.caseInsensitiveCompare(email) == .orderedSame else {
            throw GoogleCreationError.invalid("The selected Google account does not match this calendar account.")
        }
        // Complete identity and permission validation before replacing any credential.
        let stillConnected = try await AppDatabase.shared.dbQueue.read { try ConnectedAccount.fetchOne($0, key: email) }
        guard model.account == hallAccount, updates[email] == update, stillConnected?.ownerPartition == owner, stillConnected?.addedAt == connected.addedAt else {
            throw GoogleCreationError.permission
        }
        guard let refresh = tokens.refreshToken else { throw AccountError.noRefreshToken }
        try await KeychainStore.setAsync(refresh, account: KeychainStore.googleRefreshAccount(email: email))
        guard updates[email] == update else { throw GoogleCreationError.permission }
        guard model.account == hallAccount else { throw AccountAgendaError.session }
        await TokenStore.shared.seed(email: email, accessToken: tokens.accessToken, expiresIn: tokens.expiresIn)
        try await AppDatabase.shared.dbQueue.write { db in
            guard var account = try ConnectedAccount.fetchOne(db, key: email),
                  account.addedAt == connected.addedAt else {
                throw GoogleCreationError.permission
            }
            account.grantedScopes = tokens.scope; account.needsReauth = false
            try account.update(db)
            for entry in entries {
                try db.execute(sql: "UPDATE calendar_source SET accessRole = ? WHERE accountEmail = ? AND calendarId = ?",
                    arguments: [entry.accessRole ?? "reader", email, entry.id])
            }
        }
    }

    /// Explicit Gmail consent. Desktop OAuth must request the full existing scope set again.
    static func enableGmailReadOnly(email: String) async throws {
        let model = AccountAgendaModel.shared
        let hallAccount = try model.requireCalendarOwner()
        guard let owner = model.partition else { throw AccountAgendaError.session }
        guard let config = GoogleClientConfig.load(), config.canExchange else { throw GoogleClientConfig.ConfigError.notImported }
        let update = try beginUpdate(email)
        defer { finishUpdate(email, update) }
        let connected = try await AppDatabase.shared.dbQueue.read { try ConnectedAccount.fetchOne($0, key: email) }
        guard let connected, connected.ownerPartition == owner else { throw GoogleCreationError.permission }
        // Installed apps must request the complete set again; keep any previously
        // granted calendar scopes and ask for Gmail only after an explicit action.
        let requested = GoogleOAuthClient.gmailScopeRequest(existing: connected.grantedScopes)
        let client = GoogleOAuthClient(config: config, requestedScopes: requested.sorted().joined(separator: " "), loginHint: email)
        let tokens = try await client.authorize()
        let granted = Set((tokens.scope ?? "").split(separator: " ").map(String.init))
        guard requested.isSubset(of: granted) else {
            throw GoogleCreationError.permission
        }
        let placeholder = "gmail-consent-\(UUID().uuidString)"
        await TokenStore.shared.seed(email: placeholder, accessToken: tokens.accessToken, expiresIn: tokens.expiresIn)
        defer { Task { await TokenStore.shared.invalidate(placeholder) } }
        let entries = try await GoogleCalendarAPI(email: placeholder, tokenStore: .shared).calendarList()
        guard let identified = entries.first(where: { $0.primary == true })?.id,
              identified.caseInsensitiveCompare(email) == .orderedSame else {
            throw GoogleCreationError.invalid("The selected Google account does not match this calendar account.")
        }
        // Complete identity and permission validation before replacing any credential.
        let stillConnected = try await AppDatabase.shared.dbQueue.read { try ConnectedAccount.fetchOne($0, key: email) }
        guard model.account == hallAccount, updates[email] == update, stillConnected?.ownerPartition == owner, stillConnected?.addedAt == connected.addedAt else {
            throw GoogleCreationError.permission
        }
        guard let refresh = tokens.refreshToken else { throw AccountError.noRefreshToken }
        try await KeychainStore.setAsync(refresh, account: KeychainStore.googleRefreshAccount(email: email))
        guard updates[email] == update else { throw GoogleCreationError.permission }
        guard model.account == hallAccount else { throw AccountAgendaError.session }
        await TokenStore.shared.seed(email: email, accessToken: tokens.accessToken, expiresIn: tokens.expiresIn)
        try await AppDatabase.shared.dbQueue.write { db in
            guard var account = try ConnectedAccount.fetchOne(db, key: email),
                  account.addedAt == connected.addedAt else {
                throw GoogleCreationError.permission
            }
            account.grantedScopes = tokens.scope; account.needsReauth = false
            try account.update(db)
            for entry in entries {
                try db.execute(sql: "UPDATE calendar_source SET accessRole = ? WHERE accountEmail = ? AND calendarId = ?",
                    arguments: [entry.accessRole ?? "reader", email, entry.id])
            }
        }
    }

    static func removeAccount(_ email: String) async throws {
        let model = AccountAgendaModel.shared
        let account = try model.requireCalendarOwner()
        guard let owner = model.partition else { throw AccountAgendaError.session }
        let update = try beginUpdate(email)
        defer { finishUpdate(email, update) }
        let local = try await AppDatabase.shared.dbQueue.read { try ConnectedAccount.fetchOne($0, key: email) }
        if local?.ownerPartition == owner, try GoogleEventSubmission.pending(email, in: AppDatabase.shared.dbQueue) != nil {
            throw GoogleCreationError.invalid("Resolve the saved Google event before disconnecting this account.")
        }
        try await model.changeCalendarDirectory(email, adding: false, account: account)
        guard local?.ownerPartition == owner else { return }
        await TokenStore.shared.invalidate(email)
        try await AppDatabase.shared.dbQueue.write { db in
            guard try ConnectedAccount.fetchOne(db, key: email)?.ownerPartition == owner else { throw AccountAgendaError.session }
            _ = try ConnectedAccount.deleteOne(db, key: email)
            try CalendarEvent.filter(CalendarEvent.Columns.accountEmail == email).deleteAll(db)
        }
        await KeychainStore.deleteAsync(account: KeychainStore.googleRefreshAccount(email: email))
        await TokenStore.shared.invalidate(email)
        await SyncCoordinator.shared.rebuildAfterSourceChange()
    }

    static func toggleCalendar(accountEmail: String, calendarId: String, selected: Bool) {
        let owner = AccountAgendaModel.shared.partition
        Task {
            guard let owner else { return }
            try? await AppDatabase.shared.dbQueue.write { db in
                guard try ConnectedAccount.fetchOne(db, key: accountEmail)?.ownerPartition == owner else { return }
                try db.execute(sql: "UPDATE calendar_source SET isSelected = ? WHERE accountEmail = ? AND calendarId = ?",
                               arguments: [selected, accountEmail, calendarId])
                if !selected {
                    try CalendarEvent
                        .filter(CalendarEvent.Columns.accountEmail == accountEmail
                                && CalendarEvent.Columns.calendarId == calendarId)
                        .deleteAll(db)
                }
            }
            await SyncCoordinator.shared.rebuildAfterSourceChange()
        }
    }

    // MARK: - Helpers

    /// Uses a one-off access token to list calendars and returns the primary's id (email).
    private static func identifyCalendars(accessToken: String, expiresIn: Int?) async throws -> (String, [CalendarListEntry]) {
        // Temporarily seed under a placeholder so the API client can fetch.
        let placeholder = "pending-\(UUID().uuidString)"
        await TokenStore.shared.seed(email: placeholder, accessToken: accessToken, expiresIn: expiresIn)
        defer { Task { await TokenStore.shared.invalidate(placeholder) } }
        let entries = try await GoogleCalendarAPI(email: placeholder, tokenStore: .shared).calendarList()

        guard let primary = entries.first(where: { $0.primary == true })?.id else {
            throw AccountError.cannotIdentifyAccount
        }
        return (primary, entries)
    }

    private static func persistAccount(email: String, owner: String, scopes: String?, calendars: [CalendarListEntry]) async throws {
        let colors = palette
        try await AppDatabase.shared.dbQueue.write { db in
            let color = colors[try ConnectedAccount.fetchCount(db) % colors.count]
            var account = try ConnectedAccount.fetchOne(db, key: email)
                ?? ConnectedAccount(email: email, displayName: nil, colorHex: color,
                                    addedAt: Date(), needsReauth: false, lastSyncAt: nil, lastSyncError: nil)
            guard account.ownerPartition == nil || account.ownerPartition == owner else { throw AccountAgendaError.session }
            if account.ownerPartition == nil,
               let data = try Data.fetchOne(db, sql: "SELECT request FROM google_event_submission WHERE email = ?", arguments: [email]) {
                // Interactive OAuth has just identified this exact legacy organizer. Preserve its immutable
                // marker and event ID so the new owner can deliberately reconcile any earlier invitation.
                var pending = try JSONDecoder().decode(GoogleEventRequest.self, from: data)
                guard pending.email.caseInsensitiveCompare(email) == .orderedSame, pending.ownerPartition == nil else {
                    throw AccountAgendaError.session
                }
                pending.ownerPartition = owner
                try db.execute(sql: "UPDATE google_event_submission SET request=? WHERE email=?", arguments: [try JSONEncoder().encode(pending), email])
            }
            account.ownerPartition = owner
            account.needsReauth = false
            account.grantedScopes = scopes
            try account.save(db)

            try CalendarSource.updateGoogleList(calendars, accountEmail: email, selectNewPrimary: true, in: db)
        }
    }
}
