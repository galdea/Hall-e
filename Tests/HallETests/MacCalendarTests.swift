import EventKit
import Foundation
import Testing
import GRDB
@testable import HallE

@Suite("Mac calendars")
struct MacCalendarTests {
    private func source(_ id: String, selected: Bool = false) -> CalendarSource {
        CalendarSource(accountEmail: MacCalendarProvider.accountID, calendarId: id,
                       summary: "Exchange · Work", isPrimary: false, accessRole: "reader", isSelected: selected)
    }

    @Test func refreshPreservesSelectionAndNewCalendarsStayOff() throws {
        let database = try AppDatabase(inMemory: true)
        try database.dbQueue.write { db in
            try MacCalendarCache.replaceSources([source("one")], in: db)
            var selected = source("one", selected: true)
            try selected.save(db)
            try MacCalendarCache.replaceSources([source("one"), source("two")], in: db)
            let calendars = try CalendarSource.fetchAll(db)
            #expect(calendars.first(where: { $0.calendarId == "one" })?.isSelected == true)
            #expect(calendars.first(where: { $0.calendarId == "two" })?.isSelected == false)
            try MacCalendarCache.replaceSources([source("two")], in: db)
            #expect(try CalendarSource.fetchCount(db) == 1)
        }
    }

    @Test func disconnectPreservesOtherAccountsAndCanRepeat() throws {
        let database = try AppDatabase(inMemory: true)
        try database.dbQueue.write { db in
            var google = ConnectedAccount(email: "test@example.com", colorHex: "#000000", addedAt: Date(), needsReauth: false)
            try google.save(db)
            try MacCalendarCache.replaceSources([source("one")], in: db)
            var imported = CalendarEvent(accountEmail: MacCalendarProvider.accountID, calendarId: "one", eventId: "meeting",
                                         title: "Meeting", startTs: Date(), endTs: Date().addingTimeInterval(60),
                                         isAllDay: false, status: "confirmed", fetchedAt: Date())
            try imported.save(db)
            var other = imported
            other.accountEmail = google.email
            try other.save(db)
            try MacCalendarCache.remove(in: db)
            try MacCalendarCache.remove(in: db)
            #expect(try CalendarEvent.fetchAll(db).map(\.accountEmail) == [google.email])
            #expect(try CalendarSource.fetchCount(db) == 0)
            #expect(try ConnectedAccount.fetchAll(db).map(\.email) == [google.email])
        }
    }

    @Test func revokedPermissionKeepsOnlyTheOwnersSelectedIDsUntilDisconnect() throws {
        let db = try AppDatabase(inMemory: true)
        try db.dbQueue.write { db in
            try MacCalendarCache.replaceSources([source("work"), source("home")], in: db, owner: "owner-A")
            try source("work", selected: true).save(db)
            let privateEvent = CalendarEvent(accountEmail: MacCalendarProvider.accountID, calendarId: "work", eventId: "fake",
                                             title: "Synthetic", startTs: Date(), endTs: Date().addingTimeInterval(60),
                                             isAllDay: false, status: "confirmed", fetchedAt: Date())
            try privateEvent.insert(db)

            #expect(try MacCalendarCache.bookingCalendarIDs(in: db, owner: "owner-B").isEmpty)
            try MacCalendarCache.suspend(in: db, owner: "owner-B")
            #expect(try CalendarEvent.fetchCount(db) == 1)
            let initialConnection = try ConnectedAccount.fetchOne(db, key: MacCalendarProvider.accountID)
            let before = try #require(initialConnection)
            try MacCalendarCache.suspend(in: db, owner: "owner-A")
            let revokedConnection = try ConnectedAccount.fetchOne(db, key: MacCalendarProvider.accountID)
            let suspended = try #require(revokedConnection)
            #expect(suspended.addedAt != before.addedAt && suspended.needsReauth)
            #expect(try MacCalendarCache.bookingCalendarIDs(in: db, owner: "owner-A") == ["work"])
            #expect(try CalendarEvent.fetchCount(db) == 0)
            #expect(try CalendarSource.fetchAll(db).map(\.summary) == [""])

            let reloaded = [source("work"), source("home")]
            try MacCalendarCache.acceptRefresh(reloaded, in: db, observed: before, enabled: true, authorized: true)
            #expect(try CalendarSource.fetchAll(db).map(\.summary) == [""])
            try MacCalendarCache.acceptRefresh(reloaded, in: db, observed: suspended, enabled: true, authorized: false)
            #expect(try CalendarSource.fetchAll(db).map(\.summary) == [""])
            try MacCalendarCache.acceptRefresh(reloaded, in: db, observed: suspended, enabled: true, authorized: true)
            #expect(try CalendarSource.fetchCount(db) == 2)
            #expect(try MacCalendarCache.bookingCalendarIDs(in: db, owner: "owner-A") == ["work"])
            try MacCalendarCache.remove(in: db)
            #expect(try MacCalendarCache.bookingCalendarIDs(in: db, owner: "owner-A").isEmpty)
        }
    }

    @Test func macBookingChecksLongIntervalsAndFailsClosedIfPermissionChanges() throws {
        let start = Date(timeIntervalSince1970: 10), end = start.addingTimeInterval(5 * 365 * 86400)
        var windows = [DateInterval]()
        try MacCalendarProvider.checkIntervals(from: start, to: end, authorized: { true }) { from, to in
            windows.append(DateInterval(start: from, end: to))
            return false
        }
        #expect(windows.count == 5 && windows.first?.start == start && windows.last?.end == end)
        #expect(zip(windows, windows.dropFirst()).allSatisfy { $0.end == $1.start })
        #expect(throws: AccountAgendaError.self) {
            try MacCalendarProvider.checkIntervals(from: start, to: end, authorized: { true }) { _, to in to == end }
        }
        var readable = true
        #expect(throws: MacCalendarProvider.CalendarAccessError.self) {
            try MacCalendarProvider.checkIntervals(from: start, to: end, authorized: { readable }) { _, _ in
                readable = false
                return false
            }
        }
    }

    @Test func onlyBusyIntersectingMacOccurrencesBlockBooking() {
        let from = Date(timeIntervalSince1970: 100), to = Date(timeIntervalSince1970: 200)
        func busy(_ begin: TimeInterval = 120, _ finish: TimeInterval = 125, _ status: EKEventStatus = .confirmed,
                  _ availability: EKEventAvailability = .busy, declined: Bool = false) -> Bool {
            MacCalendarProvider.occupies(start: Date(timeIntervalSince1970: begin), end: Date(timeIntervalSince1970: finish),
                                        status: status, availability: availability, declined: declined, from: from, to: to)
        }
        #expect(busy())
        #expect(busy(1, 220, .tentative, .tentative))
        #expect(busy(120, 125, .none, .notSupported))
        #expect(!busy(1, 100))
        #expect(!busy(200, 225))
        #expect(!busy(125, 125))
        #expect(!busy(120, 125, .canceled))
        #expect(!busy(120, 125, .confirmed, .free))
        #expect(!busy(declined: true))
    }

    @Test func recurringInstancesDoNotOverwriteEachOther() {
        let first = MacCalendarEventMapper.occurrenceID(identifier: "series", start: Date(timeIntervalSince1970: 100))
        let next = MacCalendarEventMapper.occurrenceID(identifier: "series", start: Date(timeIntervalSince1970: 200))
        #expect(first != next)
        #expect(first == MacCalendarEventMapper.occurrenceID(identifier: "series", start: Date(timeIntervalSince1970: 100)))
    }

    @Test func parsesTeamsLinksAndRejectsLookalikeDomains() {
        #expect(EventMapper.firstMeetingURL(in: "Join: https://teams.microsoft.com/l/meetup-join/123") == "https://teams.microsoft.com/l/meetup-join/123")
        #expect(EventMapper.firstMeetingURL(in: "<a href=\"https://teams.cloud.microsoft/meet/123?p=abc&amp;x=1\">Join</a>") == "https://teams.cloud.microsoft/meet/123?p=abc&x=1")
        #expect(EventMapper.firstMeetingURL(in: "https://teams.live.com/meet/123") != nil)
        #expect(EventMapper.firstMeetingURL(in: "https://company.zoom.us/j/123") != nil)
        #expect(EventMapper.firstMeetingURL(in: "https://evil.example/teams.microsoft.com/l/meetup") == nil)
        #expect(EventMapper.firstMeetingURL(in: "https://teams.microsoft.com.evil.example/join") == nil)
    }
}
