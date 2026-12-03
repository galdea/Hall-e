import Foundation

/// Pure reconciliation between the *desired* set of meeting reminders and what's
/// already scheduled/delivered. Deciding what to schedule and cancel is separated
/// from UNUserNotificationCenter so it can be unit-tested.
enum NotificationPlanner {
    enum ReminderState: String, Equatable {
        case scheduled, delivered, lateCatchUp, quietHours, disabled, permissionUnavailable
        case alreadyStarted, outsideHorizon, declined, cancelled, allDay, notScheduled, catchUpClaimed

        /// Shown in Settings → Notifications, next to the meeting it describes.
        var englishTitle: String {
            switch self {
            case .scheduled: "Reminder scheduled"
            case .delivered: "Reminder delivered"
            case .lateCatchUp: "Late reminder scheduled"
            case .quietHours: "Quiet hours"
            case .disabled: "Reminders turned off"
            case .permissionUnavailable: "Permission unavailable"
            case .alreadyStarted: "Reminder window passed"
            case .outsideHorizon: "Outside reminder window"
            case .declined: "Declined meeting"
            case .cancelled: "Meeting cancelled"
            case .allDay: "All-day event"
            case .notScheduled: "Reminder not scheduled"
            case .catchUpClaimed: "Catch-up requested; delivery unconfirmed"
            }
        }

        var spanishTitle: String {
            switch self {
            case .scheduled: "Recordatorio programado"
            case .delivered: "Recordatorio enviado"
            case .lateCatchUp: "Recordatorio tardío programado"
            case .quietHours: "Horario silencioso"
            case .disabled: "Recordatorios desactivados"
            case .permissionUnavailable: "Permiso no disponible"
            case .alreadyStarted: "Venció el plazo del recordatorio"
            case .outsideHorizon: "Fuera del plazo de recordatorio"
            case .declined: "Reunión rechazada"
            case .cancelled: "Reunión cancelada"
            case .allDay: "Todo el día"
            case .notScheduled: "Recordatorio no programado"
            case .catchUpClaimed: "Recuperación solicitada; envío sin confirmar"
            }
        }
    }

    struct ReminderDiagnostic: Equatable, Identifiable {
        let id: String
        let title: String
        let startTs: Date
        let state: ReminderState
        let detail: String
        /// When the pending reminder is set to fire, for the states that have
        /// one. `detail` spells the same thing out in English prose; this is the
        /// value a localised one-line summary can format itself.
        var fireAt: Date?
    }

    struct ReminderDiagnosticsSnapshot: Equatable {
        // Only `occurrences` is read today: the pane-wide summary these fields
        // fed was removed with the hero card's scheduler states, and whether
        // Settings should show it again is an open owner decision.
        let notificationsEnabled: Bool
        let authorization: String
        let alertsEnabled: Bool
        let soundsEnabled: Bool
        let pendingCount: Int
        let nextFireAt: Date?
        let occurrences: [ReminderDiagnostic]
    }

    struct DesiredNotification: Equatable {
        let identifier: String
        let dedupKey: String
        let startTs: Date
        let fireAt: Date
        let title: String
        let body: String
        let meetingURL: String?
        let htmlLink: String?
    }

    struct Plan: Equatable {
        var toSchedule: [DesiredNotification]
        var toCancelIdentifiers: [String]
    }

    struct PendingContent: Equatable {
        var title: String
        var body: String
        var meetingURL: String?
        var htmlLink: String?
        var leadMinutes: Int?
        var sound: String?
    }

    static func needsReplacement(_ pending: PendingContent, desired: DesiredNotification,
                                 leadMinutes: Int, sound: String) -> Bool {
        pending.title != desired.title || pending.body != desired.body
            || (pending.meetingURL ?? "") != (desired.meetingURL ?? "")
            || (pending.htmlLink ?? "") != (desired.htmlLink ?? "")
            || pending.leadMinutes != leadMinutes || pending.sound != sound
    }

    /// A pending one-shot request is current only while its scheduled fire date
    /// is in the future. macOS may return nil for `nextTriggerDate()` after it
    /// expires; in that case use the date persisted in the request payload.
    static func pendingRequestHasNotExpired(scheduledFireAt: Date?, nextTriggerDate: Date?, now: Date) -> Bool {
        guard let fireAt = scheduledFireAt ?? nextTriggerDate else { return false }
        return fireAt > now
    }

    /// The meeting card shows at most one reminder line, and only when a
    /// reminder is really pending: the card is on screen all day, and thirteen
    /// scheduler states ("Catch-up requested; delivery unconfirmed") are a
    /// Settings → Notifications matter, not something to read while joining a
    /// call. A meeting that already started is excluded — its card already says
    /// "Now", so a reminder time there only invites a second reading.
    static func heroReminderFireAt(state: ReminderState, fireAt: Date?, now: Date) -> Date? {
        guard state == .scheduled, let fireAt, fireAt > now else { return nil }
        return fireAt
    }

    struct HeroReminderLine: Equatable {
        let english: String
        let spanish: String
    }

    /// Both languages, so the caller picks with the app's own copy helper, and
    /// `time` is injected: the rule is then testable without UserDefaults, a
    /// locale or a time zone.
    static func heroReminderLine(state: ReminderState, fireAt: Date?, now: Date,
                                 time: (Date) -> String) -> HeroReminderLine? {
        guard let fire = heroReminderFireAt(state: state, fireAt: fireAt, now: now) else { return nil }
        // "a las 1:30" would be wrong for one o'clock, and the agreement is not
        // worth a special case on a card: the colon form reads the same for any
        // hour and in either clock format.
        return HeroReminderLine(english: "Reminder at \(time(fire))",
                                spanish: "Recordatorio: \(time(fire))")
    }

    static func diagnosticState(for status: NotificationStatus?) -> ReminderState? {
        switch status {
        case .delivered: .delivered
        case .catchUpClaimed: .catchUpClaimed
        default: nil
        }
    }

    static func occurrence(from identifier: String) -> (key: String, start: Date)? {
        guard identifier.hasPrefix("mtg|"), !identifier.hasSuffix("|snooze"),
              let split = identifier.lastIndex(of: "|"),
              let epoch = Double(identifier[identifier.index(after: split)...]) else { return nil }
        return (String(identifier[identifier.index(identifier.startIndex, offsetBy: 4)..<split]),
                Date(timeIntervalSince1970: epoch))
    }

    static func snoozableOccurrences(from events: [UnifiedEvent], now: Date, showDeclined: Bool) -> Set<String> {
        Set(events.filter {
            !$0.isAllDay && $0.status != "cancelled" && $0.endTs > now
                && (showDeclined || $0.effectiveResponse != "declined")
        }.map { identifier(dedupKey: $0.dedupKey, startTs: $0.startTs) })
    }

    /// Notification identifier is stable per (meeting, start) so a rescheduled
    /// meeting (new start) replaces the old pending request.
    static func identifier(dedupKey: String, startTs: Date) -> String {
        "mtg|\(dedupKey)|\(Int(startTs.timeIntervalSince1970))"
    }

    /// Build the desired reminder set from unified events.
    static func desired(from events: [UnifiedEvent], now: Date, leadMinutes: Int,
                        showDeclined: Bool, accountLabel: (UnifiedEvent) -> String?,
                        catchUpMinutes: Int = 10) -> [DesiredNotification] {
        let lead = TimeInterval(leadMinutes * 60)
        return events.compactMap { e in
            guard !e.isAllDay, e.status != "cancelled" else { return nil }
            guard showDeclined || e.effectiveResponse != "declined" else { return nil }
            guard e.endTs > now else { return nil }
            guard e.startTs > now || now.timeIntervalSince(e.startTs) <= TimeInterval(catchUpMinutes * 60) else { return nil }
            // Only remind for the near horizon (today + tomorrow).
            guard e.startTs.timeIntervalSince(now) < 48 * 3600 else { return nil }

            let fireAt = max(e.startTs.addingTimeInterval(-lead), now.addingTimeInterval(1))
            let time = e.startTs.formatted(date: .omitted, time: .shortened)
            var parts = [NotificationCopy.startsAt(time)]
            if let project = e.projectId { parts.append(NotificationCopy.project(project)) }
            if e.meetingURL != nil { parts.append(NotificationCopy.hasMeetingLink) }
            if let label = accountLabel(e) { parts.append(NotificationCopy.viaAccount(label)) }
            return DesiredNotification(
                identifier: identifier(dedupKey: e.dedupKey, startTs: e.startTs),
                dedupKey: e.dedupKey, startTs: e.startTs, fireAt: fireAt,
                title: e.title, body: parts.joined(separator: " · "),
                meetingURL: e.meetingURL, htmlLink: e.htmlLink)
        }
    }

    static func snoozeFireAt(now: Date, event: UnifiedEvent?, showDeclined: Bool,
                             quiet: (Date) -> Bool, minutes: Int = 5) -> Date? {
        guard let event, !event.isAllDay, event.status != "cancelled",
              showDeclined || event.effectiveResponse != "declined", event.endTs > now else { return nil }
        let fireAt = now.addingTimeInterval(TimeInterval(minutes * 60))
        guard fireAt < event.endTs, !quiet(fireAt) else { return nil }
        return fireAt
    }

    static func isMorningActivity(_ date: Date, calendar: Calendar = .current) -> Bool {
        let hour = calendar.component(.hour, from: date)
        return (4..<12).contains(hour)
    }

    static func localDayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func shouldSendMorningAgenda(enabled: Bool, lastSentDay: String?, activityAt: Date,
                                        now: Date, calendar: Calendar = .current) -> Bool {
        enabled && isMorningActivity(activityAt, calendar: calendar)
            && isMorningActivity(now, calendar: calendar)
            && localDayKey(activityAt, calendar: calendar) == localDayKey(now, calendar: calendar)
            && lastSentDay != localDayKey(activityAt, calendar: calendar)
    }

    static func morningAgendaEvents(_ events: [UnifiedEvent], on day: Date,
                                    showDeclined: Bool, calendar: Calendar = .current) -> [UnifiedEvent] {
        let dayStart = calendar.startOfDay(for: day)
        let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(24 * 60 * 60)
        return events.filter { event in
            guard event.status != "cancelled", showDeclined || event.effectiveResponse != "declined" else { return false }
            if event.isAllDay { return event.startTs < nextDay && event.endTs > dayStart }
            return calendar.isDate(event.startTs, inSameDayAs: day)
        }.sorted { lhs, rhs in
            if lhs.isAllDay != rhs.isAllDay { return lhs.isAllDay }
            return lhs.startTs < rhs.startTs
        }
    }

    /// Diff desired vs currently pending vs the delivered ledger.
    /// - pendingIdentifiers: identifiers already scheduled with the system.
    /// - deliveredKeys: (dedupKey, startEpoch) already delivered — never re-schedule.
    static func plan(desired: [DesiredNotification],
                     pendingIdentifiers: Set<String>,
                     deliveredKeys: Set<String>) -> Plan {
        let desiredIds = Set(desired.map(\.identifier))

        // Cancel anything pending that's no longer desired (cancelled/declined/moved).
        let toCancel = pendingIdentifiers.subtracting(desiredIds)

        // Schedule desired items that aren't pending and haven't already fired.
        let toSchedule = desired.filter { d in
            let ledgerKey = "\(d.dedupKey)|\(Int(d.startTs.timeIntervalSince1970))"
            return !pendingIdentifiers.contains(d.identifier) && !deliveredKeys.contains(ledgerKey)
        }

        return Plan(toSchedule: toSchedule, toCancelIdentifiers: Array(toCancel).sorted())
    }

    static func ledgerKey(dedupKey: String, startTs: Date) -> String {
        "\(dedupKey)|\(Int(startTs.timeIntervalSince1970))"
    }

    /// Only explicit delivery is durable evidence that a reminder was shown.
    /// A pending request can disappear from Notification Center without firing
    /// (for example across sleep/wake), so a stale pending ledger row must be
    /// eligible for reconciliation to schedule again.
    static func ledgerStatusSuppressesReminder(_ status: NotificationStatus) -> Bool {
        status == .delivered || status == .catchUpClaimed
    }
}
