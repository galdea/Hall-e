import Foundation

// Pure rules behind the calendar surfaces (popover Day / Week / Month and the
// Workspace's Today column). No SwiftUI, no singletons: every function takes
// its `calendar`, `locale` and `now`, so the rules are tested without the app.

// MARK: - Locale

enum AppLocale {
    /// The language chosen in Settings on top of the Mac's own region.
    ///
    /// `Locale(identifier: "es")` has no region, so it dropped the Mac's 12/24 h
    /// choice (and every other regional habit) the moment a language was picked
    /// by hand. Only the language code is replaced here; the region, calendar
    /// and first weekday stay the system's. The clock is always 24 h (owner
    /// decision, 2026-12-11).
    static func composed(base: Locale, languageCode: String) -> Locale {
        var components = Locale.Components(locale: base)
        components.languageComponents.languageCode = Locale.LanguageCode(languageCode)
        components.languageComponents.script = nil
        if components.languageComponents.region == nil {
            components.languageComponents.region = base.region
        }
        components.hourCycle = .zeroToTwentyThree
        return Locale(components: components)
    }

    /// The Mac's own locale with the 24-hour clock. Owner decision
    /// (2026-12-11): Imba-Context shows 24 h times in every language, whatever the
    /// Mac's region prefers.
    static func twentyFourHour(_ base: Locale) -> Locale {
        var components = Locale.Components(locale: base)
        components.hourCycle = .zeroToTwentyThree
        return Locale(components: components)
    }
}

// MARK: - Formatting

/// Every date string the calendar surfaces build by hand. `Text(date, format:)`
/// under a hosted root already follows the app language; a `String` built with
/// `Date.formatted()` does not, which is how "December 2026" and "M T W T F S S"
/// ended up inside the Spanish UI.
enum CalendarFormat {
    static func time(_ date: Date, locale: Locale) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
    }

    /// "4:49 – 5:29 a. m."
    static func timeRange(_ start: Date, _ end: Date, locale: Locale) -> String {
        guard start < end else { return time(start, locale: locale) }
        return (start..<end).formatted(Date.IntervalFormatStyle(date: .omitted, time: .shortened, locale: locale))
    }

    /// "11 dic 2026, 4:49 a. m."
    static func dateTime(_ date: Date, locale: Locale) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
    }

    /// "11 dic 2026, 4:49 – 5:29 a. m."
    static func dateTimeRange(_ start: Date, _ end: Date, locale: Locale) -> String {
        guard start < end else { return dateTime(start, locale: locale) }
        return (start..<end).formatted(Date.IntervalFormatStyle(date: .abbreviated, time: .shortened, locale: locale))
    }

    /// "viernes, 11 de diciembre"
    static func longDay(_ day: Date, locale: Locale) -> String {
        day.formatted(Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide).locale(locale))
    }

    /// "diciembre de 2026"
    static func monthTitle(_ anchor: Date, locale: Locale) -> String {
        sentenceCased(anchor.formatted(Date.FormatStyle.dateTime.month(.wide).year().locale(locale)), locale: locale)
    }

    /// "11 – 17 dic" for the seven days starting at `start`.
    static func weekTitle(start: Date, calendar: Calendar, locale: Locale) -> String {
        let first = calendar.startOfDay(for: start)
        guard let last = calendar.date(byAdding: .day, value: 6, to: first) else { return longDay(first, locale: locale) }
        return (first..<last).formatted(Date.IntervalFormatStyle.interval.day().month(.abbreviated).locale(locale))
    }

    enum RelativeDay: Equatable { case yesterday, today, tomorrow }

    /// Compared by calendar day, never by counting days between two midnights:
    /// on the day Chile's clocks go forward the day starts at 01:00, tomorrow
    /// is 23 hours away, and a day count calls it "today".
    static func relativeDay(_ day: Date, now: Date, calendar: Calendar) -> RelativeDay? {
        if calendar.isDate(day, inSameDayAs: now) { return .today }
        // Noon is never skipped or repeated by a clock change, so ±1 day from it
        // always lands inside the neighbouring calendar day.
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: now) ?? now
        if let next = calendar.date(byAdding: .day, value: 1, to: noon),
           calendar.isDate(day, inSameDayAs: next) { return .tomorrow }
        if let previous = calendar.date(byAdding: .day, value: -1, to: noon),
           calendar.isDate(day, inSameDayAs: previous) { return .yesterday }
        return nil
    }

    static func relativeDayName(_ relative: RelativeDay) -> String {
        switch relative {
        case .yesterday: CalendarCopy.yesterday
        case .today: CalendarCopy.today
        case .tomorrow: CalendarCopy.tomorrow
        }
    }

    /// The Day tab's title: "Hoy", "Mañana", "Ayer", otherwise the long date.
    static func dayTitle(_ day: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        if let relative = relativeDay(day, now: now, calendar: calendar) { return relativeDayName(relative) }
        return sentenceCased(longDay(day, locale: locale), locale: locale)
    }

    /// The line that names the selected day under a month grid:
    /// "Hoy · viernes, 11 de diciembre", or just the date on any other day.
    static func selectedDayLine(_ day: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let date = longDay(day, locale: locale)
        if let relative = relativeDay(day, now: now, calendar: calendar) {
            return relativeDayName(relative) + " · " + date
        }
        return sentenceCased(date, locale: locale)
    }

    /// A Week day header: "Hoy · viernes 11", "Mañana · sábado 12", then
    /// "Domingo 13 dic".
    static func weekDayHeader(_ day: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        if let relative = relativeDay(day, now: now, calendar: calendar), relative != .yesterday {
            let short = day.formatted(Date.FormatStyle.dateTime.weekday(.wide).day().locale(locale))
            return relativeDayName(relative) + " · " + short
        }
        return sentenceCased(
            day.formatted(Date.FormatStyle.dateTime.weekday(.wide).day().month(.abbreviated).locale(locale)),
            locale: locale)
    }

    /// When the next meeting is, for the one-line mention in the popover:
    /// the time today, "mañana 9:00" tomorrow, otherwise "lun 14 dic, 9:00".
    static func nextMeetingWhen(_ start: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let clock = time(start, locale: locale)
        switch relativeDay(start, now: now, calendar: calendar) {
        case .today: return clock
        case .tomorrow: return CalendarCopy.tomorrow.lowercased(with: locale) + " " + clock
        default:
            return start.formatted(Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated)
                .locale(locale)) + ", " + clock
        }
    }

    /// Seven very short weekday symbols in the order the grid draws them.
    ///
    /// The *order* comes from `calendar.firstWeekday` (the Mac's setting); the
    /// *letters* come from a copy of the calendar carrying the app language.
    /// The copy is never asked for its first weekday: assigning a locale to a
    /// calendar moves it.
    static func weekdaySymbols(calendar: Calendar, locale: Locale) -> [String] {
        var localized = calendar
        localized.locale = locale
        let symbols = localized.veryShortStandaloneWeekdaySymbols
        guard symbols.count == 7 else { return symbols }
        let start = calendar.firstWeekday - 1
        return (0..<7).map { symbols[($0 + start) % 7].uppercased(with: locale) }
    }

    /// Month and weekday names are lower-case in Spanish; a title that starts
    /// with one still starts with a capital.
    static func sentenceCased(_ text: String, locale: Locale) -> String {
        guard let first = text.first else { return text }
        return String(first).uppercased(with: locale) + text.dropFirst()
    }
}

enum CalendarCopy {
    static var today: String { PublicUICopy.text("Today", "Hoy") }
    static var tomorrow: String { PublicUICopy.text("Tomorrow", "Mañana") }
    static var yesterday: String { PublicUICopy.text("Yesterday", "Ayer") }
    static var cancelled: String { PublicUICopy.text("Cancelled", "Cancelada") }
    static var noMeetings: String { PublicUICopy.text("No meetings", "Sin reuniones") }
    static var earlier: String { PublicUICopy.text("Earlier today", "Más temprano") }
    /// Ends in "…": it opens the event editor, it does not create anything yet.
    static var newGoogleEvent: String { PublicUICopy.text("New Google event…", "Nuevo evento de Google…") }
    static var previous: String { PublicUICopy.text("Previous", "Anterior") }
    static var next: String { PublicUICopy.text("Next", "Siguiente") }
    static var tentative: String { PublicUICopy.text("Tentative", "Provisional") }
    static var declined: String { PublicUICopy.text("Declined", "Rechazada") }
    static var recorded: String { PublicUICopy.text("Recorded", "Grabada") }

    /// "1 reunión" / "3 reuniones". Zero has no string on purpose: a day with
    /// nothing on it gets no tooltip at all.
    static func meetingCount(_ count: Int) -> String {
        count == 1
            ? PublicUICopy.text("1 meeting", "1 reunión")
            : PublicUICopy.text("\(count) meetings", "\(count) reuniones")
    }
}

// MARK: - Month grid

enum MonthGridRules {
    static func monthStart(_ anchor: Date, calendar: Calendar) -> Date {
        calendar.dateInterval(of: .month, for: anchor)?.start ?? calendar.startOfDay(for: anchor)
    }

    /// Cells before the 1st, given the calendar's first weekday.
    static func leadingOffset(_ anchor: Date, calendar: Calendar) -> Int {
        let weekday = calendar.component(.weekday, from: monthStart(anchor, calendar: calendar))
        return (weekday - calendar.firstWeekday + 7) % 7
    }

    /// Only the weeks the month touches: 4, 5 or 6. The grid used to draw 42
    /// cells every month, so most months ended in a row of next month's days
    /// that pushed the day's meetings out of the popover.
    static func rowCount(_ anchor: Date, calendar: Calendar) -> Int {
        let days = calendar.range(of: .day, in: .month, for: anchor)?.count ?? 30
        return Int((Double(leadingOffset(anchor, calendar: calendar) + days) / 7).rounded(.up))
    }

    static func gridDays(_ anchor: Date, calendar: Calendar) -> [Date] {
        let start = monthStart(anchor, calendar: calendar)
        let offset = leadingOffset(anchor, calendar: calendar)
        guard let gridStart = calendar.date(byAdding: .day, value: -offset, to: start) else { return [] }
        return (0..<(rowCount(anchor, calendar: calendar) * 7)).compactMap {
            calendar.date(byAdding: .day, value: $0, to: gridStart)
        }
    }

    /// 0, 1, 2 or 3 dots: a rough density, not a count. Three means "three or more".
    static func dotCount(_ meetings: Int) -> Int { min(3, max(0, meetings)) }

    /// Meetings per day for the whole grid, in one call per render (still
    /// days × meetings work, as before — not one pass).
    static func counts(days: [Date], events: [UnifiedEvent], accountMeetings: [AccountMeeting],
                       calendar: Calendar) -> [Date: Int] {
        // Declined meetings stay in the day's list (with the word) but are not
        // a reason to open the day, so they draw no dot.
        let live = events.filter { $0.status != "cancelled" && $0.effectiveResponse != "declined" }
        var result: [Date: Int] = [:]
        for day in days {
            let dayStart = calendar.startOfDay(for: day)
            guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { continue }
            let count = live.filter { TimelineBuilder.covers($0, dayStart: dayStart, dayEnd: dayEnd, calendar: calendar) }.count
                + accountMeetings.filter { $0.occurs(on: day, calendar: calendar) }.count
            if count > 0 { result[dayStart] = count }
        }
        return result
    }

    /// What VoiceOver reads for a cell: the date, how much is on it, and
    /// "today". Selection is not a word here: the cell carries the
    /// `.isSelected` trait, which VoiceOver announces itself.
    static func accessibilityLabel(day: Date, count: Int, isToday: Bool, locale: Locale) -> String {
        var parts = [day.formatted(Date.FormatStyle(date: .complete, time: .omitted).locale(locale))]
        if count > 0 { parts.append(CalendarCopy.meetingCount(count)) }
        if isToday { parts.append(CalendarCopy.today) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - One day's list

/// A row in a day's list: a calendar meeting or an account meeting, in one
/// chronological order.
enum AgendaItem: Identifiable {
    case event(UnifiedEvent)
    case account(AccountMeeting)

    var id: String {
        switch self {
        case .event(let event): "event|" + event.dedupKey
        case .account(let meeting): "account|" + meeting.id
        }
    }

    var start: Date {
        switch self {
        case .event(let event): event.startTs
        case .account(let meeting): AccountMeeting.date(meeting.startAt) ?? .distantPast
        }
    }

    var end: Date {
        switch self {
        case .event(let event): event.endTs
        case .account(let meeting): AccountMeeting.date(meeting.endAt) ?? start
        }
    }

    var title: String {
        switch self {
        case .event(let event): event.title
        case .account(let meeting): meeting.title
        }
    }
}

struct AgendaDayList {
    var allDay: [UnifiedEvent]
    /// Today: what is running or still to come. Any other day: the whole day.
    var upcoming: [AgendaItem]
    /// Today only: what already ended, in the order it happened.
    var past: [AgendaItem]

    var isEmpty: Bool { allDay.isEmpty && upcoming.isEmpty && past.isEmpty }

    /// `timeline` is `TimelineBuilder.build` for the day; `accountMeetings` are
    /// the ones that occur on it.
    static func make(timeline: AgendaTimeline, accountMeetings: [AccountMeeting],
                     isToday: Bool, now: Date) -> AgendaDayList {
        var items: [AgendaItem] = timeline.hourGroups.flatMap(\.events).map { AgendaItem.event($0) }
        items += accountMeetings.map { AgendaItem.account($0) }
        items.sort { (a: AgendaItem, b: AgendaItem) -> Bool in
            if a.start != b.start { return a.start < b.start }
            return a.title == b.title ? a.id < b.id : a.title < b.title
        }
        guard isToday else { return AgendaDayList(allDay: timeline.allDay, upcoming: items, past: []) }
        return AgendaDayList(allDay: timeline.allDay,
                             upcoming: items.filter { $0.end > now },
                             past: items.filter { $0.end <= now })
    }
}

// MARK: - Popover focus

/// What the block at the top of the popover offers. Exactly one prominent
/// control per state; the meeting it talks about is always
/// `WorkspaceNavigation.nextMeeting`.
enum PopoverFocusState: Equatable {
    /// A — nothing is running or about to: start an ad-hoc recording.
    case idle
    /// B — a meeting is running or starts within `nearWindow`: record *it*.
    case meetingReady
    /// C — that meeting is the one being recorded.
    case recordingFocus
    /// D — something else is being recorded while a meeting is running or near.
    case recordingOther
    /// E — recording, with no meeting running or near.
    case recordingOnly

    /// The same threshold an agenda row uses to show its inline actions.
    static let nearWindow: TimeInterval = 30 * 60

    /// `focus` is expected to be `WorkspaceNavigation.nextMeeting` — timed, not
    /// over, not cancelled, not declined.
    static func isNear(_ focus: UnifiedEvent, now: Date) -> Bool {
        focus.endTs > now && focus.startTs.timeIntervalSince(now) < nearWindow
    }

    /// Signed out is not a state of the block: `PopoverRootView` draws its
    /// sign-in view instead of the block altogether.
    static func resolve(focus: UnifiedEvent?, now: Date,
                        isRecording: Bool, recordingKey: String?) -> PopoverFocusState {
        let near = focus.map { isNear($0, now: now) } ?? false
        guard isRecording else { return near ? .meetingReady : .idle }
        guard near, let focus else { return .recordingOnly }
        return recordingKey == focus.dedupKey ? .recordingFocus : .recordingOther
    }

    /// The block carries the focus meeting's Join and Record/Stop in B–D, so
    /// its row in the list below draws neither. In A the row keeps its Join:
    /// the block offers none.
    var showsFocusMeetingActions: Bool {
        switch self {
        case .meetingReady, .recordingFocus, .recordingOther: true
        case .idle, .recordingOnly: false
        }
    }

    var isRecording: Bool {
        switch self {
        case .recordingFocus, .recordingOther, .recordingOnly: true
        case .idle, .meetingReady: false
        }
    }
}

// MARK: - Range sync

/// When a period on screen may be synced again. A period that was never
/// synced always may; one that was waits `minimumAge`. The popover used to
/// forget everything at each opening (so Week or Month re-synced every time it
/// was opened) after first remembering forever (so a period never refreshed).
struct RangeSyncThrottle {
    static let minimumAge: TimeInterval = 5 * 60
    private var lastSync: [String: Date] = [:]

    /// Records the sync when it answers `true`.
    mutating func shouldSync(_ key: String, now: Date, minimumAge: TimeInterval = RangeSyncThrottle.minimumAge) -> Bool {
        if let last = lastSync[key], now.timeIntervalSince(last) < minimumAge, now >= last { return false }
        lastSync[key] = now
        return true
    }
}
