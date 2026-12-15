import Testing
import Foundation
@testable import HallE

@Suite struct CalendarOccupancyTests {
    let now = Date(timeIntervalSince1970: 0)
    func slot(_ email: String, _ start: Double, _ end: Double, response: String? = nil,
              free: Bool = false, status: String = "confirmed", uid: String? = nil) -> CalendarOccupancy? {
        let event = CalendarEvent(accountEmail: email, calendarId: email, eventId: email, iCalUID: uid,
            startTs: now.addingTimeInterval(start), endTs: now.addingTimeInterval(end),
            isAllDay: false, status: status, myResponseStatus: response, fetchedAt: now)
        return CalendarOccupancy(event, free: free)
    }
    @Test func onlyPendingInvitationsOverlap() {
        let rows = [slot("work", 10, 30), slot("home", 15, 40, response: "needsAction"),
                    slot("next", 30, 45, response: "needsAction"), slot("past", -2, -1, response: "needsAction")]
        #expect(CalendarOccupancy.conflicts(rows.compactMap { $0 }, now: now).map(\.start) == [now.addingTimeInterval(15)])
    }
    @Test func ignoreFreeCancelledDeclinedAndSameInvite() {
        let rows = [slot("invite", 10, 30, response: "needsAction", uid: "same"),
                    slot("work", 10, 30, uid: "same"), slot("home", 10, 30, response: "declined"),
                    slot("free", 10, 30, free: true), slot("gone", 10, 30, status: "cancelled")]
        #expect(CalendarOccupancy.conflicts(rows.compactMap { $0 }, now: now).isEmpty)
    }
}
