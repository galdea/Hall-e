import SwiftUI

/// A month calendar grid: weekday header + only the weeks the month touches
/// (4–6 rows), each day with up to three density dots. Tapping a day updates
/// `selectedDay`.
///
/// Three states, never one drawn as another, and none by colour alone:
/// *today* is a semibold accent numeral inside an accent ring, the *selected*
/// day sits on a neutral disc, and today-while-selected is a filled accent
/// disc. Accent is reserved for today, so the dots are neutral.
struct MonthGridView: View {
    let events: [UnifiedEvent]
    let anchor: Date                 // any date within the month to display
    @Binding var selectedDay: Date
    var accountMeetings: [AccountMeeting] = []
    var onDayPress: (Date) -> Void = { _ in }
    @State private var clock = SharedClock.shared

    /// Date maths and week order stay on the Mac's calendar; only the weekday
    /// letters follow the app language (`CalendarFormat.weekdaySymbols`).
    private var cal: Calendar {
        var c = Calendar.current; c.timeZone = .current; return c
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 7)

    var body: some View {
        let locale = AppLanguageStore.shared.locale
        let symbols = CalendarFormat.weekdaySymbols(calendar: cal, locale: locale)
        let days = MonthGridRules.gridDays(anchor, calendar: cal)
        let counts = MonthGridRules.counts(days: days, events: events, accountMeetings: accountMeetings, calendar: cal)
        let today = cal.startOfDay(for: clock.now)
        return VStack(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(symbols.indices, id: \.self) { index in
                    Text(symbols[index]).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .accessibilityHidden(true)
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(days, id: \.timeIntervalSince1970) { day in
                    cell(day, count: counts[cal.startOfDay(for: day)] ?? 0, today: today, locale: locale)
                }
            }
        }
        .padding(.horizontal, 10)
        .readsSharedClock(clock)
    }

    private func cell(_ day: Date, count: Int, today: Date, locale: Locale) -> some View {
        let inMonth = cal.isDate(day, equalTo: anchor, toGranularity: .month)
        let isToday = cal.isDate(day, inSameDayAs: today)
        let isSelected = cal.isDate(day, inSameDayAs: selectedDay)
        let dots = MonthGridRules.dotCount(count)
        return Button {
            let date = cal.startOfDay(for: day)
            selectedDay = date
            onDayPress(date)
        } label: {
            VStack(spacing: 1) {
                Text("\(cal.component(.day, from: day))")
                    .font(.callout.monospacedDigit())
                    .fontWeight(isToday ? .semibold : .regular)
                    .foregroundStyle(numberStyle(inMonth: inMonth, isToday: isToday, isSelected: isSelected))
                    .frame(width: 25, height: 25)
                    .background(Circle().fill(circleFill(isToday: isToday, isSelected: isSelected)))
                    .overlay {
                        if isToday && !isSelected {
                            Circle().strokeBorder(Color.accentColor, lineWidth: 1.5)
                        }
                    }
                HStack(spacing: 2) {
                    ForEach(0..<dots, id: \.self) { _ in
                        Circle().fill(Color.secondary).frame(width: 4, height: 4)
                    }
                }
                .frame(height: 4)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(MonthGridRules.accessibilityLabel(day: day, count: count, isToday: isToday,
                                                              locale: locale))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .modifier(MeetingCountTooltip(count: count))
    }

    private func numberStyle(inMonth: Bool, isToday: Bool, isSelected: Bool) -> AnyShapeStyle {
        if isToday && isSelected { return AnyShapeStyle(Color(nsColor: .alternateSelectedControlTextColor)) }
        if isToday { return AnyShapeStyle(Color.accentColor) }
        return inMonth ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary)
    }

    private func circleFill(isToday: Bool, isSelected: Bool) -> Color {
        guard isSelected else { return .clear }
        // Not `unemphasizedSelectedContentBackgroundColor`: that is the
        // *inactive-window* selection, close to invisible on the popover
        // (1.2:1). A translucent primary reads the same in light and dark.
        return isToday ? Color.accentColor : Color.primary.opacity(0.14)
    }
}

/// A tooltip only where there is something to say: `.help("")` still attaches
/// an empty one to every cell.
private struct MeetingCountTooltip: ViewModifier {
    let count: Int

    func body(content: Content) -> some View {
        if count > 0 { content.help(CalendarCopy.meetingCount(count)) } else { content }
    }
}
