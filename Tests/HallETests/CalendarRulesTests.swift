import Testing
import Foundation
@testable import HallE

/// The pure rules behind the popover and the calendar (mac-ux slice 2): which
/// meeting the popover is about, how many rows and dots a month draws, and the
/// date strings that used to come out in the Mac's language instead of the
/// app's.
@Suite("Calendar rules")
struct CalendarRulesTests {
    private func calendar(firstWeekday: Int) -> Calendar {
        // The system zone, like the code under test: `CalendarFormat` and
        // `TimelineBuilder` format and split days in `TimeZone.current`, so a
        // fixed zone here would shift hours and days on a Mac far from it.
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        c.firstWeekday = firstWeekday
        return c
    }
    private var monday: Calendar { calendar(firstWeekday: 2) }
    private var sunday: Calendar { calendar(firstWeekday: 1) }
    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0) -> Date {
        monday.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }
    /// ICU separates with narrow and thin no-break spaces; the tests are about
    /// the words, so every kind of space reads as a plain one.
    private func plain(_ text: String) -> String {
        String(text.map { $0.isWhitespace ? " " : $0 })
    }
    private func event(_ key: String, start: Date, minutes: Int = 30, allDay: Bool = false,
                       status: String = "confirmed", response: String? = "accepted") -> UnifiedEvent {
        UnifiedEvent(dedupKey: key, title: key, startTs: start,
                     endTs: start.addingTimeInterval(TimeInterval(minutes * 60)), isAllDay: allDay,
                     status: status, effectiveResponse: response, winnerAccountEmail: "me@example.test",
                     projectId: nil, sourcesJSON: "[]")
    }

    private let es = Locale(identifier: "es_CL")
    private let en = Locale(identifier: "en_US")

    // MARK: - Locale

    /// The language comes from Settings and the region from the Mac. With
    /// `Locale(identifier: "es")` the region was dropped, and with it the Mac's
    /// 12/24 h habit.
    @Test func theComposedLocaleKeepsTheRegion() {
        let english = AppLocale.composed(base: Locale(identifier: "es_CL"), languageCode: "en")
        #expect(english.language.languageCode?.identifier == "en")
        #expect(english.region?.identifier == "CL")

        let spanish = AppLocale.composed(base: Locale(identifier: "en_CL"), languageCode: "es")
        #expect(spanish.language.languageCode?.identifier == "es")
        #expect(spanish.region?.identifier == "CL")

        let american = AppLocale.composed(base: Locale(identifier: "en_US"), languageCode: "es")
        #expect(american.region?.identifier == "US")
    }

    /// Rewritten on purpose. This used to pin "formats a time exactly as
    /// `es_CL` does" (4:49 p.m.). Owner decision, 2026-12-11: Imba-Context shows
    /// 24 h times in every language, whatever the Mac's region prefers.
    @Test func timesAreAlwaysTwentyFourHour() {
        let afternoon = date(2026, 12, 11, 16, 49)
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.timeZone = monday.timeZone
        let spanish = AppLocale.composed(base: Locale(identifier: "en_CL"), languageCode: "es")
        let english = AppLocale.composed(base: Locale(identifier: "en_US"), languageCode: "en")
        let system = AppLocale.twentyFourHour(Locale(identifier: "en_US"))
        for locale in [spanish, english, system] {
            #expect(afternoon.formatted(style.locale(locale)) == "16:49")
        }
        // The region survives: only the clock changes.
        #expect(system.region?.identifier == "US")
    }

    // MARK: - Titles

    @Test func monthAndWeekTitlesFollowTheGivenLocale() {
        let day = date(2026, 12, 11)
        #expect(plain(CalendarFormat.monthTitle(day, locale: es)) == "Diciembre de 2026")
        #expect(plain(CalendarFormat.monthTitle(day, locale: en)) == "December 2026")

        let spanishWeek = plain(CalendarFormat.weekTitle(start: day, calendar: .current, locale: es))
        #expect(spanishWeek.contains("dic") && spanishWeek.contains("11") && spanishWeek.contains("17"))
        #expect(!spanishWeek.contains("Dec"))
        let englishWeek = plain(CalendarFormat.weekTitle(start: day, calendar: .current, locale: en))
        #expect(englishWeek.contains("Dec") && englishWeek.contains("11") && englishWeek.contains("17"))
    }

    /// A week that crosses a month names both months.
    @Test func aWeekAcrossTwoMonthsNamesBoth() {
        let title = plain(CalendarFormat.weekTitle(start: date(2026, 12, 28), calendar: .current, locale: es))
        #expect(title.contains("dic") && title.contains("ene"))
    }

    @Test func theDayTitleNamesTodayTomorrowAndYesterday() {
        let now = date(2026, 12, 11, 9)
        func title(_ day: Date, _ language: String) -> String {
            rendered(language) {
                CalendarFormat.dayTitle(day, now: now, calendar: monday, locale: language == "es" ? es : en)
            }
        }
        #expect(title(date(2026, 12, 11, 23), "es") == "Hoy")
        #expect(title(date(2026, 12, 12, 0), "es") == "Mañana")
        #expect(title(date(2026, 12, 10), "es") == "Ayer")
        #expect(title(date(2026, 12, 11), "en") == "Today")
        #expect(title(date(2026, 12, 12), "en") == "Tomorrow")
        #expect(title(date(2026, 12, 10), "en") == "Yesterday")
        // Any other day is the long date, starting with a capital.
        #expect(plain(title(date(2026, 12, 14), "es")) == "Lunes, 14 de diciembre")
        #expect(plain(title(date(2026, 12, 14), "en")) == "Monday, December 14")
    }

    @Test func weekDayHeadersSayTodayAndTomorrow() {
        let now = date(2026, 12, 11, 9)
        func header(_ day: Date) -> String {
            rendered("es") { plain(CalendarFormat.weekDayHeader(day, now: now, calendar: monday, locale: es)) }
        }
        #expect(header(date(2026, 12, 11)) == "Hoy · viernes 11")
        #expect(header(date(2026, 12, 12)) == "Mañana · sábado 12")
        let later = header(date(2026, 12, 13))
        #expect(later.hasPrefix("Domingo") && later.contains("13") && later.contains("dic"))
        // Yesterday is not called out in a week list: it is just a date.
        #expect(header(date(2026, 12, 10)).hasPrefix("Jueves"))
    }

    @Test func theSelectedDayLineNamesTodayOnceAndOtherDaysByDate() {
        let now = date(2026, 12, 11, 9)
        let today = rendered("es") {
            plain(CalendarFormat.selectedDayLine(date(2026, 12, 11), now: now, calendar: monday, locale: es))
        }
        #expect(today == "Hoy · viernes, 11 de diciembre")
        let other = rendered("es") {
            plain(CalendarFormat.selectedDayLine(date(2026, 12, 20), now: now, calendar: monday, locale: es))
        }
        #expect(other == "Domingo, 20 de diciembre")
    }

    @Test func theNextMeetingMentionSaysWhichDay() {
        let now = date(2026, 12, 11, 9)
        func when(_ start: Date, _ language: String) -> String {
            rendered(language) {
                plain(CalendarFormat.nextMeetingWhen(start, now: now, calendar: monday,
                                                     locale: language == "es" ? es : en))
            }
        }
        let clock = plain(CalendarFormat.time(date(2026, 12, 11, 15), locale: es))
        #expect(when(date(2026, 12, 11, 15), "es") == clock)
        #expect(when(date(2026, 12, 12, 15), "es").hasPrefix("mañana "))
        #expect(when(date(2026, 12, 12, 15), "en").hasPrefix("tomorrow "))
        let later = when(date(2026, 12, 14, 15), "es")
        #expect(later.contains("14") && later.contains("dic") && !later.contains("mañana"))
    }

    /// A range never repeats the date, and never falls back to the Mac's language.
    @Test func rangesAreFormattedInTheGivenLocale() {
        let start = date(2026, 12, 11, 16, 49), end = date(2026, 12, 11, 17, 29)
        let spanish = plain(CalendarFormat.dateTimeRange(start, end, locale: es))
        #expect(spanish.contains("dic") && !spanish.contains("Dec"))
        #expect(spanish.components(separatedBy: "dic").count == 2, "the date is written once: \(spanish)")
        let english = plain(CalendarFormat.dateTimeRange(start, end, locale: en))
        #expect(english.contains("Dec") && english.contains("PM"))
        // A malformed event (end before start) still prints its start.
        #expect(!CalendarFormat.timeRange(end, start, locale: es).isEmpty)
    }

    // MARK: - Weekday letters

    /// Letters from the app language, order from the Mac's calendar — and the
    /// Mac's calendar is not disturbed by asking.
    @Test func weekdayLettersFollowTheLanguageAndTheMacsFirstWeekday() {
        // Chilean Spanish writes Wednesday as "M" (Spain's "X" is `es_ES`): the
        // letters are the region's own, which is the point of keeping it.
        #expect(CalendarFormat.weekdaySymbols(calendar: monday, locale: es) == ["L", "M", "M", "J", "V", "S", "D"])
        #expect(CalendarFormat.weekdaySymbols(calendar: monday, locale: en) == ["M", "T", "W", "T", "F", "S", "S"])
        #expect(CalendarFormat.weekdaySymbols(calendar: sunday, locale: es) == ["D", "L", "M", "M", "J", "V", "S"])
        // An American locale would start the week on Sunday; the order still
        // comes from the calendar that was passed in.
        #expect(CalendarFormat.weekdaySymbols(calendar: monday, locale: en).first == "M")
        #expect(monday.firstWeekday == 2)
    }

    // MARK: - Month grid

    @Test func theGridDrawsOnlyTheWeeksTheMonthTouches() {
        // December 2026 starts on a Tuesday: Monday-first, 1 + 31 cells → 5 rows.
        #expect(MonthGridRules.leadingOffset(date(2026, 12, 11), calendar: monday) == 1)
        #expect(MonthGridRules.rowCount(date(2026, 12, 11), calendar: monday) == 5)
        // February 2026 starts on a Sunday and has 28 days: Sunday-first, 4 rows.
        #expect(MonthGridRules.rowCount(date(2026, 2, 10), calendar: sunday) == 4)
        #expect(MonthGridRules.rowCount(date(2026, 2, 10), calendar: monday) == 5)
        // August 2026 starts on a Saturday: Monday-first, 5 + 31 → 6 rows.
        #expect(MonthGridRules.rowCount(date(2026, 8, 4), calendar: monday) == 6)
    }

    @Test func gridDaysStartOnTheFirstWeekdayAndCoverTheMonth() {
        let days = MonthGridRules.gridDays(date(2026, 12, 11), calendar: monday)
        #expect(days.count == 35)
        #expect(days.first == date(2026, 11, 30, 0))
        #expect(days.last == date(2027, 1, 3, 0))
        #expect(days.contains(date(2026, 12, 1, 0)) && days.contains(date(2026, 12, 31, 0)))
    }

    @Test func dotsAreADensityNotACount() {
        #expect([-1, 0, 1, 2, 3, 4, 12].map(MonthGridRules.dotCount) == [0, 0, 1, 2, 3, 3, 3])
    }

    @Test func countsIgnoreCancelledAndIncludeAccountMeetings() {
        let day = date(2026, 12, 15, 0)
        let events = [
            event("a", start: date(2026, 12, 15, 9)),
            event("b", start: date(2026, 12, 15, 11)),
            event("gone", start: date(2026, 12, 15, 13), status: "cancelled"),
            event("other", start: date(2026, 12, 16, 9)),
        ]
        let own = [AccountMeeting.draft(title: "Own", start: date(2026, 12, 15, 17), end: date(2026, 12, 15, 18))]
        let counts = MonthGridRules.counts(days: MonthGridRules.gridDays(day, calendar: monday),
                                           events: events, accountMeetings: own, calendar: monday)
        #expect(counts[day] == 3)
        #expect(counts[date(2026, 12, 16, 0)] == 1)
        #expect(counts[date(2026, 12, 17, 0)] == nil)
    }

    /// The cell says in words what it otherwise shows only with colour.
    @Test func aMonthCellReadsItsDateCountAndState() {
        let label = rendered("es") {
            plain(MonthGridRules.accessibilityLabel(day: date(2026, 12, 11), count: 3, isToday: true, locale: es))
        }
        #expect(label.contains("11 de diciembre de 2026"))
        // "Selected" is the cell's `.isSelected` trait, not a word in the label.
        #expect(label.hasSuffix("3 reuniones, Hoy"))
        let empty = rendered("en") {
            MonthGridRules.accessibilityLabel(day: date(2026, 12, 12), count: 0, isToday: false, locale: en)
        }
        #expect(!empty.contains("meeting") && !empty.contains("Today"))
    }

    // MARK: - One day's list

    @Test func accountMeetingsMergeIntoTheDayByStartTime() {
        let now = date(2026, 12, 11, 12)
        let events = [event("early", start: date(2026, 12, 11, 8)), event("late", start: date(2026, 12, 11, 16)),
                      event("day", start: date(2026, 12, 11, 0), minutes: 24 * 60, allDay: true)]
        let own = [AccountMeeting.draft(title: "own", start: date(2026, 12, 11, 14), end: date(2026, 12, 11, 15)),
                   AccountMeeting.draft(title: "own-early", start: date(2026, 12, 11, 9), end: date(2026, 12, 11, 10))]
        let timeline = TimelineBuilder.build(events: events, day: now, now: now, calendar: monday)

        let today = AgendaDayList.make(timeline: timeline, accountMeetings: own, isToday: true, now: now)
        #expect(today.allDay.map(\.title) == ["day"])
        #expect(today.upcoming.map(\.title) == ["own", "late"])
        // What is over, in the order it happened — not newest first.
        #expect(today.past.map(\.title) == ["early", "own-early"])

        let anotherDay = AgendaDayList.make(timeline: timeline, accountMeetings: own, isToday: false, now: now)
        #expect(anotherDay.upcoming.map(\.title) == ["early", "own-early", "own", "late"])
        #expect(anotherDay.past.isEmpty)
        #expect(!anotherDay.isEmpty)
    }

    // MARK: - Popover focus

    /// The five rows of the focus table, A–E. Signed out is not one of them:
    /// the popover draws its sign-in view instead of the block.
    @Test func theFocusBlockHasOneStatePerSituation() {
        let now = date(2026, 12, 11, 10)
        let running = event("running", start: date(2026, 12, 11, 9, 50))
        let soon = event("soon", start: date(2026, 12, 11, 10, 12))
        let later = event("later", start: date(2026, 12, 11, 15))
        func state(_ focus: UnifiedEvent?, recording: String?? = nil) -> PopoverFocusState {
            PopoverFocusState.resolve(focus: focus, now: now,
                                      isRecording: recording != nil, recordingKey: recording ?? nil)
        }
        // A — nothing, or nothing near.
        #expect(state(nil) == .idle)
        #expect(state(later) == .idle)
        // B — running, or starting within half an hour.
        #expect(state(running) == .meetingReady)
        #expect(state(soon) == .meetingReady)
        // C — recording that very meeting.
        #expect(state(running, recording: "running") == .recordingFocus)
        // D — recording something else (another meeting, or an ad-hoc one with no key).
        #expect(state(running, recording: "elsewhere") == .recordingOther)
        #expect(state(soon, recording: .some(nil)) == .recordingOther)
        // E — recording with nothing near.
        #expect(state(later, recording: .some(nil)) == .recordingOnly)
        #expect(state(nil, recording: "x") == .recordingOnly)
    }

    @Test func nearMeansRunningOrWithinHalfAnHour() {
        let now = date(2026, 12, 11, 10)
        #expect(PopoverFocusState.isNear(event("in29", start: now.addingTimeInterval(29 * 60)), now: now))
        #expect(!PopoverFocusState.isNear(event("in30", start: now.addingTimeInterval(30 * 60)), now: now))
        #expect(PopoverFocusState.isNear(event("running", start: now.addingTimeInterval(-3_000), minutes: 60), now: now))
        #expect(!PopoverFocusState.isNear(event("over", start: now.addingTimeInterval(-3_600), minutes: 30), now: now))
    }

    /// The row under the block draws no second Join / Record in B–D, and keeps
    /// its Join in A, where the block offers none.
    @Test func theFocusRowIsOnlySilencedWhenTheBlockCarriesItsActions() {
        let carried: [PopoverFocusState] = [.meetingReady, .recordingFocus, .recordingOther]
        for state in carried { #expect(state.showsFocusMeetingActions) }
        for state in [PopoverFocusState.idle, .recordingOnly] {
            #expect(!state.showsFocusMeetingActions)
        }
        let recording: [PopoverFocusState] = [.recordingFocus, .recordingOther, .recordingOnly]
        let idle: [PopoverFocusState] = [.idle, .meetingReady]
        #expect(recording.map(\.isRecording) == [true, true, true])
        #expect(idle.map(\.isRecording) == [false, false])
    }

    /// The meeting the popover is about is `nextMeeting`: running or next,
    /// never declined, cancelled, all-day or over.
    @MainActor @Test func theFocusMeetingIsTheStatusMenusNextMeeting() {
        let now = date(2026, 12, 11, 10)
        let events = [
            event("over", start: date(2026, 12, 11, 8)),
            event("declined", start: date(2026, 12, 11, 9, 55), response: "declined"),
            event("cancelled", start: date(2026, 12, 11, 9, 58), status: "cancelled"),
            event("allday", start: date(2026, 12, 11, 0), minutes: 24 * 60, allDay: true),
            event("next", start: date(2026, 12, 11, 10, 20)),
            event("after", start: date(2026, 12, 11, 12)),
        ]
        #expect(WorkspaceNavigation.nextMeeting(in: events, now: now)?.dedupKey == "next")
    }

    /// A long block does not hold the focus (and its "Record meeting") while a
    /// shorter meeting inside it is running or about to start.
    @MainActor @Test func aLongBlockDoesNotHideTheMeetingInsideIt() {
        let block = event("block", start: date(2026, 12, 11, 9), minutes: 240)
        let call = event("call", start: date(2026, 12, 11, 10), minutes: 30)
        func focus(_ h: Int, _ m: Int) -> String? {
            WorkspaceNavigation.nextMeeting(in: [block, call], now: date(2026, 12, 11, h, m))?.dedupKey
        }
        #expect(focus(8, 45) == "block")      // about to start, nothing else near
        #expect(focus(9, 15) == "block")      // running, the call is 45 min away
        #expect(focus(9, 31) == "call")       // the call is near and overlaps the block
        #expect(focus(10, 10) == "call")      // of two running, the one that started last
        #expect(focus(10, 45) == "block")     // the call is over, the block is not
    }

    /// Back-to-back meetings do not overlap: the one in progress keeps the
    /// focus until it ends, however close the next one is.
    @MainActor @Test func backToBackMeetingsKeepTheRunningOneInFocus() {
        let first = event("first", start: date(2026, 12, 11, 9), minutes: 60)
        let second = event("second", start: date(2026, 12, 11, 10), minutes: 60)
        func focus(_ h: Int, _ m: Int) -> String? {
            WorkspaceNavigation.nextMeeting(in: [first, second], now: date(2026, 12, 11, h, m))?.dedupKey
        }
        #expect(focus(9, 31) == "first")
        #expect(focus(9, 59) == "first")
        #expect(focus(10, 0) == "second")
    }

    /// A timed event that lasts days is not a meeting to join or record.
    @MainActor @Test func aTimedEventLongerThanADayIsNeverTheFocus() {
        let week = event("week", start: date(2026, 12, 7, 9), minutes: 5 * 24 * 60)
        let call = event("call", start: date(2026, 12, 11, 15), minutes: 30)
        let now = date(2026, 12, 11, 10)
        #expect(WorkspaceNavigation.nextMeeting(in: [week, call], now: now)?.dedupKey == "call")
        #expect(WorkspaceNavigation.nextMeeting(in: [week], now: now) == nil)
        // …and so the block is idle and offers the one-click ad-hoc recording.
        #expect(PopoverFocusState.resolve(focus: WorkspaceNavigation.nextMeeting(in: [week, call], now: now),
                                          now: now, isRecording: false, recordingKey: nil) == .idle)
    }

    /// Chile's clocks go forward at midnight: Sunday 6 Sep 2026 starts at
    /// 01:00, so Monday is 23 hours after it. Counting days between the two
    /// midnights called Monday "today".
    @Test func todayAndTomorrowSurviveTheDayChileSkipsAnHour() throws {
        var santiago = Calendar(identifier: .gregorian)
        santiago.timeZone = try #require(TimeZone(identifier: "America/Santiago"))
        santiago.firstWeekday = 2
        func at(_ d: Int, _ h: Int) -> Date {
            santiago.date(from: DateComponents(year: 2026, month: 9, day: d, hour: h))!
        }
        for hour in [1, 9, 23] {
            let now = at(6, hour)
            #expect(CalendarFormat.relativeDay(at(6, 12), now: now, calendar: santiago) == .today)
            #expect(CalendarFormat.relativeDay(santiago.startOfDay(for: at(7, 12)), now: now, calendar: santiago) == .tomorrow)
            #expect(CalendarFormat.relativeDay(at(7, 23), now: now, calendar: santiago) == .tomorrow)
            #expect(CalendarFormat.relativeDay(santiago.startOfDay(for: at(5, 12)), now: now, calendar: santiago) == .yesterday)
            #expect(CalendarFormat.relativeDay(at(8, 0), now: now, calendar: santiago) == nil)
        }
        // The day before the change, and the day after it.
        #expect(CalendarFormat.relativeDay(at(6, 12), now: at(5, 22), calendar: santiago) == .tomorrow)
        #expect(CalendarFormat.relativeDay(at(6, 3), now: at(7, 8), calendar: santiago) == .yesterday)
        // The April change repeats an hour instead (a 25-hour day).
        func april(_ d: Int, _ h: Int) -> Date {
            santiago.date(from: DateComponents(year: 2026, month: 4, day: d, hour: h))!
        }
        #expect(CalendarFormat.relativeDay(april(5, 12), now: april(4, 23), calendar: santiago) == .tomorrow)
        #expect(CalendarFormat.relativeDay(april(4, 1), now: april(5, 12), calendar: santiago) == .yesterday)
    }

    /// Atlas has no Today column. Exercise the agenda day boundary and focus resolver directly.
    @MainActor @Test func agendaFocusRespectsDayAndDeclinedMeetings() {
        func focus(_ events: [UnifiedEvent], on day: Date, now: Date) -> UnifiedEvent? {
            let start = monday.startOfDay(for: day)
            guard let end = monday.date(byAdding: .day, value: 1, to: start) else { return nil }
            let visible = events.filter { TimelineBuilder.covers($0, dayStart: start, dayEnd: end, calendar: monday) }
            return WorkspaceNavigation.nextMeeting(in: visible, now: now)
        }
        let now = date(2026, 12, 11, 10)
        let events = [
            event("declined", start: date(2026, 12, 11, 9, 55), response: "declined"),
            event("today", start: date(2026, 12, 11, 16)),
            event("tomorrow", start: date(2026, 12, 12, 9)),
        ]
        #expect(focus(events, on: now, now: now)?.dedupKey == "today")
        #expect(focus(events, on: date(2026, 12, 12), now: now)?.dedupKey == "tomorrow")
        #expect(focus([events[2]], on: now, now: now) == nil)
    }

    // MARK: - Row text

    @Test func theMetaLineIsPlainWords() {
        rendered("es") {
            #expect(EventRowText.metaParts(projectName: "Atlas", response: "tentative") == ["Atlas", "Provisional"])
            #expect(EventRowText.metaParts(projectName: nil, response: "declined") == ["Rechazada"])
            #expect(EventRowText.metaParts(projectName: "", response: "accepted").isEmpty)
        }
        rendered("en") {
            #expect(EventRowText.metaParts(projectName: "Atlas", response: "declined") == ["Atlas", "Declined"])
        }
    }

    /// The row's label used to be the title and an English-formatted time.
    @Test func theRowReadsItsTimesAndItsRecordingState() {
        let start = date(2026, 12, 11, 16, 49), end = date(2026, 12, 11, 17, 29)
        let label = rendered("es") {
            plain(EventRowText.accessibilityLabel(title: "Atlas", isAllDay: false, start: start, end: end,
                                                  transcript: .failed, locale: es))
        }
        #expect(label.hasPrefix("Atlas, "))
        #expect(label.hasSuffix("Grabada, La transcripción falló"))
        #expect(label.contains(plain(CalendarFormat.timeRange(start, end, locale: es))))
        let plainRow = rendered("en") {
            EventRowText.accessibilityLabel(title: "Atlas", isAllDay: false, start: start, end: end,
                                            transcript: nil, locale: en)
        }
        #expect(!plainRow.contains("Recorded"))
        // What the row draws inside the button has to be in the label too: a
        // declined meeting used to read as its title and time, nothing else.
        let full = rendered("es") {
            plain(EventRowText.accessibilityLabel(
                title: "Town hall", isAllDay: false, start: start, end: end, isRunning: true, isCancelled: true,
                meta: EventRowText.metaParts(projectName: "Atlas", response: "declined"),
                location: "Sala Andes", transcript: nil, locale: es))
        }
        #expect(full.hasPrefix("Ahora, Town hall, "))
        #expect(full.hasSuffix("Cancelada, Atlas, Rechazada, Sala Andes"))
        let tentative = rendered("en") {
            EventRowText.accessibilityLabel(
                title: "Sync", isAllDay: true, start: start, end: end,
                meta: EventRowText.metaParts(projectName: nil, response: "tentative"),
                location: "", transcript: nil, locale: en)
        }
        #expect(tentative.hasSuffix(", Tentative"))
        #expect(!tentative.contains("Now") && !tentative.contains("Cancelled"))
        // The tooltip used to say "Copy transcript" on a button that opens it.
        #expect(rendered("en") { EventRowText.transcriptState(.completed) } == "Transcript ready")
    }

    // MARK: - Range sync

    /// A period syncs the first time it is shown and again once that is old —
    /// neither at every opening of the popover nor never again.
    @Test func aVisitedPeriodSyncsAgainOnlyWhenItsLastSyncIsOld() {
        var throttle = RangeSyncThrottle()
        let start = date(2026, 12, 11, 10)
        func ask(_ key: String, after seconds: TimeInterval) -> Bool {
            throttle.shouldSync(key, now: start.addingTimeInterval(seconds))
        }
        let answers = [ask("week|1", after: 0), ask("week|1", after: 60), ask("month|1", after: 60),
                       ask("week|1", after: 299), ask("week|1", after: 300),
                       // The refusals above did not push the next sync further away.
                       ask("week|1", after: 400),
                       // A clock set back does not block syncing for good.
                       ask("week|1", after: -3_600)]
        #expect(answers == [true, false, true, false, true, false, true])
    }
}
