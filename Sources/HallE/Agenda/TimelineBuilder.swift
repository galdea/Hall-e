import Foundation

/// Pure transform: unified events + "now" → the agenda sections the popover shows
/// for a given day (defaults to today). No I/O, fully unit-tested.
struct AgendaTimeline {
    var day: Date
    var allDay: [UnifiedEvent]
    var inProgress: [UnifiedEvent]     // start ≤ now < end (timed)
    var next: UnifiedEvent?            // soonest upcoming (timed, start > now)
    var hourGroups: [HourGroup]        // all timed events for the day, grouped by start hour
    var isEmpty: Bool { allDay.isEmpty && hourGroups.isEmpty }

    struct HourGroup: Identifiable {
        var hour: Date            // top of the hour, local
        var events: [UnifiedEvent]
        var id: TimeInterval { hour.timeIntervalSince1970 }
    }
}

struct TodayAgendaSections: Equatable {
    let upcoming: [UnifiedEvent]
    let past: [UnifiedEvent]
}

enum AgendaScope: String, CaseIterable, Identifiable {
    case week, month
    var id: String { rawValue }
    var label: String { self == .week ? "Week" : "Month" }
}

enum TimelineBuilder {
    /// True when `event` occupies any part of the local day `dayStart ..< dayEnd`.
    ///
    /// All-day events need the same interval-overlap test as timed ones: Google
    /// and EventKit describe a multi-day span with a single row and an exclusive
    /// end date, and nothing re-expands it into per-day rows. Matching only the
    /// start day hid every day of a vacation, offsite or conference but the first.
    static func covers(_ event: UnifiedEvent, dayStart: Date, dayEnd: Date,
                       calendar: Calendar = .current) -> Bool {
        if event.startTs < dayEnd && event.endTs > dayStart { return true }
        // A malformed all-day row with end == start overlaps nothing; it showed
        // on its start day before, so it keeps showing there.
        return event.isAllDay && calendar.isDate(event.startTs, inSameDayAs: dayStart)
    }

    /// Splits timed same-day events around their end time. An in-progress event
    /// stays in Upcoming because it still needs the live meeting controls.
    /// Both halves are ascending: "Earlier today" used to run backwards, so a
    /// day read 9:00, 11:00 above the fold and 8:00, 7:00 below it.
    ///
    /// No view calls this any more — the order on screen comes from
    /// `AgendaDayList.make` — and it is kept only because existing tests pin it.
    static func todaySections(_ events: [UnifiedEvent], now: Date = Date()) -> TodayAgendaSections {
        let timed = events.filter { !$0.isAllDay && $0.status != "cancelled" }.sorted { $0.startTs < $1.startTs }
        return TodayAgendaSections(upcoming: timed.filter { $0.endTs > now },
                                   past: timed.filter { $0.endTs <= now })
    }

    /// Build the agenda sections for a specific day (defaults to `now`'s day).
    /// `now` is used only for the in-progress / next highlighting.
    static func build(events: [UnifiedEvent], day: Date? = nil, now: Date = Date(),
                      calendar: Calendar = .current, includeCancelled: Bool = false) -> AgendaTimeline {
        var cal = calendar
        cal.timeZone = .current
        let refDay = day ?? now
        let dayStart = cal.startOfDay(for: refDay)
        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart)!

        let dayEvents = events.filter { e in
            guard includeCancelled || e.status != "cancelled" else { return false }
            return covers(e, dayStart: dayStart, dayEnd: dayEnd, calendar: cal)
        }

        let allDay = dayEvents.filter { $0.isAllDay }.sorted { $0.title < $1.title }
        let timed = dayEvents.filter { !$0.isAllDay }.sorted { $0.startTs < $1.startTs }

        let inProgress = timed.filter { $0.startTs <= now && now < $0.endTs }
        let next = timed.first { $0.startTs > now }

        var groups: [Date: [UnifiedEvent]] = [:]
        for e in timed {
            let hour = cal.date(from: cal.dateComponents([.year, .month, .day, .hour], from: e.startTs))!
            groups[hour, default: []].append(e)
        }
        let hourGroups = groups.keys.sorted().map { hour in
            AgendaTimeline.HourGroup(hour: hour, events: groups[hour]!.sorted { $0.startTs < $1.startTs })
        }

        return AgendaTimeline(day: dayStart, allDay: allDay, inProgress: inProgress,
                              next: next, hourGroups: hourGroups)
    }

    /// The calendar interval (week or month) that contains `anchor`.
    static func periodInterval(scope: AgendaScope, anchor: Date, calendar: Calendar = .current) -> DateInterval {
        var cal = calendar
        cal.timeZone = .current
        let component: Calendar.Component = scope == .week ? .weekOfYear : .month
        return cal.dateInterval(of: component, for: anchor)
            ?? DateInterval(start: cal.startOfDay(for: anchor), duration: 86_400)
    }

    struct DaySummary: Identifiable, Equatable {
        let day: Date
        let count: Int
        var id: TimeInterval { day.timeIntervalSince1970 }
    }

    /// One entry per day in `interval`, with its (non-cancelled) meeting count.
    static func daySummaries(in interval: DateInterval, events: [UnifiedEvent],
                             calendar: Calendar = .current) -> [DaySummary] {
        var cal = calendar
        cal.timeZone = .current
        var result: [DaySummary] = []
        var day = cal.startOfDay(for: interval.start)
        while day < interval.end {
            let dayEnd = cal.date(byAdding: .day, value: 1, to: day)!
            let count = events.filter { e in
                guard e.status != "cancelled" else { return false }
                return covers(e, dayStart: day, dayEnd: dayEnd, calendar: cal)
            }.count
            result.append(DaySummary(day: day, count: count))
            day = dayEnd
        }
        return result
    }
}
