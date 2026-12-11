import SwiftUI

enum PopoverMode: String, CaseIterable, Identifiable {
    case day, week, month
    var id: String { rawValue }
    var label: String { L10n.text("popover.\(rawValue)") }
}

/// Which period the week/month tabs point at. Hall-e lives in the menu bar for
/// days at a time and the popover keeps one hosting controller for the whole
/// run, so this has to be reset deliberately — otherwise the month grid keeps
/// selecting whichever day was current at launch.
struct PopoverPeriodSelection: Equatable {
    var anchor: Date
    var selectedDay: Date

    init(now: Date = Date(), calendar: Calendar = .current) {
        anchor = now
        selectedDay = calendar.startOfDay(for: now)
    }

    /// Idempotent: already showing today writes nothing, so reopening the
    /// popover on the same day does not churn SwiftUI state.
    mutating func resetToToday(now: Date = Date(), calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: now)
        if !calendar.isDate(anchor, inSameDayAs: today) { anchor = now }
        if selectedDay != today { selectedDay = today }
    }

    mutating func shiftMonth(_ direction: Int, calendar: Calendar = .current) {
        guard let shifted = calendar.date(byAdding: .month, value: direction, to: anchor) else { return }
        anchor = shifted
        // Land on the month's first day: the previously selected day number may
        // not exist in the new month, and it is never "current" there anyway.
        selectedDay = calendar.date(from: calendar.dateComponents([.year, .month], from: shifted))
            ?? calendar.startOfDay(for: shifted)
    }

    mutating func shiftWeek(_ direction: Int, calendar: Calendar = .current) {
        guard let shifted = calendar.date(byAdding: .day, value: 7 * direction, to: anchor) else { return }
        anchor = shifted
    }
}

/// The two pieces of the popover that follow the clock, kept as their own views
/// so a tick re-renders the date line and the next-meeting row rather than the
/// whole popover.
private struct PopoverClockLabel: View {
    let isSyncing: Bool
    @State private var clock = SharedClock.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(clock.now, format: .dateTime.weekday(.wide).day().month(.wide)).font(.headline)
            HStack(spacing: 5) {
                Text(clock.now, style: .time)
                if isSyncing { ProgressView().controlSize(.mini) }
            }.font(.caption).foregroundStyle(.secondary)
        }
        .readsSharedClock(clock)
    }
}

private struct PopoverNextMeetingRow: View {
    let events: [UnifiedEvent]
    let onSelect: (UnifiedEvent) -> Void
    @State private var clock = SharedClock.shared

    var body: some View {
        Group {
            if let event = WorkspaceNavigation.nextMeeting(in: events, now: clock.now) {
                HStack {
                    Button { onSelect(event) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(event.startTs <= clock.now
                                 ? PopoverQuickActionCopy.now : PopoverQuickActionCopy.nextMeeting)
                                .font(.caption).foregroundStyle(.secondary)
                            Text(event.title).lineLimit(1)
                            Text(event.startTs, format: .dateTime.month(.abbreviated).day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain)
                    Spacer()
                    if let link = event.meetingURL, URL(string: link) != nil {
                        Button(PopoverQuickActionCopy.join) { MeetingLauncher.join(event) }.buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .readsSharedClock(clock)
    }
}

/// Root of the menu-bar popover: header, a Day / Week / Month switcher, and the
/// matching agenda content — all in one component.
struct PopoverRootView: View {
    @State private var accountAgenda = AccountAgendaModel.shared
    @State private var appState = AppState.shared
    @State private var recorder = RecordingService.shared
    @State private var mode: PopoverMode = {
        ProcessInfo.processInfo.environment["HALLE_DEBUG_POPOVER_MODE"]
            .flatMap(PopoverMode.init(rawValue:)) ?? .day
    }()
    @State private var selection = PopoverPeriodSelection()
    @State private var eventActionDay: Date?
    @State private var syncedPeriods = Set<String>()
    @State private var language = AppLanguageStore.shared

    private var cal: Calendar { var c = Calendar.current; c.timeZone = .current; return c }

    private var anchor: Date { selection.anchor }                        // reference date for week/month

    /// Week = a rolling 7-day window starting at the anchor's day (default today),
    /// so it shows the next 7 days rather than the calendar week's past days.
    private var weekInterval: DateInterval {
        let start = cal.startOfDay(for: anchor)
        return DateInterval(start: start, end: cal.date(byAdding: .day, value: 7, to: start)!)
    }
    private var visibleInterval: DateInterval {
        mode == .month ? TimelineBuilder.periodInterval(scope: .month, anchor: anchor) : weekInterval
    }

    @ViewBuilder var body: some View {
        if DebugFixtures.bypassSignIn || accountAgenda.account.map({ !$0.expired }) == true { signedInContent }
        else {
            VStack(alignment: .leading, spacing: 10) {
                Button(PublicUICopy.text("Sign in", "Iniciar sesión")) { WorkspaceWindowController.shared.show() }
                if recorder.isRecording {
                    Button(PopoverQuickActionCopy.stopRecording) { ScreenRecordingCenter.stopMeetingRecording() }
                }
            }.padding()
        }
    }

    private var signedInContent: some View {
        VStack(spacing: 0) {
            header
            Divider()
            quickActions
            Divider()
            modeBar
            Divider()
            if let error = appState.lastSyncError { syncError(error) }
            RecordingPromptBanner()
            content
                .frame(maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 460, height: 620)
        .environment(\.locale, language.locale)
        .id(language.language)
        .onChange(of: mode) { _, newMode in
            // Re-entering Month should present the current day, not the day that
            // happened to be selected when the tab was last left.
            if newMode == .month { goToToday() }
            syncVisiblePeriod()
        }
        .onChange(of: selection.anchor) { _, _ in syncVisiblePeriod() }
        .onReceive(NotificationCenter.default.publisher(for: .hallePopoverWillShow)) { _ in
            goToToday()
        }
    }

    private func openMeeting(_ event: UnifiedEvent) {
        NotificationCenter.default.post(name: .halleOpenMeeting, object: nil,
                                        userInfo: ["dedupKey": event.dedupKey])
    }

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            PopoverNextMeetingRow(events: appState.agenda, onSelect: openMeeting)
            HStack {
                if recorder.isRecording {
                    Label(recorder.currentSession?.eventTitle ?? PopoverQuickActionCopy.untitledRecording,
                          systemImage: "record.circle.fill")
                        .foregroundStyle(.red).lineLimit(1)
                    Spacer()
                    // ADR 0011 D3: a running screen clip is finalized before the
                    // audio stops, or the pipeline's copy of the session loses it.
                    Button(PopoverQuickActionCopy.stopRecording) { ScreenRecordingCenter.stopMeetingRecording() }
                } else {
                    // Starts the capture with `MeetingAudioPresentation.defaultSource`;
                    // the name is asked for afterwards in the floating panel,
                    // which does not take focus. The window this used to open
                    // is one item inside the menu beside it, where the source
                    // is visible and changeable before Start.
                    Button(PopoverQuickActionCopy.startRecording) { WorkspaceNavigation.startRecording() }
                    Menu {
                        Button(PopoverQuickActionCopy.recordingOptions) {
                            WorkspaceNavigation.showRecordingOptions()
                        }
                    } label: {
                        EmptyView()
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.visible)
                    .controlSize(.small).fixedSize()
                    .accessibilityLabel(PopoverQuickActionCopy.recordingOptions)
                    Spacer()
                }
            }.font(.caption)
            // Screen recording lives directly under the control that starts and
            // stops the meeting's audio: it is the same decision, one step later,
            // and the popover is the only surface reachable from inside a call
            // without hunting for a window.
            ScreenRecordingControl()
        }.padding(.horizontal, 14).padding(.vertical, 8)
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            PopoverClockLabel(isSyncing: appState.isSyncing)
            Spacer()
            SyncHealthButton()
            Button { SettingsWindowController.shared.show() } label: { Image(systemName: "gearshape") }
                .buttonStyle(.borderless).help(L10n.text("common.settings"))
                .accessibilityLabel(PublicUICopy.text("Settings", "Ajustes"))
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    // MARK: - Mode switcher + period nav

    private var modeBar: some View {
        VStack(spacing: 6) {
            Picker("", selection: $mode) {
                ForEach(PopoverMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()

            if mode != .day {
                HStack {
                    Button { shift(-1) } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(PublicUICopy.text("Previous period", "Período anterior"))
                    Spacer()
                    Text(periodLabel).font(.subheadline).fontWeight(.medium)
                    Spacer()
                    Button { shift(1) } label: { Image(systemName: "chevron.right") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(PublicUICopy.text("Next period", "Período siguiente"))
                }
                HStack {
                    Button(L10n.text("workspace.today")) { goToToday() }.buttonStyle(.link).font(.caption)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .day:
            VStack(alignment: .leading, spacing: 4) {
                let own = accountMeetings(on: .now)
                if !own.isEmpty {
                    ScrollView { accountRows(own) }.frame(maxHeight: appState.agenda.isEmpty ? .infinity : 110)
                }
                if own.isEmpty || !appState.agenda.isEmpty {
                    AgendaView(events: appState.agenda, hasAccounts: !appState.accounts.isEmpty, onSelect: openMeeting)
                }
            }
        case .week:
            weekView
        case .month:
            monthView
        }
    }

    private var weekView: some View {
        let days = TimelineBuilder.daySummaries(in: weekInterval, events: appState.agenda).map(\.day)
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(days, id: \.timeIntervalSince1970) { day in
                    let timeline = TimelineBuilder.build(events: appState.agenda, day: day)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(day, format: .dateTime.weekday(.wide).day().month(.abbreviated))
                                .font(.caption).fontWeight(.semibold)
                                .foregroundStyle(cal.isDateInToday(day) ? Color.accentColor : .secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        let own = accountMeetings(on: day)
                        accountRows(own)
                        if timeline.isEmpty && own.isEmpty {
                            Text("—").font(.caption).foregroundStyle(.tertiary).padding(.horizontal, 14)
                        } else {
                            ForEach(timeline.allDay + timeline.hourGroups.flatMap(\.events)) {
                                EventRowView(event: $0, onSelect: openMeeting)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 10)
        }
    }

    private var monthView: some View {
        let selectedDay = selection.selectedDay
        let dayTimeline = TimelineBuilder.build(events: appState.agenda, day: selectedDay)
        return VStack(spacing: 0) {
            MonthGridView(events: appState.agenda, anchor: anchor, selectedDay: $selection.selectedDay, accountMeetings: AccountMeeting.forSchedule(accountAgenda.cache.visible, alongside: appState.agenda)) { day in
                eventActionDay = day
            }.padding(.vertical, 8)
            Divider()
            HStack {
                Text(selectedDay, format: .dateTime.weekday(.wide).day().month(.wide))
                    .font(.subheadline).fontWeight(.medium)
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
            let own = accountMeetings(on: selectedDay)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if eventActionDay == selectedDay {
                        GoogleEventAgendaRow {
                            WorkspaceWindowController.shared.createGoogleEvent(on: selectedDay)
                        }
                    }
                    if dayTimeline.isEmpty && own.isEmpty {
                        Text(L10n.text("popover.noMeetings")).font(.callout).foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                    }
                    accountRows(own)
                    ForEach(dayTimeline.allDay + dayTimeline.hourGroups.flatMap(\.events)) {
                        EventRowView(event: $0, onSelect: openMeeting)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
            }
        }
    }

    private func accountMeetings(on day: Date) -> [AccountMeeting] {
        AccountMeeting.forSchedule(accountAgenda.cache.visible, alongside: appState.agenda).filter { $0.occurs(on: day, calendar: cal) }
    }

    private func accountRows(_ meetings: [AccountMeeting]) -> some View {
        ForEach(meetings) { meeting in
            Button { WorkspaceWindowController.shared.showAccountAgenda(meetingID: meeting.id) } label: {
                HStack {
                    Image(systemName: meeting.isCapture ? "waveform" : "calendar.badge.person.crop")
                        .accessibilityLabel(meeting.isCapture ? PublicUICopy.text("Recording", "Grabación") : PublicUICopy.text("Meeting", "Reunión"))
                    if let start = AccountMeeting.date(meeting.startAt) {
                        Text(start, format: .dateTime.hour().minute()).font(.caption.monospacedDigit())
                    }
                    Text(meeting.title).lineLimit(1)
                    Spacer()
                }.padding(.horizontal, 12).padding(.vertical, 3)
            }.buttonStyle(.plain)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Spacer()
            Button(PublicUICopy.text("Account calendar", "Calendario de la cuenta")) {
                WorkspaceWindowController.shared.showAccountAgenda()
            }.buttonStyle(.borderless).font(.caption)
            Button(L10n.text("common.workspace")) { WorkspaceWindowController.shared.show() }.buttonStyle(.borderless).font(.caption)
            Button(L10n.text("common.quit")) { NSApp.terminate(nil) }.buttonStyle(.borderless).font(.caption)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    // MARK: - Navigation

    private var periodLabel: String {
        if mode == .month { return anchor.formatted(.dateTime.month(.wide).year()) }
        let start = weekInterval.start
        let end = cal.date(byAdding: .day, value: 6, to: start)!
        return "\(start.formatted(.dateTime.day().month(.abbreviated))) – \(end.formatted(.dateTime.day().month(.abbreviated)))"
    }

    private func shift(_ direction: Int) {
        eventActionDay = nil
        if mode == .week { selection.shiftWeek(direction, calendar: cal) }
        else { selection.shiftMonth(direction, calendar: cal) }
    }

    private func goToToday() {
        eventActionDay = nil
        selection.resetToToday(calendar: cal)
    }

    private func syncVisiblePeriod() {
        guard mode != .day, !DebugFixtures.isActive else { return }
        let interval = visibleInterval
        let key = "\(mode.rawValue)|\(Int(interval.start.timeIntervalSince1970))"
        guard !syncedPeriods.contains(key) else { return }
        syncedPeriods.insert(key)
        Task { await SyncCoordinator.shared.syncRange(interval.start, interval.end) }
    }

    private func syncError(_ error: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(error).font(.caption).lineLimit(2)
            Spacer()
            Button(L10n.text("common.retry")) { Task { await SyncCoordinator.shared.syncAll() } }.controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Color.orange.opacity(0.08))
    }
}
