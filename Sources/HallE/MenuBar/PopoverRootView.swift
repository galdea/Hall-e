import SwiftUI

enum PopoverMode: String, CaseIterable, Identifiable {
    case day, week, month
    var id: String { rawValue }
    var label: String { L10n.text("popover.\(rawValue)") }
}

/// Which period the week/month tabs point at. Imba-Context lives in the menu bar for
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

    // One rule keeps the three tabs coherent: `anchor` is always inside
    // `selectedDay`. Day shows that day, Week the seven days starting on it,
    // Month the month it belongs to — so switching tabs never jumps somewhere
    // the previous tab was not showing.

    /// A day picked in the month grid. A cell outside the shown month moves
    /// the grid to its month.
    mutating func select(_ day: Date, calendar: Calendar = .current) {
        let start = calendar.startOfDay(for: day)
        selectedDay = start
        if !calendar.isDate(anchor, inSameDayAs: start) { anchor = start }
    }

    mutating func shiftDay(_ direction: Int, calendar: Calendar = .current) {
        guard let shifted = calendar.date(byAdding: .day, value: direction, to: selectedDay) else { return }
        select(shifted, calendar: calendar)
    }

    mutating func shiftMonth(_ direction: Int, calendar: Calendar = .current) {
        guard let shifted = calendar.date(byAdding: .month, value: direction, to: anchor) else { return }
        // Land on the month's first day: the previously selected day number may
        // not exist in the new month, and it is never "current" there anyway.
        selectedDay = calendar.date(from: calendar.dateComponents([.year, .month], from: shifted))
            ?? calendar.startOfDay(for: shifted)
        anchor = selectedDay
    }

    mutating func shiftWeek(_ direction: Int, calendar: Calendar = .current) {
        guard let shifted = calendar.date(byAdding: .day, value: 7 * direction, to: anchor) else { return }
        anchor = shifted
        selectedDay = calendar.startOfDay(for: shifted)
    }
}

// The pieces of the popover that follow the clock are their own views, so a
// tick re-renders the date, the focus block and the list — not the root, its
// segmented control and the screen-recording control.

private struct PopoverDateLabel: View {
    @State private var clock = SharedClock.shared

    var body: some View {
        // Secondary on purpose: the period bar below already carries a headline
        // ("Today", or the date of another day), and two bold dates competed.
        Text(clock.now, format: .dateTime.weekday(.wide).day().month(.wide))
            .font(.subheadline.weight(.medium)).foregroundStyle(Grafito.muted)
            .readsSharedClock(clock)
    }
}

/// The block at the top of the popover: the meeting that matters right now and
/// the one thing to do about it. One prominent control per state
/// (`PopoverFocusState`), and the meeting is always
/// `WorkspaceNavigation.nextMeeting` — the same rule the status menu uses.
private struct PopoverFocusBlock: View {
    let events: [UnifiedEvent]
    let onSelect: (UnifiedEvent) -> Void
    @State private var clock = SharedClock.shared
    @State private var recorder = RecordingService.shared

    var body: some View {
        let now = clock.now
        let focus = WorkspaceNavigation.nextMeeting(in: events, now: now)
        let state = PopoverFocusState.resolve(focus: focus, now: now, isRecording: recorder.isRecording,
                                              recordingKey: recorder.currentSession?.eventDedupKey)
        VStack(alignment: .leading, spacing: 8) {
            switch state {
            case .idle:
                HStack(spacing: 8) {
                    // Starts the capture with `MeetingAudioPresentation.defaultSource`;
                    // the name is asked for afterwards in the floating panel,
                    // which does not take focus.
                    Button { WorkspaceNavigation.startRecording() } label: {
                        Label(PopoverQuickActionCopy.recordMeeting, systemImage: "record.circle")
                    }.buttonStyle(.borderedProminent)
                    Spacer(minLength: 0)
                }
                // *Under* the buttons, never above them: a meeting's name right
                // over "Start recording" reads as "record this meeting", and
                // this button starts an untitled recording (slice 1 §8).
                if let focus { nextMeetingLine(focus, now: now) }
            case .meetingReady:
                if let focus {
                    meetingText(focus, now: now)
                    HStack(spacing: 8) {
                        Button { Features.current.startRecording(for: focus) } label: {
                            Label(PopoverQuickActionCopy.recordMeeting, systemImage: "record.circle")
                        }.buttonStyle(.borderedProminent)
                        joinButton(focus)
                        Spacer(minLength: 0)
                    }
                }
            case .recordingFocus:
                recordingLine
                HStack(spacing: 8) {
                    stopButton
                    if let focus { joinButton(focus) }
                    Spacer(minLength: 0)
                }
            case .recordingOther:
                // Two subjects, each with its own control beside it: Stop
                // belongs to the recording, Join to the meeting. Both used to
                // sit in one row under the meeting's name.
                recordingLine
                HStack(spacing: 8) { stopButton; Spacer(minLength: 0) }
                if let focus {
                    HStack(alignment: .center, spacing: 8) {
                        meetingText(focus, now: now, compact: true)
                        joinButton(focus)
                    }
                }
            case .recordingOnly:
                recordingLine
                HStack(spacing: 8) { stopButton; Spacer(minLength: 0) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .readsSharedClock(clock)
    }

    private func meetingText(_ event: UnifiedEvent, now: Date, compact: Bool = false) -> some View {
        Button { onSelect(event) } label: { MeetingHeroCard(event: event, now: now, compact: compact) }
            .buttonStyle(.plain)
    }

    /// State A: there is a next meeting, just not yet. One line that opens it —
    /// the time in primary, because "what is next" is half of what the popover
    /// is opened for. Its Join and Record stay on its row in the list below.
    private func nextMeetingLine(_ event: UnifiedEvent, now: Date) -> some View {
        let when = CalendarFormat.nextMeetingWhen(event.startTs, now: now, calendar: .current,
                                                  locale: AppLanguageStore.shared.locale)
        return Button { onSelect(event) } label: {
            (Text(PopoverQuickActionCopy.nextMeeting + " · ").foregroundStyle(Grafito.muted)
             + Text(when).foregroundStyle(Grafito.text)
             + Text(" · " + event.title).foregroundStyle(Grafito.muted))
                .font(.callout).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([PopoverQuickActionCopy.nextMeeting, when, event.title].joined(separator: ", "))
    }

    @ViewBuilder private func joinButton(_ event: UnifiedEvent) -> some View {
        if let link = event.meetingURL, URL(string: link) != nil {
            Button { MeetingLauncher.join(event) } label: {
                Label(PopoverQuickActionCopy.join, systemImage: "video.fill")
            }
        }
    }

    /// The recording and, right under it, its health (microphone, Mac audio,
    /// any notice): plain caption lines here, not a tinted band between the
    /// period title and its list.
    @ViewBuilder private var recordingLine: some View {
        recordingTitle
        // One click starts a recording now, so the reminder the removed alert
        // carried is said here, beside the recording it is about.
        Text(RecordingConsentCopy.tellEveryoneNow).font(.caption).foregroundStyle(Grafito.muted)
        RecordingPromptBanner(inline: true)
    }

    private var recordingTitle: some View {
        HStack(spacing: 6) {
            Image(systemName: "record.circle.fill").foregroundStyle(.red).accessibilityHidden(true)
            // The label is on the title alone, so the combined element still
            // reads the elapsed time after it.
            Text(recorder.currentSession?.eventTitle ?? PopoverQuickActionCopy.untitledRecording)
                .font(.title3.weight(.semibold)).lineLimit(1)
                .accessibilityLabel(StatusMenuCopy.recordingInProgress(recorder.currentSession?.eventTitle))
            Spacer(minLength: 6)
            RecordingElapsedText()
        }
        .accessibilityElement(children: .combine)
    }

    /// ADR 0011 D3: a running screen clip is finalized before the audio stops,
    /// or the pipeline's copy of the session loses it — hence the center.
    /// The popover's only audio Stop: the notice lines under the recording no
    /// longer carry one of their own.
    private var stopButton: some View {
        Button { ScreenRecordingCenter.stopMeetingRecording() } label: {
            Label(PopoverQuickActionCopy.stopRecording, systemImage: "stop.fill")
        }
        .buttonStyle(.borderedProminent).tint(.red)
    }
}

/// Its own view: the recorder's elapsed time changes every second, and only
/// these digits should re-render for it.
private struct RecordingElapsedText: View {
    @State private var recorder = RecordingService.shared

    var body: some View {
        Text(recorder.elapsed.formattedDuration).font(.callout.monospacedDigit()).foregroundStyle(Grafito.muted)
    }
}

/// Title of the period on the left, the one navigator on the right — the same
/// row in Day, Week and Month, so switching tabs moves nothing.
private struct PopoverPeriodBar: View {
    let mode: PopoverMode
    @Binding var selection: PopoverPeriodSelection
    let calendar: Calendar
    @State private var clock = SharedClock.shared

    var body: some View {
        let locale = AppLanguageStore.shared.locale
        let now = clock.now
        HStack {
            Text(title(now: now, locale: locale)).font(Atlas.font(14, .medium)).lineLimit(1)
            Spacer()
            PeriodNavigator(previousLabel: label(previous: true), nextLabel: label(previous: false),
                            onPrevious: { shift(-1) },
                            onToday: { selection.resetToToday(calendar: calendar) },
                            onNext: { shift(1) },
                            isOnToday: calendar.isDate(selection.selectedDay, inSameDayAs: now)
                                && calendar.isDate(selection.anchor, inSameDayAs: now))
        }
        .readsSharedClock(clock)
    }

    private func title(now: Date, locale: Locale) -> String {
        switch mode {
        case .day: CalendarFormat.dayTitle(selection.selectedDay, now: now, calendar: calendar, locale: locale)
        case .week: CalendarFormat.weekTitle(start: selection.anchor, calendar: calendar, locale: locale)
        case .month: CalendarFormat.monthTitle(selection.anchor, locale: locale)
        }
    }

    private func label(previous: Bool) -> String {
        switch mode {
        case .day: previous ? PublicUICopy.text("Previous day", "Día anterior") : PublicUICopy.text("Next day", "Día siguiente")
        case .week: previous ? PublicUICopy.text("Previous week", "Semana anterior") : PublicUICopy.text("Next week", "Semana siguiente")
        case .month: previous ? PublicUICopy.text("Previous month", "Mes anterior") : PublicUICopy.text("Next month", "Mes siguiente")
        }
    }

    private func shift(_ direction: Int) {
        switch mode {
        case .day: selection.shiftDay(direction, calendar: calendar)
        case .week: selection.shiftWeek(direction, calendar: calendar)
        case .month: selection.shiftMonth(direction, calendar: calendar)
        }
    }
}

/// Day, Week or Month for the selected period.
private struct PopoverPeriodContent: View {
    let mode: PopoverMode
    @Binding var selection: PopoverPeriodSelection
    let calendar: Calendar
    let events: [UnifiedEvent]
    /// Already filtered with `AccountMeeting.forSchedule`.
    let accountMeetings: [AccountMeeting]
    let hasAccounts: Bool
    let onSelect: (UnifiedEvent) -> Void
    @State private var clock = SharedClock.shared
    @State private var recorder = RecordingService.shared

    /// The row of the meeting the focus block is already offering Join and
    /// Record/Stop for draws neither (`EventRowView.suppressesActions`).
    private func suppressedKey(now: Date) -> String? {
        let focus = WorkspaceNavigation.nextMeeting(in: events, now: now)
        let state = PopoverFocusState.resolve(focus: focus, now: now, isRecording: recorder.isRecording,
                                              recordingKey: recorder.currentSession?.eventDedupKey)
        return state.showsFocusMeetingActions ? focus?.dedupKey : nil
    }

    var body: some View {
        let now = clock.now
        let suppressed = suppressedKey(now: now)
        Group {
            switch mode {
            case .day:
                AgendaView(events: events, hasAccounts: hasAccounts,
                           day: calendar.isDate(selection.selectedDay, inSameDayAs: now) ? nil : selection.selectedDay,
                           accountMeetings: meetings(on: selection.selectedDay),
                           suppressedKey: suppressed, compactEmpty: true, onSelect: onSelect)
            case .week:
                week(now: now, suppressed: suppressed)
            case .month:
                month(now: now, suppressed: suppressed)
            }
        }
        .readsSharedClock(clock)
    }

    private func meetings(on day: Date) -> [AccountMeeting] {
        accountMeetings.filter { $0.occurs(on: day, calendar: calendar) }
    }

    /// The same list in Day, Week and under the month grid: today reads
    /// "what is left, then *Earlier today*"; every other day is chronological.
    /// Week used to keep today in one run, so the same day came in two orders
    /// depending on the tab.
    private func list(for day: Date, now: Date) -> AgendaDayList {
        AgendaDayList.make(timeline: TimelineBuilder.build(events: events, day: day, now: now),
                           accountMeetings: meetings(on: day),
                           isToday: calendar.isDate(day, inSameDayAs: now), now: now)
    }

    /// A rolling seven days from the selected day, not the calendar week: the
    /// days already gone are the ones nobody opens a menu-bar calendar for.
    private func week(now: Date, suppressed: String?) -> some View {
        let start = calendar.startOfDay(for: selection.anchor)
        let days = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
        let locale = AppLanguageStore.shared.locale
        let groups = PopoverWeekGroup.make(days: days) { list(for: $0, now: now).isEmpty }
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(groups) { group in
                    if group.isEmpty {
                        HStack {
                            Text(CalendarFormat.weekDayHeader(group.first, now: now, calendar: calendar, locale: locale)
                                 + (group.days.count > 1
                                    ? " – " + CalendarFormat.weekDayHeader(group.last, now: now, calendar: calendar, locale: locale) : ""))
                                .font(Atlas.font(12.5)).foregroundStyle(Atlas.faint).lineLimit(1)
                            Spacer()
                            Text(CalendarCopy.noMeetings).font(Atlas.font(12)).foregroundStyle(Atlas.faint)
                        }
                        .padding(.horizontal, 10)
                        .accessibilityElement(children: .combine)
                    } else {
                        let day = group.first
                        let isToday = calendar.isDate(day, inSameDayAs: now)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(CalendarFormat.weekDayHeader(day, now: now, calendar: calendar, locale: locale))
                                .font(Atlas.font(12.5, .medium))
                                // Explicit colors avoid macOS popover vibrancy darkening over white windows.
                                .foregroundStyle(isToday ? Atlas.accentText : Atlas.dim)
                                .padding(.horizontal, 10)
                            DayAgendaRows(list: list(for: day, now: now), suppressedKey: suppressed, onSelect: onSelect)
                        }
                    }
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
        }
    }

    private func month(now: Date, suppressed: String?) -> some View {
        let day = selection.selectedDay
        let dayList = list(for: day, now: now)
        return VStack(spacing: 0) {
            MonthGridView(events: events, anchor: selection.anchor,
                          selectedDay: Binding(get: { selection.selectedDay },
                                               set: { selection.select($0, calendar: calendar) }),
                          accountMeetings: accountMeetings)
                .padding(.top, 2)
            SelectedDayHeader(day: day) { WorkspaceWindowController.shared.createGoogleEvent(on: $0) }
            ScrollView {
                if dayList.isEmpty {
                    Text(CalendarCopy.noMeetings).font(.callout).foregroundStyle(Grafito.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.top, 4)
                } else {
                    DayAgendaRows(list: dayList, suppressedKey: suppressed, onSelect: onSelect)
                        .padding(.horizontal, 4).padding(.bottom, 8)
                }
            }
        }
    }
}

/// The week list, with each run of empty days folded into one line.
struct PopoverWeekGroup: Identifiable, Equatable {
    var days: [Date]
    var isEmpty: Bool
    var id: Date { days[0] }
    var first: Date { days[0] }
    var last: Date { days[days.count - 1] }

    static func make(days: [Date], isEmpty: (Date) -> Bool) -> [PopoverWeekGroup] {
        var groups: [PopoverWeekGroup] = []
        for day in days {
            let empty = isEmpty(day)
            if empty, let last = groups.last, last.isEmpty { groups[groups.count - 1].days.append(day) }
            else { groups.append(PopoverWeekGroup(days: [day], isEmpty: empty)) }
        }
        return groups
    }
}

/// Root of the menu-bar popover, top to bottom: the date, one focus block with
/// one prominent action, the screen control, then the calendar — a segmented
/// Day / Week / Month, one title-and-navigator row, and the list.
struct PopoverRootView: View {
    @State private var accountAgenda = AccountAgendaModel.shared
    @State private var appState = AppState.shared
    @State private var recorder = RecordingService.shared
    @State private var mode: PopoverMode
    @State private var selection: PopoverPeriodSelection
    @State private var syncThrottle = RangeSyncThrottle()
    @State private var language = AppLanguageStore.shared
    /// Render seam for the snapshot harness: an agenda to draw instead of the
    /// live one, so states the fixtures never produce (an empty day, a busy
    /// day) can be looked at. Always `nil` in the app.
    private let agendaOverride: [UnifiedEvent]?

    init(mode: PopoverMode? = nil, selection: PopoverPeriodSelection? = nil, agenda: [UnifiedEvent]? = nil) {
        _mode = State(initialValue: mode
            ?? ProcessInfo.processInfo.environment["HALLE_DEBUG_POPOVER_MODE"].flatMap(PopoverMode.init(rawValue:))
            ?? .day)
        _selection = State(initialValue: selection ?? PopoverPeriodSelection())
        agendaOverride = agenda
    }

    private var cal: Calendar { var c = Calendar.current; c.timeZone = .current; return c }
    private var agenda: [UnifiedEvent] { agendaOverride ?? appState.agenda }

    @ViewBuilder var body: some View {
        if DebugFixtures.bypassSignIn || accountAgenda.account.map({ !$0.expired }) == true { signedInContent }
        else {
            VStack(alignment: .leading, spacing: 10) {
                Button(PublicUICopy.text("Sign in", "Iniciar sesión")) { WorkspaceWindowController.shared.show() }
                    .buttonStyle(.borderedProminent)
                if recorder.isRecording {
                    Button(PopoverQuickActionCopy.stopRecording) { ScreenRecordingCenter.stopMeetingRecording() }
                }
            }
            .padding()
            .background(Grafito.background.ignoresSafeArea())
            .foregroundStyle(Grafito.text)
            .tint(Grafito.prominentBlue)
        }
    }

    private var signedInContent: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                VStack(alignment: .leading, spacing: 10) {
                    PopoverFocusBlock(events: agenda, onSelect: openMeeting)
                    // Screen recording lives directly under the control that starts
                    // and stops the meeting's audio: it is the same decision, one
                    // step later, and the popover is the only surface reachable
                    // from inside a call without hunting for a window.
                    if recorder.isRecording || ScreenRecordingCenter.shared.showsInBanner {
                        ScreenRecordingControl()
                    }
                }
                .padding(.horizontal, 14).padding(.bottom, 12)
            }
            .background(Atlas.top)
            AtlasHairline()
            VStack(spacing: 8) {
                // Day, Week and Month switch the list below. Workspace sits beside
                // them as a fourth tab in the accent colour because it is a
                // different thing: it opens the big window with the project map.
                HStack(spacing: 8) {
                    AtlasSegmented(options: PopoverMode.allCases, selection: $mode) { $0.label }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(PublicUICopy.text("View", "Vista"))
                    Spacer(minLength: 0)
                    Button { WorkspaceWindowController.shared.show() } label: {
                        HStack(spacing: 5) {
                            Text(L10n.text("common.workspace"))
                            Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold))
                        }
                    }
                    .buttonStyle(AtlasButtonStyle(kind: .accent))
                    .help(PublicUICopy.text("Open your projects map", "Abrir el mapa de tus proyectos"))
                }
                PopoverPeriodBar(mode: mode, selection: $selection, calendar: cal)
            }
            .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 6)
            if let error = appState.lastSyncError { syncError(error) }
            PopoverPeriodContent(mode: mode, selection: $selection, calendar: cal, events: agenda,
                                 accountMeetings: AccountMeeting.forSchedule(accountAgenda.cache.visible, alongside: agenda),
                                 hasAccounts: !appState.accounts.isEmpty, onSelect: openMeeting)
                .frame(maxHeight: .infinity)
                // The lists scroll. A row cut hard by the footer read as a
                // broken layout; fading the last few points says "more below"
                // directly against opaque `Grafito.background`.
                .mask(ScrollEdgeFade())
            if (accountAgenda.account != nil && accountAgenda.features.mcpOAuth) || DebugFixtures.isActive {
                AtlasHairline()
            }
            MCPClientStrip(placement: .calendar)
                .padding(.horizontal, 14)
                .padding(.vertical, ((accountAgenda.account != nil && accountAgenda.features.mcpOAuth) || DebugFixtures.isActive) ? 8 : 0)
        }
        .frame(width: 460, height: 620)
        .background(Atlas.background.ignoresSafeArea())
        .foregroundStyle(Grafito.text)
        .tint(Grafito.prominentBlue)
        .environment(\.locale, language.locale)
        .id(language.language)
        // Switching tabs keeps the selected day: Month used to throw it away.
        .onChange(of: mode) { _, _ in syncVisiblePeriod() }
        .onChange(of: selection) { _, _ in syncVisiblePeriod() }
        .onReceive(NotificationCenter.default.publisher(for: .hallePopoverWillShow)) { _ in
            // Imba-Context stays up for days: every opening starts on today. A period
            // visited earlier syncs again once its last sync is old enough
            // (`RangeSyncThrottle`) — not on every opening.
            selection.resetToToday(calendar: cal)
            syncVisiblePeriod()
        }
    }

    private func openMeeting(_ event: UnifiedEvent) {
        NotificationCenter.default.post(name: .halleOpenMeeting, object: nil,
                                        userInfo: ["dedupKey": event.dedupKey])
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            PopoverDateLabel()
            Spacer()
            // The one sync indicator: progress, failure and retry all live here.
            SyncHealthButton()
            // What is not about today's meetings lives here, out of the way:
            // one glyph instead of a footer of three text buttons.
            Menu {
                Button(StatusMenuCopy.settings) { SettingsWindowController.shared.show() }
                Divider()
                Button(StatusMenuCopy.quit) { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "gearshape").foregroundStyle(Grafito.muted)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(PopoverQuickActionCopy.moreMenu)
            .accessibilityLabel(PopoverQuickActionCopy.moreMenu)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    // MARK: - Sync

    /// The period on screen, when it is not simply today (which the regular
    /// sync already covers).
    private var visibleInterval: DateInterval? {
        switch mode {
        case .day:
            guard !cal.isDateInToday(selection.selectedDay) else { return nil }
            return cal.dateInterval(of: .day, for: selection.selectedDay)
        case .week:
            let start = cal.startOfDay(for: selection.anchor)
            return cal.date(byAdding: .day, value: 7, to: start).map { DateInterval(start: start, end: $0) }
        case .month:
            return TimelineBuilder.periodInterval(scope: .month, anchor: selection.anchor)
        }
    }

    private func syncVisiblePeriod() {
        guard !DebugFixtures.isActive, let interval = visibleInterval else { return }
        let key = "\(mode.rawValue)|\(Int(interval.start.timeIntervalSince1970))"
        guard syncThrottle.shouldSync(key, now: Date()) else { return }
        Task { await SyncCoordinator.shared.syncRange(interval.start, interval.end) }
    }

    /// Only the detail of the failure: the icon and the retry are the header's
    /// `SyncHealthButton`, not a second copy of them here.
    private func syncError(_ error: String) -> some View {
        Text(error).font(.caption).foregroundStyle(Grafito.error).lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 6)
    }
}

/// Opaque everywhere except the last few points, which fade out. Used as a
/// mask over a scrolling list that ends against other content.
private struct ScrollEdgeFade: View {
    var body: some View {
        VStack(spacing: 0) {
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 22)
        }
    }
}
