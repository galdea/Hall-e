import Testing
import Foundation
import GRDB
@testable import HallE

/// The derived `unified_event` cache is range-additive: a rebuild replaces the
/// rows for the window it was asked for and leaves browsed months alone. These
/// cover what that must still guarantee — no row survives its backing
/// `calendar_event`, and no row is dropped just because another calendar changed.
@Suite("Agenda cache invalidation")
struct AgendaCacheInvalidationTests {
    private let classifier = MeetingClassifier(projects: [], rules: UserRuleStore())

    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = .current; return c
    }

    private func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
        var c = DateComponents()
        c.year = year; c.month = month; c.day = day; c.hour = hour
        return cal.date(from: c)!
    }

    private func raw(_ uid: String, account: String = "a@x.com", calendarId: String = "work",
                     start: Date, end: Date, allDay: Bool = false,
                     title: String? = nil) -> CalendarEvent {
        CalendarEvent(accountEmail: account, calendarId: calendarId, eventId: "\(account)-\(uid)",
                      iCalUID: uid, title: title ?? uid, startTs: start, endTs: end,
                      isAllDay: allDay, status: "confirmed", myResponseStatus: "accepted",
                      organizerEmail: nil, attendeesJSON: nil, meetingURL: nil, location: nil,
                      descriptionText: nil, htmlLink: nil, originalStartTs: nil, etag: nil,
                      updatedAt: nil, fetchedAt: Date())
    }

    private func rebuild(_ database: AppDatabase, from timeMin: Date, to timeMax: Date) throws {
        try database.dbQueue.write { db in
            try SyncCoordinator.rebuildDerivedEvents(in: db, timeMin: timeMin, timeMax: timeMax,
                                                     primaryEmail: nil, classifier: classifier,
                                                     directory: []) { _, _ in nil }
        }
    }

    private func derivedKeys(_ database: AppDatabase) throws -> Set<String> {
        Set(try database.dbQueue.read { try UnifiedEvent.fetchAll($0) }.map(\.dedupKey))
    }

    @Test func lateRangeReadCannotRemoveAnAcknowledgedInsert() throws {
        let database = try AppDatabase(inMemory: true)
        let start = at(2027, 3, 14), end = at(2027, 3, 15)
        let queryStarted = at(2027, 3, 1, 10), acknowledged = at(2027, 3, 1, 11)
        var created = raw("new", start: start, end: end, title: "New meeting")
        created.fetchedAt = acknowledged
        var stale = created
        stale.title = "Older snapshot"
        stale.fetchedAt = queryStarted
        try database.dbQueue.write { db in
            try ConnectedAccount(email: created.accountEmail, displayName: nil, colorHex: "#fff", addedAt: start,
                                 needsReauth: false).insert(db)
            try CalendarSource(accountEmail: created.accountEmail, calendarId: created.calendarId, summary: "Work",
                               isPrimary: false, accessRole: "writer", isSelected: true).insert(db)
            try created.save(db)

            func apply(_ events: [CalendarEvent], at fetchedAt: Date, preserving id: String? = nil) throws {
                try SyncCoordinator.replaceFetchedWindow(in: db, accountEmail: created.accountEmail,
                    calendarID: created.calendarId, timeMin: start, timeMax: end, fetchedAt: fetchedAt,
                    events: events, justCreatedID: id)
            }
            try apply([], at: queryStarted)
            try apply([stale], at: queryStarted)
            #expect(try CalendarEvent.fetchAll(db).map(\.title) == ["New meeting"])

            // Google may acknowledge the insert before the immediate list request includes it.
            try apply([], at: acknowledged.addingTimeInterval(1), preserving: created.eventId)
            #expect(try CalendarEvent.fetchCount(db) == 1)
            var confirmed = created
            confirmed.title = "Updated at Google"
            confirmed.fetchedAt = acknowledged.addingTimeInterval(2)
            try apply([confirmed], at: confirmed.fetchedAt)
            #expect(try CalendarEvent.fetchAll(db).map(\.title) == ["Updated at Google"])
            try apply([], at: confirmed.fetchedAt.addingTimeInterval(1))
            #expect(try CalendarEvent.fetchCount(db) == 0)
        }
    }

    // M14: a 5-day all-day event that began before the window, then cancelled
    // upstream so its raw row is gone. The old invalidation matched only
    // `startTs >= timeMin`, so the derived row was never touched again — and
    // since `timeMin` only moves forward, it never could be.
    @Test func cancelledEventStartingBeforeTheWindowIsNotLeftBehind() throws {
        let database = try AppDatabase(inMemory: true)
        let windowStart = at(2026, 7, 1)
        let windowEnd = at(2026, 7, 22)
        let offsite = raw("offsite", start: at(2026, 6, 28), end: at(2026, 7, 3), allDay: true)
        try database.dbQueue.write { try offsite.insert($0) }

        try rebuild(database, from: windowStart, to: windowEnd)
        var keys = try derivedKeys(database)
        #expect(keys == [EventDeduplicator.dedupKey(for: offsite)])

        // Cancelled upstream: the next fetch drops it from the raw window cache.
        try database.dbQueue.write { _ = try CalendarEvent.deleteAll($0) }
        try rebuild(database, from: windowStart, to: windowEnd)
        keys = try derivedKeys(database)
        #expect(keys.isEmpty)
    }

    // The same row, but it also *ended* before the window — only a backing-row
    // check can reach it, because no window rebuild ever covers it again.
    @Test func orphanedRowOutsideTheWindowIsRemoved() throws {
        let database = try AppDatabase(inMemory: true)
        let past = raw("last-month", start: at(2026, 5, 4), end: at(2026, 5, 9), allDay: true)
        try database.dbQueue.write { try past.insert($0) }
        try rebuild(database, from: at(2026, 5, 1), to: at(2026, 5, 22))
        var keys = try derivedKeys(database)
        #expect(keys.count == 1)

        try database.dbQueue.write { _ = try CalendarEvent.deleteAll($0) }
        try rebuild(database, from: at(2026, 7, 1), to: at(2026, 7, 22))
        keys = try derivedKeys(database)
        #expect(keys.isEmpty)
    }

    // M13: turning one calendar off scoped its raw delete correctly but then
    // wiped the whole derived table. Only the deselected calendar's meetings
    // may disappear — including in months the user had already browsed, which
    // `syncVisiblePeriod()` will not fetch a second time.
    @Test func deselectingOneCalendarLeavesTheOtherAccountsBrowsedMonths() throws {
        let database = try AppDatabase(inMemory: true)
        let near = (at(2026, 7, 1), at(2026, 7, 22))
        let browsed = (at(2026, 10, 1), at(2026, 11, 1))

        let keptNear = raw("kept-near", account: "a@x.com", start: at(2026, 7, 6, 9), end: at(2026, 7, 6, 10))
        let keptFar = raw("kept-far", account: "a@x.com", start: at(2026, 10, 8, 9), end: at(2026, 10, 8, 10))
        let droppedNear = raw("dropped-near", account: "b@y.com", calendarId: "personal",
                              start: at(2026, 7, 7, 9), end: at(2026, 7, 7, 10))
        let droppedFar = raw("dropped-far", account: "b@y.com", calendarId: "personal",
                             start: at(2026, 10, 9, 9), end: at(2026, 10, 9, 10))
        try database.dbQueue.write { db in
            for e in [keptNear, keptFar, droppedNear, droppedFar] { try e.insert(db) }
        }
        try rebuild(database, from: near.0, to: near.1)
        try rebuild(database, from: browsed.0, to: browsed.1)   // the user browses October
        var keys = try derivedKeys(database)
        #expect(keys.count == 4)

        // The toggle handler's scoped raw delete, then the rebuild it now runs.
        try database.dbQueue.write { db in
            _ = try CalendarEvent
                .filter(CalendarEvent.Columns.accountEmail == "b@y.com"
                        && CalendarEvent.Columns.calendarId == "personal")
                .deleteAll(db)
        }
        try rebuild(database, from: near.0, to: near.1)

        keys = try derivedKeys(database)
        #expect(keys == [EventDeduplicator.dedupKey(for: keptNear),
                         EventDeduplicator.dedupKey(for: keptFar)])
    }

    // Agenda rows that never came from a calendar — a detected call, a shared
    // meeting, an imported recording — have no backing raw row by design. Only
    // the orphan sweep could reach them, so this one sits outside the rebuilt
    // window: a row *inside* it is replaced wholesale, as it always was.
    @Test func syntheticAgendaRowsSurviveARebuild() throws {
        let database = try AppDatabase(inMemory: true)
        let local = UnifiedEvent(dedupKey: "local:call-1", title: "WhatsApp call",
                                 startTs: at(2026, 10, 6, 9), endTs: at(2026, 10, 6, 10),
                                 isAllDay: false, status: "confirmed", effectiveResponse: nil,
                                 meetingURL: nil, location: nil, descriptionText: nil, htmlLink: nil,
                                 organizerEmail: nil, attendeesJSON: nil, iCalUID: nil,
                                 winnerAccountEmail: "local", projectId: nil, projectConfidence: nil,
                                 sourcesJSON: "[]")
        try database.dbQueue.write { try local.insert($0) }

        try rebuild(database, from: at(2026, 7, 1), to: at(2026, 7, 22))
        let keys = try derivedKeys(database)
        #expect(keys == ["local:call-1"])
    }

    @Test func onlyDeduplicatorKeysCountAsCalendarDerived() {
        let event = raw("uid-1", start: at(2026, 7, 6, 9), end: at(2026, 7, 6, 10))
        #expect(EventDeduplicator.isCalendarDerived(EventDeduplicator.dedupKey(for: event)))
        var untitled = event
        untitled.iCalUID = nil
        #expect(EventDeduplicator.isCalendarDerived(EventDeduplicator.dedupKey(for: untitled)))
        #expect(!EventDeduplicator.isCalendarDerived("local:call-1"))
        #expect(!EventDeduplicator.isCalendarDerived("shared:abc"))
    }

    // The rebuild still has to replace the window it was asked for.
    @Test func rebuildRefreshesEventsInsideTheWindow() throws {
        let database = try AppDatabase(inMemory: true)
        var standup = raw("standup", start: at(2026, 7, 6, 9), end: at(2026, 7, 6, 10), title: "Standup")
        try database.dbQueue.write { try standup.insert($0) }
        try rebuild(database, from: at(2026, 7, 1), to: at(2026, 7, 22))

        standup.title = "Standup (moved room)"
        try database.dbQueue.write { try standup.update($0) }
        try rebuild(database, from: at(2026, 7, 1), to: at(2026, 7, 22))

        let titles = try database.dbQueue.read { try UnifiedEvent.fetchAll($0) }.map(\.title)
        #expect(titles == ["Standup (moved room)"])
    }
}
