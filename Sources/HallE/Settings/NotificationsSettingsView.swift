import SwiftUI
import UserNotifications
import AppKit

/// This pane is where Hall-e asks macOS for notification permission, and the
/// only place that does. Launch, syncs and timers adopt whatever macOS already
/// decided (see `NotificationScheduler.adoptExistingAuthorization`), so a quiet
/// launch — a login item in particular — never raises the system dialog.
///
/// "Enable meeting notifications" is on out of the box, so a new user's first
/// prompt comes from the "Allow Notifications" button below, which appears
/// exactly while the decision is still `.notDetermined`. Until then reminders
/// are planned but nothing is scheduled, and the pane says so.
struct NotificationsSettingsView: View {
    @State private var enabled = AppPreferences.notificationsEnabled
    @State private var lead = AppPreferences.notificationLeadMinutes
    @State private var quietStart = AppPreferences.quietHoursStart
    @State private var quietEnd = AppPreferences.quietHoursEnd
    @State private var sound = AppPreferences.meetingReminderSound
    @State private var morningEnabled = AppPreferences.morningAgendaEnabled
    @State private var authorizationStatus: UNAuthorizationStatus?
    @State private var alertSetting: UNNotificationSetting?
    @State private var soundSetting: UNNotificationSetting?
    @State private var permissionMessage: String?
    @State private var testNotificationGeneration = 0
    @State private var appState = AppState.shared
    /// Per-meeting reminder states used to be spelled out on the agenda's hero
    /// card, all day, for one meeting. They belong here, where someone goes when
    /// a reminder did not arrive.
    @State private var upcomingReminders: [NotificationPlanner.ReminderDiagnostic] = []
    var body: some View {
        Form {
            Section("Meeting reminders") {
                Toggle("Enable meeting notifications", isOn: $enabled).onChange(of: enabled) { _, value in
                    AppPreferences.notificationsEnabled = value
                    if value { Task { await requestPermission() } }
                    Task { await reconcileReminders() }
                }
                Picker("Meeting alert", selection: $lead) {
                    ForEach([0, 1, 5, 10, 15, 30], id: \.self) { value in
                        Text(value == 0 ? "At start" : "\(value) minutes before").tag(value)
                    }
                    if ![0, 1, 5, 10, 15, 30].contains(lead) { Text("Custom · \(lead) minutes").tag(lead) }
                }.onChange(of: lead) { _, value in saveLead(value) }
                Stepper("Custom minutes: \(lead)", value: $lead, in: 0...60, step: 1)
                    .onChange(of: lead) { _, value in saveLead(value) }
                Picker("Reminder sound", selection: $sound) {
                    ForEach(MeetingReminderSound.allCases) { Text($0.title).tag($0) }
                }.onChange(of: sound) { _, value in
                    AppPreferences.meetingReminderSound = value
                    Task { await reconcileReminders() }
                }
                Button("Preview sound") { sound.preview() }.disabled(sound == .silent)
                LabeledContent("System permission", value: statusText)
                LabeledContent("Alerts", value: alertStatusText)
                LabeledContent("Sound", value: soundStatusText)
                switch authorizationStatus {
                case .authorized?, .provisional?:
                    Button("Send Test Notification") { Task { await sendTestNotification() } }
                case .notDetermined?, nil:
                    Text("Hall-e has not asked macOS yet, so no reminder can appear. Choose Allow Notifications to ask now.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Allow Notifications") { Task { await requestPermission() } }
                default:
                    Text("Enable Allow Notifications for Hall-e in System Settings, then return here.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Open Hall-e Notification Settings…") { SystemSettingsOpener.openNotificationSettings() }
                }
                if let permissionMessage { Text(permissionMessage).font(.caption).foregroundStyle(.secondary) }
                ForEach(upcomingReminders) { reminder in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(reminder.startTs.formatted(date: .omitted, time: .shortened)) · \(reminder.title)")
                            .font(.caption.weight(.medium)).lineLimit(1)
                        Text(PublicUICopy.text(reminder.state.englishTitle, reminder.state.spanishTitle)
                             + " · " + reminder.detail)
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Section("Quiet hours") {
                Picker("From", selection: $quietStart) { ForEach(0..<24) { Text(hour($0)).tag($0) } }.onChange(of: quietStart) { _, value in AppPreferences.quietHoursStart = value; Task { await reconcileReminders() } }
                Picker("Until", selection: $quietEnd) { ForEach(0..<24) { Text(hour($0)).tag($0) } }.onChange(of: quietEnd) { _, value in AppPreferences.quietHoursEnd = value; Task { await reconcileReminders() } }
                Text("Hall-e will not schedule alerts whose delivery time falls inside quiet hours.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Morning agenda") {
                Toggle("Send a daily agenda", isOn: $morningEnabled).onChange(of: morningEnabled) { _, value in
                    AppPreferences.morningAgendaEnabled = value
                    NotificationScheduler.shared.morningAgendaPreferenceChanged()
                    if value { Task { await NotificationScheduler.shared.requestAuthorizationIfNeeded(); await refreshStatus() } }
                }
                Text("When enabled, Hall-e sends one brief after your first mouse activity between 4:00 a.m. and noon local time. macOS Focus still applies. The alert previews a few meetings; choose Open Today for the full agenda.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Actions") { Label("Join, open agenda, prepare note, and snooze are available from supported notifications.", systemImage: "bell.badge") }
        }
        .formStyle(.grouped)
        .navigationTitle(L10n.text("settings.notifications"))
        .task { await refreshStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshStatus() }
        }
        .onDisappear { testNotificationGeneration += 1 }
    }
    private func refreshStatus() async {
        let previous = authorizationStatus
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
        alertSetting = settings.alertSetting
        soundSetting = settings.soundSetting
        await refreshUpcomingReminders()
        if previous != authorizationStatus,
           authorizationStatus == .authorized || authorizationStatus == .provisional {
            permissionMessage = nil
            await reconcileReminders()
        }
    }

    /// Reconcile, then re-read: the listed states explain the very controls on
    /// this pane, so leaving them as they were before the change would have the
    /// pane contradict itself.
    private func reconcileReminders() async {
        // The preference is already written: the agenda's card is told now, so
        // turning reminders off or moving the lead time cannot leave a reminder
        // line standing for the length of the reconcile.
        // The order is `ReminderScheduleSignal.afterPreferenceChange`; that each
        // control's `onChange` calls *this* is wiring only the running app
        // exercises.
        await ReminderScheduleSignal.shared.afterPreferenceChange(
            reconcile: { await NotificationScheduler.shared.refreshReminders() },
            thenRefresh: { await refreshUpcomingReminders() })
    }

    /// Only the next few meetings: the point is to explain why a reminder is or
    /// is not coming, not to list the week.
    private func refreshUpcomingReminders() async {
        let now = Date()
        let events = appState.agenda
            // All-day events sort first and would fill the list with
            // "All-day event", which explains nothing about a missing reminder.
            .filter { !$0.isAllDay && $0.endTs > now }
            .sorted { $0.startTs < $1.startTs }
            .prefix(3)
        guard !events.isEmpty else { upcomingReminders = []; return }
        upcomingReminders = await NotificationScheduler.shared
            .reminderDiagnostics(events: Array(events), now: now).occurrences
    }

    private func saveLead(_ value: Int) {
        AppPreferences.notificationLeadMinutes = value
        Task { await reconcileReminders() }
    }
    private func requestPermission() async {
        _ = await NotificationScheduler.shared.requestAuthorizationIfNeeded()
        await refreshStatus()
        permissionMessage = authorizationStatus == .denied ? "macOS denied access. Use the button below to enable Hall-e." : nil
    }
    private func sendTestNotification() async {
        testNotificationGeneration += 1
        let generation = testNotificationGeneration
        do {
            let identifier = try await NotificationScheduler.shared.sendTestNotification()
            guard generation == testNotificationGeneration, !Task.isCancelled else { return }
            permissionMessage = "macOS accepted the request. Checking Notification Center…"
            try? await Task.sleep(for: .seconds(3))
            guard generation == testNotificationGeneration, !Task.isCancelled else { return }
            let delivered = await NotificationScheduler.shared.testNotificationWasDelivered(identifier: identifier)
            guard generation == testNotificationGeneration, !Task.isCancelled else { return }
            permissionMessage = delivered
                ? "Delivered to Notification Center. Focus or notification settings may still affect the banner."
                : "Not visible in Notification Center yet. Check Focus and Scheduled Summary; it may appear later."
        } catch {
            guard generation == testNotificationGeneration, !Task.isCancelled else { return }
            permissionMessage = error.localizedDescription
        }
    }
    private var statusText: String {
        switch authorizationStatus {
        case .authorized?: "Allowed"
        case .provisional?: "Provisional"
        case .denied?: "Denied"
        case .notDetermined?: "Not requested"
        case .ephemeral?: "Temporary"
        case nil: "Checking…"
        default: "Restricted"
        }
    }
    private var alertStatusText: String {
        if alertSetting == .disabled { return "Blocked in macOS System Settings" }
        switch authorizationStatus {
        case .authorized?, .provisional?: return "Enabled in macOS"
        case .denied?: return "Blocked in macOS"
        case .notDetermined?, nil: return "Not checked yet"
        default: return "Unavailable"
        }
    }
    private var soundStatusText: String {
        if soundSetting == .disabled { return "Blocked in macOS System Settings" }
        switch authorizationStatus {
        case .authorized?, .provisional?: return "Hall-e sound: \(sound.title); macOS may mute it"
        case .denied?: return "Unavailable while notifications are blocked"
        default: return "Hall-e sound: \(sound.title)"
        }
    }
    private func hour(_ value: Int) -> String { DateComponents(calendar: .current, hour: value).date?.formatted(date: .omitted, time: .shortened) ?? "\(value):00" }
}
