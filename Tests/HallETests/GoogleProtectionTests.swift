import Foundation
import Testing
@testable import HallE

@Suite struct GoogleProtectionTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func row(_ email: String, id: String, start: Double, response: String, organizer: String, recurring: Bool = false) throws -> GoogleProtection.Entry {
        var json: [String: Any] = [
            "id": id, "iCalUID": id, "etag": "original", "status": "confirmed",
            "created": AccountMeeting.timestamp(now.addingTimeInterval(-60)),
            "updated": AccountMeeting.timestamp(now.addingTimeInterval(-120)),
            "organizer": ["email": organizer, "self": organizer == email] as [String: Any],
            "attendees": [["email": email, "self": true, "responseStatus": response] as [String: Any]],
            "start": ["dateTime": AccountMeeting.timestamp(now.addingTimeInterval(start))],
            "end": ["dateTime": AccountMeeting.timestamp(now.addingTimeInterval(start + 3600))]
        ]
        if recurring { json["recurringEventId"] = "series" }
        let event = try JSONDecoder().decode(GEvent.self, from: JSONSerialization.data(withJSONObject: json))
        return try #require(GoogleProtection.Entry(event, email: email))
    }
    @Test func rejectNewExternalOnly() throws {
        let a = "work@example.test", b = "home@example.test"
        var config = GoogleProtection(mode: .decline, since: now.addingTimeInterval(-100), targets: [a,b])
        let original = try row(a, id: "a", start: 1200, response: "accepted", organizer: a)
        func invite(_ start: Double = 1300, _ organizer: String = "other@example.test", _ id: String = "b", _ recurring: Bool = false) throws -> GoogleProtection.Entry {
            try row(b, id: id, start: start, response: "needsAction", organizer: organizer, recurring: recurring)
        }
        func decline(_ entry: GoogleProtection.Entry) -> Bool {
            config.shouldDecline(entry, commitments: [original], now: now)
        }
        let newInvite = try invite()
        #expect(decline(newInvite))
        #expect(try !decline(invite(4800)))
        #expect(try !decline(invite(1300, a)))
        #expect(try !decline(invite(1300, "other@example.test", "a")))
        #expect(try !decline(invite(1300, "other@example.test", "b", true)))
        config.mode = .notify
        #expect(!decline(newInvite))
        config.mode = .decline
        config.since = now
        #expect(!decline(newInvite))
    }
    @Test func privateBlocksContainTimesOnly() throws {
        let a = "work@example.test", b = "home@example.test"
        let config = GoogleProtection(mode: .notify, since: now, targets: [a,b])
        let original = try row(a, id: "private-event", start: 1200, response: "accepted", organizer: a)
        #expect(config.blocks(for: a, commitments: [original], now: now).isEmpty)
        #expect(config.blocks(for: b, commitments: [original,original], now: now).count == 1)
        let body = config.block(original.slot, id: "1bba123")
        #expect(body["visibility"] as? String == "private")
        #expect(body["transparency"] as? String == "opaque")
        let text = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        #expect(!text.contains("private-event") && !text.contains("@") && !text.contains("attendees"))
    }
    @Test func cancellationReleasesOnlyTheUnneededPrivateCopy() throws {
        let a = "a@example.test", b = "b@example.test", c = "c@example.test"
        let config = GoogleProtection(mode: .decline, since: now, targets: [a,b,c])
        let original = try row(a, id: "original", start: 1200, response: "accepted", organizer: a)
        let same = try row(c, id: "other", start: 1200, response: "accepted", organizer: c)
        let moved = try row(a, id: "original", start: 4800, response: "accepted", organizer: a)
        var copy = config.block(original.slot, id: "1bba123")
        copy["etag"] = "v1"
        copy["organizer"] = ["self": true]
        let event = try JSONDecoder().decode(GEvent.self, from: JSONSerialization.data(withJSONObject: copy))
        func release(_ rows: [GoogleProtection.Entry], version: String = "v1") -> Bool {
            config.obsolete(event, ledger: [event.id: version], desired: config.blocks(for: b, commitments: rows, now: now))
        }
        #expect(!release([original, same]))
        #expect(!release([same]))
        #expect(release([]))
        #expect(release([moved]))
        #expect(!release([], version: "changed"))
        #expect(config.blocks(for: b, commitments: [moved], now: now) == [moved.slot])
        let cancelled = try JSONDecoder().decode(GEvent.self, from: Data(#"{"id":"original","status":"cancelled"}"#.utf8))
        #expect(GoogleProtection.Entry(cancelled, email: a) == nil)
    }
    @Test func overlapExtensionAndMixedCalendarDoNotDecline() throws {
        let a = "a@example.test", b = "b@example.test"
        var config = GoogleProtection(mode: .decline, since: now.addingTimeInterval(-100), targets: [a,b])
        let original = try row(a, id: "first", start: 1200, response: "accepted", organizer: a)
        let sameTime = try row(b, id: "second", start: 1200, response: "accepted", organizer: b)
        #expect(config.blocks(for: b, commitments: [original, sameTime], now: now).isEmpty)
        config.exchangeCalendarIDs = ["some-calendar"]
        let invite = try row(b, id: "new", start: 1300, response: "needsAction", organizer: "outside@example.test")
        #expect(!config.shouldDecline(invite, commitments: [original], now: now))
        let exchange = try row("eventkit:some-calendar", id: "exchange", start: 1200, response: "accepted", organizer: "eventkit:some-calendar")
        #expect(config.blocks(for: a, commitments: [exchange], now: now) == [exchange.slot])
        config.removing = true
        #expect(config.blocks(for: a, commitments: [exchange], now: now).isEmpty)
    }


    @Test func secondaryCalendarSurvivesRestartAndCannotDecline() throws {
        let a = "owner@example.test", b = "other@example.test"
        var config = GoogleProtection(mode: .decline, since: now.addingTimeInterval(-100), targets: [a,b])
        #expect(config.calendarID(a) == a)
        config.selectedGoogleIDs = [a:"secondary@group.calendar.google.com"]
        let restored = try JSONDecoder().decode(GoogleProtection.self, from: JSONEncoder().encode(config))
        #expect(restored.calendarID(a) == "secondary@group.calendar.google.com")
        #expect(restored.calendarID(b) == b)
        let original = try row(a, id: "a", start: 1200, response: "accepted", organizer: a)
        let invite = try row(b, id: "b", start: 1300, response: "needsAction", organizer: "external@example.test")
        #expect(!restored.shouldDecline(invite, commitments: [original], now: now))
    }
}
