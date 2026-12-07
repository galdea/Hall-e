import SwiftUI

struct AgendaView: View {
    let events: [UnifiedEvent]
    let hasAccounts: Bool
    var day: Date? = nil
    var showsHero = true
    var onCreateGoogleEvent: (() -> Void)? = nil
    var accountMeetings: [AccountMeeting] = []
    var onSelect: ((UnifiedEvent) -> Void)?
    @State private var clock = SharedClock.shared

    private var now: Date { clock.now }
    private var isToday: Bool { day.map(Calendar.current.isDateInToday) ?? true }
    private var timeline: AgendaTimeline { TimelineBuilder.build(events: events, day: day, now: now) }
    private var heroEvent: UnifiedEvent? {
        guard isToday, showsHero else { return nil }
        return timeline.inProgress.first ?? timeline.next
    }

    var body: some View {
        Group {
            if timeline.isEmpty {
                VStack(alignment: .leading) {
                    if let onCreateGoogleEvent { GoogleEventAgendaRow(action: onCreateGoogleEvent) }
                    accountRows
                    if accountMeetings.isEmpty {
                    if !hasAccounts && events.isEmpty {
                        HalleEmptyState(symbol: "person.crop.circle.badge.plus", title: L10n.text("agenda.noAccounts"),
                                        detail: L10n.text("agenda.noAccounts.detail"))
                    } else {
                        HalleEmptyState(symbol: "sparkles", title: L10n.text("agenda.empty"),
                                        detail: isToday ? L10n.text("agenda.empty.today") : L10n.text("agenda.empty.day"))
                    }
                    }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let onCreateGoogleEvent { GoogleEventAgendaRow(action: onCreateGoogleEvent) }
                        accountRows
                        if let heroEvent { MeetingHeroCard(event: heroEvent, now: now, onSelect: onSelect) }
                        if !timeline.allDay.isEmpty { allDaySection }
                        if isToday {
                            let sections = TimelineBuilder.todaySections(timeline.hourGroups.flatMap(\.events), now: now)
                            if !sections.upcoming.isEmpty { timelineSection(events: sections.upcoming, title: PublicUICopy.text("Upcoming", "Próximas"), excluding: heroEvent?.dedupKey) }
                            if !sections.past.isEmpty { timelineSection(events: sections.past, title: PublicUICopy.text("Earlier today", "Más temprano"), excluding: heroEvent?.dedupKey) }
                        } else {
                            timelineSection(events: timeline.hourGroups.flatMap(\.events), title: L10n.text("agenda.schedule"), excluding: nil)
                        }
                    }
                    .padding(12)
                }
            }
        }
        .readsSharedClock(clock)
    }

    private var accountRows: some View {
        ForEach(accountMeetings) { meeting in
            Button { WorkspaceWindowController.shared.showAccountAgenda(meetingID: meeting.id) } label: {
                HStack {
                    Image(systemName: meeting.isCapture ? "waveform" : "calendar.badge.person.crop")
                        .accessibilityLabel(meeting.isCapture ? PublicUICopy.text("Recording", "Grabación") : PublicUICopy.text("Meeting", "Reunión"))
                    if let start = AccountMeeting.date(meeting.startAt) {
                        Text(start, format: .dateTime.hour().minute()).font(.caption.monospacedDigit())
                    }
                    Text(meeting.title).lineLimit(1)
                    Spacer()
                }.padding(.horizontal, 12).padding(.vertical, 4)
            }.buttonStyle(.plain)
        }
    }

    private var allDaySection: some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionHeader(L10n.text("agenda.allDay"))
            ForEach(timeline.allDay) { EventRowView(event: $0, onSelect: onSelect) }
        }
    }

    @ViewBuilder private func timelineSection(events: [UnifiedEvent], title: String, excluding key: String?) -> some View {
        let visible = events.filter { $0.dedupKey != key }
        if !visible.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                sectionHeader(title)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(visible) { EventRowView(event: $0, onSelect: onSelect) }
                }
            }
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.top, 2)
    }
}

struct GoogleEventAgendaRow: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(PublicUICopy.text("New Google event", "Nuevo evento de Google"), systemImage: "calendar.badge.plus")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.tint).accessibilityIdentifier("dayAgenda.newGoogleEvent")
    }
}

/// The card above the agenda. It used to explain the notification scheduler in
/// up to thirteen states, with a placeholder while it asked — on the one screen
/// the app shows all day, and re-asking every thirty seconds. Now it shows the
/// reminder time when one is pending, and otherwise says nothing; Settings →
/// Notifications keeps the per-meeting diagnostics.
struct MeetingHeroCard: View {
    let event: UnifiedEvent
    let now: Date
    var onSelect: ((UnifiedEvent) -> Void)?
    @State private var reminder: NotificationPlanner.ReminderDiagnostic?
    @State private var scheduleSignal = ReminderScheduleSignal.shared

    private var active: Bool { event.startTs <= now && now < event.endTs }
    private var reminderIdentifier: String {
        NotificationPlanner.identifier(dedupKey: event.dedupKey, startTs: event.startTs)
    }

    /// Formatted against the clock's `now`, not against the moment the scheduler
    /// was asked: the diagnostic is cached for minutes, and a reminder that has
    /// since fired must stop being advertised. A diagnostic belonging to another
    /// meeting (the hero card changed) is ignored until the re-read lands.
    private var reminderLine: String? {
        guard let reminder, reminder.id == reminderIdentifier else { return nil }
        guard let line = NotificationPlanner.heroReminderLine(
            state: reminder.state, fireAt: reminder.fireAt, now: now,
            time: { $0.formatted(Date.FormatStyle(date: .omitted, time: .shortened)
                                     .locale(AppLanguageStore.shared.locale)) }) else { return nil }
        return PublicUICopy.text(line.english, line.spanish)
    }

    var body: some View {
        HalleCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HalleStatusBadge(text: active ? L10n.text("agenda.now") : L10n.text("agenda.next"),
                                     tone: active ? .recording : .info)
                    Spacer()
                    Text(relativeText(now: now)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Text(event.title).font(.title3.weight(.semibold)).lineLimit(2)
                HStack(spacing: 8) {
                    Text(event.startTs, format: .dateTime.hour().minute())
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    if let project = event.projectId { Text("·"); Text(AliasStore.shared.projectName(for: project) ?? project) }
                }.font(.callout).foregroundStyle(.secondary)
                if let reminderLine {
                    Label(reminderLine, systemImage: "bell.badge")
                        .font(.caption).foregroundStyle(.secondary)
                }
                MeetingActionButtons(event: event)
            }
        }
        .contentShape(Rectangle()).onTapGesture { onSelect?(event) }
        // Re-read whenever the scheduler says the reminders moved, and otherwise
        // at most every five minutes: a card shown before the scheduler has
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
        let active = event.startTs <= now && now < event.endTs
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
