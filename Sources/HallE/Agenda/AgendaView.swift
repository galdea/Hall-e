import SwiftUI

/// One day, as a list: all-day rows, then the day in the order it happens.
/// No section headers for the obvious ("All day", "Upcoming", "Schedule") —
/// only *Earlier today* separates what is already over.
struct AgendaView: View {
    let events: [UnifiedEvent]
    let hasAccounts: Bool
    var day: Date? = nil
    var accountMeetings: [AccountMeeting] = []
    /// A meeting whose Join / Record the host already shows (see `EventRowView`).
    var suppressedKey: String? = nil
    var selectedKey: String? = nil
    /// The meeting a detail column beside this list is showing, asked for with
    /// this view's own clock (the default one follows the time). Its row is
    /// marked, and it draws no Join / Record of its own: the detail column
    /// already has them, labelled. `nil` in the popover.
    var shownInDetail: ((Date) -> String?)? = nil
    /// The popover's empty day: one quiet line, not the window-sized system
    /// placeholder with its large symbol and title.
    var compactEmpty = false
    var onSelect: ((UnifiedEvent) -> Void)?
    @State private var clock = SharedClock.shared

    private var now: Date { clock.now }
    private var isToday: Bool { day.map(Calendar.current.isDateInToday) ?? true }

    var body: some View {
        let list = AgendaDayList.make(timeline: TimelineBuilder.build(events: events, day: day, now: now),
                                      accountMeetings: accountMeetings, isToday: isToday, now: now)
        let detailKey = shownInDetail?(now)
        Group {
            if list.isEmpty {
                if !hasAccounts && events.isEmpty {
                    HalleEmptyState(symbol: "person.crop.circle.badge.plus", title: L10n.text("agenda.noAccounts"),
                                    detail: L10n.text("agenda.noAccounts.detail"))
                } else if compactEmpty {
                    Text(L10n.text("agenda.empty")).font(.callout).foregroundStyle(Grafito.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.horizontal, 14).padding(.top, 10)
                } else {
                    HalleEmptyState(symbol: "calendar", title: L10n.text("agenda.empty"),
                                    detail: isToday ? "" : L10n.text("agenda.empty.day"))
                }
            } else {
                ScrollView {
                    DayAgendaRows(list: list, suppressedKey: suppressedKey ?? detailKey,
                                  selectedKey: selectedKey ?? detailKey,
                                  onSelect: onSelect)
                        .padding(.horizontal, 4).padding(.vertical, 8)
                }
            }
        }
        .contextMenu {
            let account = AccountAgendaModel.shared
            if account.canEdit {
                Button(PublicUICopy.text("New meeting in my account…", "Nueva reunión en mi cuenta…")) {
                    let now = Date.now
                    let start = Calendar.current.date(bySettingHour: Calendar.current.component(.hour, from: now),
                        minute: Calendar.current.component(.minute, from: now), second: 0, of: day ?? now)
                    WorkspaceWindowController.shared.showAccountAgenda(.create(start ?? day ?? now))
                }
                if events.contains(where: { !$0.isAllDay && $0.status != "cancelled" }) ||
                    !AppState.shared.recordingIndex.finishedWithSnapshot.isEmpty {
                    Button(PublicUICopy.text("Copy a meeting to my account…", "Copiar una reunión a mi cuenta…")) {
                        WorkspaceWindowController.shared.showAccountAgenda(.copy)
                    }
                }
                if !account.cache.pending.isEmpty {
                    Button(PublicUICopy.text("Review pending changes…", "Revisar cambios pendientes…")) {
                        WorkspaceWindowController.shared.showAccountAgenda(.pending)
                    }
                }
            }
        }
        .readsSharedClock(clock)
    }
}

/// The rows of one day, shared by Day, Week and the list under a month grid so
/// the three never drift apart again.
struct DayAgendaRows: View {
    let list: AgendaDayList
    var suppressedKey: String? = nil
    var selectedKey: String? = nil
    var onSelect: ((UnifiedEvent) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(list.allDay) { row(.event($0), past: false) }
            ForEach(list.upcoming) { row($0, past: false) }
            if !list.past.isEmpty {
                Text(CalendarCopy.earlier)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Grafito.muted)
                    .padding(.horizontal, 10)
                    .padding(.top, list.allDay.isEmpty && list.upcoming.isEmpty ? 0 : 12)
                    .padding(.bottom, 2)
                // Only today's list has a past (`AgendaDayList.make`), so only
                // these rows are dimmed — not, in yesterday's list, the one
                // meeting that happened to end after midnight.
                ForEach(list.past) { row($0, past: true) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func row(_ item: AgendaItem, past: Bool) -> some View {
        switch item {
        case .event(let event):
            EventRowView(event: event, suppressesActions: event.dedupKey == suppressedKey,
                         isSelected: event.dedupKey == selectedKey, isPast: past, onSelect: onSelect)
        case .account(let meeting):
            AccountMeetingRow(meeting: meeting)
        }
    }
}

/// An account meeting in the same columns as a calendar meeting: time on the
/// left, its glyph where the calendar dot goes.
struct AccountMeetingRow: View {
    let meeting: AccountMeeting

    var body: some View {
        Button { WorkspaceWindowController.shared.showAccountAgenda(.meeting(meeting.id)) } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .trailing, spacing: 1) {
                    if let start = AccountMeeting.date(meeting.startAt) {
                        Text(start, format: .dateTime.hour().minute()).font(.callout.monospacedDigit())
                            .foregroundStyle(Grafito.text)
                    }
                    if let end = AccountMeeting.date(meeting.endAt) {
                        Text(end, format: .dateTime.hour().minute()).font(.caption.monospacedDigit())
                            .foregroundStyle(Grafito.muted)
                    }
                }
                .lineLimit(1).minimumScaleFactor(0.85)
                .frame(width: 68, alignment: .trailing)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: meeting.isCapture ? "waveform" : "calendar.badge.person.crop")
                        .imageScale(.small).foregroundStyle(Grafito.muted)
                        .accessibilityLabel(meeting.isCapture ? PublicUICopy.text("Recording", "Grabación")
                                                              : PublicUICopy.text("Meeting", "Reunión"))
                    Text(meeting.title).font(.body).foregroundStyle(Grafito.text).lineLimit(2).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 4)
            }
            .padding(.vertical, 6).padding(.horizontal, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The line under a month grid: which day the list below belongs to, and the
/// one place a new event is created from — always there, not only after a
/// click on the grid.
struct SelectedDayHeader: View {
    /// `nil` is today, resolved with this view's own clock: a window left open
    /// overnight used to keep "Yesterday · Friday…" above Saturday's list, and
    /// create its new event on Friday.
    let day: Date?
    let onNewEvent: (Date) -> Void
    @State private var clock = SharedClock.shared

    var body: some View {
        let shown = day ?? Calendar.current.startOfDay(for: clock.now)
        HStack {
            Text(CalendarFormat.selectedDayLine(shown, now: clock.now, calendar: .current,
                                                locale: AppLanguageStore.shared.locale))
                .font(.subheadline.weight(.semibold)).lineLimit(1)
            Spacer()
            Button { onNewEvent(shown) } label: {
                Label(CalendarCopy.newGoogleEvent, systemImage: "calendar.badge.plus")
            }
            .buttonStyle(.borderless).controlSize(.small)
            .accessibilityIdentifier("dayAgenda.newGoogleEvent")
        }
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 2)
        .readsSharedClock(clock)
    }
}

/// One navigator for every calendar surface: previous, Today, next.
struct PeriodNavigator: View {
    let previousLabel: String
    let nextLabel: String
    let onPrevious: () -> Void
    let onToday: () -> Void
    let onNext: () -> Void
    /// Already showing today: the middle button has nothing to do.
    var isOnToday = false

    var body: some View {
        ControlGroup {
            Button(action: onPrevious) { Image(systemName: "chevron.left") }
                .help(previousLabel).accessibilityLabel(previousLabel)
            Button(CalendarCopy.today, action: onToday).disabled(isOnToday)
            Button(action: onNext) { Image(systemName: "chevron.right") }
                .help(nextLabel).accessibilityLabel(nextLabel)
        }
        .controlSize(.small).fixedSize()
    }
}

/// The meeting the popover's focus block is about: when, what, and until when.
///
/// It used to be a card above the agenda — a fill, a stroke and its own Join
/// and Record, repeating the row right under it. It is plain text now; the
/// host puts the one prominent control beside it. The reminder line survives:
/// it shows the reminder time when one is pending, and otherwise says nothing;
/// Settings → Notifications keeps the per-meeting diagnostics.
struct MeetingHeroCard: View {
    let event: UnifiedEvent
    let now: Date
    /// Smaller, for the state where the block's headline is a recording of
    /// something else.
    var compact = false
    @State private var reminder: NotificationPlanner.ReminderDiagnostic?
    @State private var scheduleSignal = ReminderScheduleSignal.shared

    private var active: Bool { event.startTs <= now && now < event.endTs }
    private var reminderIdentifier: String {
        NotificationPlanner.identifier(dedupKey: event.dedupKey, startTs: event.startTs)
    }

    /// Formatted against the clock's `now`, not against the moment the scheduler
    /// was asked: the diagnostic is cached for minutes, and a reminder that has
    /// since fired must stop being advertised. A diagnostic belonging to another
    /// meeting (the focus changed) is ignored until the re-read lands.
    private var reminderLine: String? {
        guard let reminder, reminder.id == reminderIdentifier else { return nil }
        guard let line = NotificationPlanner.heroReminderLine(
            state: reminder.state, fireAt: reminder.fireAt, now: now,
            time: { CalendarFormat.time($0, locale: AppLanguageStore.shared.locale) }) else { return nil }
        return PublicUICopy.text(line.english, line.spanish)
    }

    private var whenLine: String {
        var parts = [CalendarFormat.timeRange(event.startTs, event.endTs, locale: AppLanguageStore.shared.locale)]
        if let project = event.projectId { parts.append(AliasStore.shared.projectName(for: project) ?? project) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(active ? PopoverQuickActionCopy.now : relativeText(now: now))
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? Grafito.accent : Grafito.muted)
            Text(event.title)
                .font(compact ? .body : .title3.weight(.semibold))
                .foregroundStyle(Grafito.text)
                .lineLimit(compact ? 1 : 2).multilineTextAlignment(.leading)
            Text(whenLine).font(compact ? .caption : .callout).foregroundStyle(Grafito.muted).lineLimit(1)
            if !compact, let reminderLine {
                Label(reminderLine, systemImage: "bell.badge")
                    .font(.caption).foregroundStyle(Grafito.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // Re-read whenever the scheduler says the reminders moved, and otherwise
        // at most every five minutes: a block shown before the scheduler has
        // reconciled still catches up, without a query every tick.
        .task(id: ReminderScheduleSignal.heroRefreshKey(identifier: reminderIdentifier,
                                                        generation: scheduleSignal.generation, now: now)) {
            // Only the three wirings here need the running app: the generation
            // in the task id, `Task.isCancelled`, and the live scheduler. What
            // they feed is `applyRefreshedReminder`, which is tested on its own.
            await Self.applyRefreshedReminder(
                identifier: reminderIdentifier,
                diagnostics: { await NotificationScheduler.shared.reminderDiagnostics(events: [event]) },
                isCancelled: { Task.isCancelled },
                apply: { reminder = $0 })
        }
    }

    /// Re-read the diagnostics and hand back the one this card is showing.
    ///
    /// `reminderDiagnostics` does not check for cancellation, so a superseded
    /// read can land last; `isCancelled` is asked *after* the read, and nothing
    /// is applied when it says the task was replaced — otherwise the older
    /// answer would overwrite the newer one. Applying `nil` is a real outcome:
    /// the snapshot no longer holds this meeting's reminder, so the line goes.
    @MainActor static func applyRefreshedReminder(
        identifier: String,
        diagnostics: () async -> NotificationPlanner.ReminderDiagnosticsSnapshot,
        isCancelled: () -> Bool,
        apply: (NotificationPlanner.ReminderDiagnostic?) -> Void
    ) async {
        let snapshot = await diagnostics()
        guard !isCancelled() else { return }
        apply(snapshot.occurrences.first { $0.id == identifier })
    }

    private func relativeText(now: Date) -> String {
        let target = active ? event.endTs : event.startTs
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = AppLanguageStore.shared.locale
        formatter.unitsStyle = .abbreviated
        let relative = formatter.localizedString(for: target, relativeTo: now)
        return active
            ? PublicUICopy.text("Ends \(relative)", "Termina \(relative)")
            : PublicUICopy.text("Starts \(relative)", "Comienza \(relative)")
    }
}
