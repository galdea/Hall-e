import EventKit
import Foundation

/// Exchange access uses the account already connected to macOS. It needs full
/// calendar access and runs only while Imba and the Mac are awake.
@MainActor
final class LocalExchangeProtection {
    static let shared = LocalExchangeProtection()
    private let store = EKEventStore()
    static let prefix = "Imba Context · "
    struct CalendarChoice: Identifiable, Hashable {
        let id: String
        let title: String
        let source: String
    }
    enum Problem: Error { case unavailable, invalidBlock }
    struct Entry {
        let calendarID: String
        let eventID: String
        let start: Date
        let end: Date
    }
    struct Snapshot {
        let entries: [Entry]
        let blocks: [String: [EKEvent]]
    }

    func choices(request: Bool) async throws -> [CalendarChoice] {
        if request {
            guard try await store.requestFullAccessToEvents() else { throw Problem.unavailable }
        }
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
        return store.calendars(for: .event)
            .filter { $0.source.sourceType == .exchange && $0.allowsContentModifications
                && $0.supportedEventAvailabilities.contains(.busy) }
            .map { CalendarChoice(id: $0.calendarIdentifier, title: $0.title, source: $0.source.title) }
            .sorted { ($0.source, $0.title) < ($1.source, $1.title) }
    }
    private func calendars(_ ids: [String]) throws -> [EKCalendar] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess, Set(ids).count == ids.count else {
            throw Problem.unavailable
        }
        return try ids.map { id in
            guard let c = store.calendar(withIdentifier: id), c.source.sourceType == .exchange,
                  c.allowsContentModifications, c.supportedEventAvailabilities.contains(.busy) else {
                throw Problem.unavailable
            }
            return c
        }
    }
    func snapshot(ids: [String], marker: String, start: Date, end: Date, trackedIDs: Set<String> = []) throws -> Snapshot {
        guard !ids.isEmpty else { return Snapshot(entries: [], blocks: [:]) }
        var entries = [Entry]()
        var blocks = [String: [EKEvent]]()
        for calendar in try calendars(ids) {
            let id = calendar.calendarIdentifier
            let events = store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: [calendar]))
            for event in events {
                if event.notes?.hasPrefix(Self.prefix) == true || trackedIDs.contains(event.eventIdentifier ?? "") {
                    if event.notes?.hasPrefix(Self.prefix + marker + ":") == true ||
                        trackedIDs.contains(event.eventIdentifier ?? "") {
                        blocks[id, default: []].append(event)
                    }
                    continue
                }
                guard event.status != .canceled, event.availability != .free, !event.isAllDay,
                      event.startDate < event.endDate else { continue }
                if let selfAttendee = event.attendees?.first(where: \.isCurrentUser),
                   [.declined, .pending, .unknown].contains(selfAttendee.participantStatus) { continue }
                entries.append(Entry(calendarID: id, eventID: event.eventIdentifier ?? UUID().uuidString,
                                     start: event.startDate, end: event.endDate))
            }
        }
        return Snapshot(entries: entries, blocks: blocks)
    }
    /// Fingerprint the app-owned event's stable contents. Exchange can update
    /// lastModifiedDate while delivering a save, so that timestamp is not an ETag.
    func fingerprint(_ event: EKEvent, calendar: String, marker: String) -> String? {
        guard safe(event, calendar: calendar, marker: marker), event.startDate < event.endDate else { return nil }
        return "\(event.startDate.timeIntervalSinceReferenceDate.bitPattern):\(event.endDate.timeIntervalSinceReferenceDate.bitPattern)"
    }
    func safe(_ event: EKEvent, calendar: String, marker: String) -> Bool {
        event.calendar.calendarIdentifier == calendar &&
        event.notes?.hasPrefix(Self.prefix + marker + ":") == true &&
        event.title == "Ocupado" && event.availability == .busy &&
        !event.isAllDay && !event.hasAttendees && !event.hasRecurrenceRules &&
        event.location == nil && event.url == nil && (event.alarms?.isEmpty != false) &&
        event.status != .canceled
    }
    func create(calendar id: String, marker: String, start: Date, end: Date) throws -> EKEvent {
        let calendar = try calendars([id])[0]
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = "Ocupado"
        event.startDate = start
        event.endDate = end
        event.availability = .busy
        event.notes = Self.prefix + marker + ":" + UUID().uuidString.lowercased()
        event.alarms = []
        try store.save(event, span: .thisEvent, commit: true)
        guard safe(event, calendar: id, marker: marker) else { throw Problem.unavailable }
        return event
    }
    /// EventKit has no conditional delete. Recheck contents immediately before
    /// removal, including the exact unguessable marker and both endpoints.
    func remove(_ event: EKEvent, calendar: String, marker: String, expected: String) throws {
        guard let current = store.event(withIdentifier: event.eventIdentifier),
              current.notes == event.notes,
              fingerprint(current, calendar: calendar, marker: marker) == expected else {
            throw Problem.unavailable
        }
        try store.remove(current, span: .thisEvent, commit: true)
    }
}
