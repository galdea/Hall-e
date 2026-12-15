import EventKit
import Foundation
import GRDB

/// Reads only calendars that the user selects. Account authentication belongs to macOS.
@MainActor
final class MacCalendarProvider {
    static let shared = MacCalendarProvider()
    nonisolated static let accountID = "macos-calendars"
    private let store = EKEventStore()
    nonisolated static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "macCalendarsEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "macCalendarsEnabled") }
    }
    nonisolated static var authorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    /// Passive EventKit inventory without triggering any permission prompt.
    nonisolated static func passiveDiscoveryStatus(
        status: EKAuthorizationStatus = EKEventStore.authorizationStatus(for: .event)
    ) -> [DiscoveredSource] {
        ContextualCalendarDiscovery.discoverWithoutPrompting(status: status)
    }

    func connect() async throws {
        let model = AccountAgendaModel.shared
        let account = try model.requireCalendarOwner()
        guard let owner = model.partition else { throw AccountAgendaError.session }
        guard try await store.requestFullAccessToEvents() else {
            throw CalendarAccessError.denied
        }
        guard model.account == account else { throw AccountAgendaError.session }
        try await AppDatabase.shared.dbQueue.write { db in
            let previous = try ConnectedAccount.fetchOne(db, key: Self.accountID)
            guard previous?.ownerPartition == nil || previous?.ownerPartition == owner else { throw CalendarAccessError.denied }
            try MacCalendarCache.replaceSources([], in: db, owner: owner, claimOnly: true)
        }
        Self.enabled = true
        try await refreshSources()
        await SyncCoordinator.shared.syncAll()
    }

    func disconnect() async throws {
        guard let owner = AccountAgendaModel.shared.partition,
              try await AppDatabase.shared.dbQueue.read({ try ConnectedAccount.fetchOne($0, key: Self.accountID)?.ownerPartition }) == owner else { throw AccountAgendaError.session }
        Self.enabled = false
        try await removeCache(owner: owner)
        await SyncCoordinator.shared.rebuildAfterSourceChange()
    }

    func refreshSources() async throws {
        guard let owner = AccountAgendaModel.shared.partition,
              let connection = try await AppDatabase.shared.dbQueue.read({ try ConnectedAccount.fetchOne($0, key: Self.accountID) }),
              connection.ownerPartition == owner, AccountAgendaModel.shared.partition == owner else { return }
        guard Self.enabled else {
            try await removeCache(owner: owner)
            return
        }
        guard Self.authorized else {
            try await AppDatabase.shared.dbQueue.write { db in
                try MacCalendarCache.suspend(in: db, owner: owner)
            }
            return
        }
        let sources = store.calendars(for: .event).map { calendar in
            CalendarSource(accountEmail: Self.accountID, calendarId: calendar.calendarIdentifier,
                           summary: "\(calendar.source.title) · \(calendar.title)", colorHex: nil,
                           isPrimary: false, accessRole: "reader", isSelected: false)
        }
        try await AppDatabase.shared.dbQueue.write { db in
            try MacCalendarCache.acceptRefresh(sources, in: db, observed: connection,
                                               enabled: Self.enabled, authorized: Self.authorized)
        }
    }

    func events(calendarID: String, from: Date, to: Date, fetchedAt: Date) throws -> [(CalendarEvent, Bool)] {
        guard Self.enabled && Self.authorized else { throw CalendarAccessError.denied }
        guard let calendar = store.calendar(withIdentifier: calendarID) else { throw CalendarAccessError.missingCalendar }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: [calendar])
        return store.events(matching: predicate).compactMap { event in
            MacCalendarEventMapper.map(event, fetchedAt: fetchedAt).map { ($0, event.availability == .free) }
        }
    }

    /// Query current EventKit instances only after single-account ownership and selection have been checked.
    func confirmAvailable(calendarIDs: [String], from start: Date, to end: Date) throws {
        guard !calendarIDs.isEmpty else { return }
        guard Self.enabled && Self.authorized else { throw CalendarAccessError.denied }
        let calendars = try calendarIDs.map { id in
            guard let calendar = store.calendar(withIdentifier: id) else { throw CalendarAccessError.missingCalendar }
            return calendar
        }
        try Self.checkIntervals(from: start, to: end, authorized: { Self.authorized }) { from, to in
            let query = store.predicateForEvents(withStart: from, end: to, calendars: calendars)
            return try store.events(matching: query).contains { event in
                guard let begin = event.startDate, let finish = event.endDate else { throw CalendarAccessError.missingCalendar }
                return Self.occupies(start: begin, end: finish, status: event.status, availability: event.availability,
                                     declined: event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } == true,
                                     from: from, to: to)
            }
        }
    }

    /// EventKit truncates a query exceeding four years. Verify all windows before declaring a long interval free.
    nonisolated static func checkIntervals(from start: Date, to end: Date, authorized: () -> Bool,
                                           busy: (Date, Date) throws -> Bool) throws {
        var cursor = start
        while cursor < end {
            guard authorized() else { throw CalendarAccessError.denied }
            let limit = min(end, cursor.addingTimeInterval(365 * 86400))
            if try busy(cursor, limit) { throw AccountAgendaError.response(409, "schedule_conflict") }
            cursor = limit
        }
        guard authorized() else { throw CalendarAccessError.denied }
    }

    nonisolated static func occupies(start: Date, end: Date, status: EKEventStatus, availability: EKEventAvailability,
                                     declined: Bool, from: Date, to: Date) -> Bool {
        status != .canceled && availability != .free && !declined && start < end && start < to && end > from
    }

    private func removeCache(owner: String) async throws {
        try await AppDatabase.shared.dbQueue.write { db in
            guard try ConnectedAccount.fetchOne(db, key: Self.accountID)?.ownerPartition == owner else { return }
            try MacCalendarCache.remove(in: db)
        }
    }

    enum CalendarAccessError: LocalizedError {
        case denied, missingCalendar
        var errorDescription: String? {
            switch self {
            case .denied: PublicUICopy.text("Allow Calendar access in System Settings → Privacy & Security → Calendars, or disconnect Mac calendars in Imba-Context Account settings.",
                                             "Permite el acceso a Calendario en Ajustes del Sistema → Privacidad y seguridad → Calendarios, o desconecta los calendarios del Mac en los ajustes de Cuenta de Imba-Context.")
            case .missingCalendar: PublicUICopy.text("A selected Mac calendar could not be checked. Refresh your calendars in Account settings and try again.",
                                                      "No se pudo comprobar un calendario seleccionado del Mac. Actualiza tus calendarios en los ajustes de Cuenta y vuelve a intentarlo.")
            }
        }
    }
}

enum MacCalendarEventMapper {
    static func map(_ event: EKEvent, fetchedAt: Date) -> CalendarEvent? {
        guard let start = event.startDate, let end = event.endDate, end > start,
              let calendarID = event.calendar?.calendarIdentifier,
              let identifier = event.eventIdentifier else { return nil }
        let attendees = (event.attendees ?? []).map {
            EventAttendee(name: $0.name, email: email($0.url), responseStatus: response($0.participantStatus),
                          isSelf: $0.isCurrentUser, isOrganizer: $0.url == event.organizer?.url)
        }
        let meetingURL = [event.url?.absoluteString, event.location, event.notes]
            .compactMap { $0 }.compactMap { EventMapper.firstMeetingURL(in: $0) }.first
        return CalendarEvent(accountEmail: MacCalendarProvider.accountID, calendarId: calendarID,
                             eventId: occurrenceID(identifier: identifier, start: event.occurrenceDate ?? start),
                             iCalUID: event.calendarItemExternalIdentifier, title: event.title,
                             startTs: start, endTs: end, isAllDay: event.isAllDay,
                             status: event.status == .canceled ? "cancelled" : (event.status == .tentative ? "tentative" : "confirmed"),
                             myResponseStatus: attendees.first(where: \.isSelf)?.responseStatus,
                             organizerEmail: event.organizer.flatMap { email($0.url) },
                             attendeesJSON: (try? JSONEncoder().encode(attendees)).map { String(decoding: $0, as: UTF8.self) },
                             meetingURL: meetingURL, location: event.location, descriptionText: event.notes,
                             htmlLink: nil, originalStartTs: event.occurrenceDate, etag: nil,
                             updatedAt: event.lastModifiedDate, fetchedAt: fetchedAt)
    }
    static func occurrenceID(identifier: String, start: Date) -> String {
        "\(identifier)#\(start.timeIntervalSince1970)"
    }
    private static func email(_ url: URL) -> String? {
        url.scheme?.lowercased() == "mailto" ? String(url.absoluteString.dropFirst(7)).removingPercentEncoding : nil
    }
    private static func response(_ status: EKParticipantStatus) -> String? {
        switch status {
        case .accepted: "accepted"
        case .declined: "declined"
        case .tentative: "tentative"
        case .pending: "needsAction"
        default: nil
        }
    }
}

/// Pure database operations, shared by refresh and disconnect. Never touches provider data.
enum MacCalendarCache {
    static func replaceSources(_ sources: [CalendarSource], in db: Database, owner: String? = nil, claimOnly: Bool = false) throws {
            var account = try ConnectedAccount.fetchOne(db, key: MacCalendarProvider.accountID)
                ?? ConnectedAccount(email: MacCalendarProvider.accountID, displayName: "Calendars on this Mac",
                                    colorHex: "#14B8A6", addedAt: Date(), needsReauth: false,
                                    lastSyncAt: nil, lastSyncError: nil)
            account.needsReauth = false
            if let owner { account.ownerPartition = owner }
            try account.save(db)
            if claimOnly { return }
            let previous = try CalendarSource.filter(CalendarSource.Columns.accountEmail == MacCalendarProvider.accountID).fetchAll(db)
            let ids = Set(sources.map(\.calendarId))
            for old in previous where !ids.contains(old.calendarId) {
                try old.delete(db)
                try CalendarEvent.filter(CalendarEvent.Columns.accountEmail == MacCalendarProvider.accountID && CalendarEvent.Columns.calendarId == old.calendarId).deleteAll(db)
                // Invalidate derived caches, including previously browsed ranges.
                try UnifiedEvent.deleteAll(db)
            }
            for var source in sources {
                source.isSelected = previous.first(where: { $0.calendarId == source.calendarId })?.isSelected ?? false
                try source.save(db)
            }
    }
    /// The read and database write may straddle a disconnect, revocation or reconnect.
    static func acceptRefresh(_ sources: [CalendarSource], in db: Database, observed: ConnectedAccount,
                              enabled: Bool, authorized: Bool) throws {
        guard enabled, let owner = observed.ownerPartition,
              let current = try ConnectedAccount.fetchOne(db, key: MacCalendarProvider.accountID),
              current.ownerPartition == owner, current.addedAt == observed.addedAt,
              current.needsReauth == observed.needsReauth else { return }
        guard authorized else {
            try suspend(in: db, owner: owner)
            return
        }
        // This also restores a freshly authorized, previously suspended connection.
        try replaceSources(sources, in: db, owner: owner)
    }

    static func bookingCalendarIDs(in db: Database, owner: String) throws -> [String] {
        guard try ConnectedAccount.fetchOne(db, key: MacCalendarProvider.accountID)?.ownerPartition == owner else { return [] }
        return try CalendarSource.filter(CalendarSource.Columns.accountEmail == MacCalendarProvider.accountID
            && CalendarSource.Columns.isSelected == true).select(CalendarSource.Columns.calendarId).asRequest(of: String.self).fetchAll(db)
    }

    /// Remove readable content after permission revocation. Keep only the owner's selected IDs so
    /// an unchecked Mac calendar cannot silently turn into a free time slot.
    static func suspend(in db: Database, owner: String) throws {
        let key = MacCalendarProvider.accountID
        guard var account = try ConnectedAccount.fetchOne(db, key: key), account.ownerPartition == owner else { return }
        guard !account.needsReauth else { return }
        try CalendarEvent.filter(CalendarEvent.Columns.accountEmail == key).deleteAll(db)
        try CalendarSource.filter(CalendarSource.Columns.accountEmail == key && CalendarSource.Columns.isSelected == false).deleteAll(db)
        try db.execute(sql: "UPDATE calendar_source SET summary = '', colorHex = NULL WHERE accountEmail = ?", arguments: [key])
        // A fetch begun before revocation can return later. The window writer compares this
        // connection epoch before saving, including after Calendar access is restored.
        account.addedAt = max(Date(), account.addedAt.addingTimeInterval(1))
        account.needsReauth = true
        try account.update(db)
        try UnifiedEvent.deleteAll(db)
    }

    static func remove(in db: Database) throws {
            guard try ConnectedAccount.fetchOne(db, key: MacCalendarProvider.accountID) != nil else { return }
            try CalendarEvent.filter(CalendarEvent.Columns.accountEmail == MacCalendarProvider.accountID).deleteAll(db)
            try ConnectedAccount.deleteOne(db, key: MacCalendarProvider.accountID)
            try UnifiedEvent.deleteAll(db)
    }
}
