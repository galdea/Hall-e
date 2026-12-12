import Testing
import Foundation
@testable import HallE

@Suite("Popover period selection")
struct PopoverPeriodSelectionTests {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Santiago") ?? .gmt
        return c
    }
    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    /// Imba-Context stays in the menu bar for days; the popover keeps its SwiftUI
    /// state the whole time, so reopening it must land on the current day.
    @Test func resetSelectsTodayAfterTheAppHasRunForDays() {
        let launchDay = date(2026, 8, 1)
        var selection = PopoverPeriodSelection(now: launchDay, calendar: calendar)
        let today = date(2026, 8, 4, 19)

        selection.resetToToday(now: today, calendar: calendar)

        #expect(selection.selectedDay == calendar.startOfDay(for: today))
        #expect(calendar.isDate(selection.anchor, inSameDayAs: today))
    }

    /// Leaving the Month tab on a browsed month and coming back resets both the
    /// grid's month and the selected day.
    @Test func resetReturnsFromABrowsedMonth() {
        let today = date(2026, 8, 4)
        var selection = PopoverPeriodSelection(now: today, calendar: calendar)
        selection.shiftMonth(2, calendar: calendar)
        #expect(calendar.component(.month, from: selection.anchor) == 10)
        #expect(selection.selectedDay == date(2026, 10, 1, 0))

        selection.resetToToday(now: today, calendar: calendar)

        #expect(calendar.component(.month, from: selection.anchor) == 8)
        #expect(selection.selectedDay == calendar.startOfDay(for: today))
    }

    @Test func resetIsIdempotentOnTheCurrentDay() {
        let today = date(2026, 8, 4, 9)
        var selection = PopoverPeriodSelection(now: today, calendar: calendar)
        let before = selection

        selection.resetToToday(now: date(2026, 8, 4, 23), calendar: calendar)

        #expect(selection == before)
    }

    @Test func weekShiftMovesTheAnchorByWholeWeeks() {
        var selection = PopoverPeriodSelection(now: date(2026, 8, 4), calendar: calendar)
        selection.shiftWeek(-1, calendar: calendar)
        #expect(calendar.isDate(selection.anchor, inSameDayAs: date(2026, 7, 28)))
    }
    // MARK: - Slice 2: one coherent selection for Day, Week and Month

    /// The Day tab can show other days now.
    @Test func dayShiftMovesTheSelectedDayAndCrossesMonths() {
        var selection = PopoverPeriodSelection(now: date(2026, 8, 31, 15), calendar: calendar)
        selection.shiftDay(1, calendar: calendar)
        #expect(selection.selectedDay == date(2026, 9, 1, 0))
        #expect(calendar.component(.month, from: selection.anchor) == 9)

        selection.shiftDay(-2, calendar: calendar)
        #expect(selection.selectedDay == date(2026, 8, 30, 0))
    }

    /// A grid cell outside the shown month moves the grid to its month.
    @Test func selectingADayOutsideTheMonthMovesTheAnchor() {
        var selection = PopoverPeriodSelection(now: date(2026, 12, 11), calendar: calendar)
        selection.select(date(2027, 1, 2, 9), calendar: calendar)
        #expect(selection.selectedDay == date(2027, 1, 2, 0))
        #expect(calendar.component(.month, from: selection.anchor) == 1)
        #expect(calendar.component(.year, from: selection.anchor) == 2027)
    }

    /// The one rule that keeps the three tabs coherent: whatever moved the
    /// selection, the anchor (Week's first day, Month's month) is inside the
    /// selected day (what Day shows).
    @Test func theAnchorAlwaysStaysInsideTheSelectedDay() {
        var selection = PopoverPeriodSelection(now: date(2026, 12, 11, 17), calendar: calendar)
        func coherent() -> Bool { calendar.isDate(selection.anchor, inSameDayAs: selection.selectedDay) }
        #expect(coherent())
        selection.select(date(2026, 12, 20), calendar: calendar); #expect(coherent())
        selection.shiftWeek(1, calendar: calendar); #expect(coherent())
        #expect(selection.selectedDay == date(2026, 12, 27, 0))
        selection.shiftDay(-1, calendar: calendar); #expect(coherent())
        selection.shiftMonth(1, calendar: calendar); #expect(coherent())
        #expect(selection.selectedDay == date(2027, 1, 1, 0))
        selection.resetToToday(now: date(2026, 12, 11, 18), calendar: calendar); #expect(coherent())
    }

    /// Selecting the day the anchor is already in keeps the anchor's time of
    /// day, so a click on today's cell does not churn state.
    @Test func selectingTheAnchorDayLeavesTheAnchorAlone() {
        let now = date(2026, 12, 11, 17)
        var selection = PopoverPeriodSelection(now: now, calendar: calendar)
        let before = selection
        selection.select(date(2026, 12, 11, 3), calendar: calendar)
        #expect(selection == before)
    }
}
