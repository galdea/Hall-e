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
            Section(PublicUICopy.text("Meeting reminders", "Recordatorios de reuniones")) {
                Toggle(PublicUICopy.text("Enable meeting notifications", "Activar las notificaciones de reuniones"), isOn: $enabled).onChange(of: enabled) { _, value in
                    AppPreferences.notificationsEnabled = value
                    if value { Task { await requestPermission() } }
                    Task { await reconcileReminders() }
                }
                Picker(PublicUICopy.text("Meeting alert", "Aviso de reunión"), selection: $lead) {
                    ForEach([0, 1, 5, 10, 15, 30], id: \.self) { value in
                        Text(value == 0 ? PublicUICopy.text("At start", "Al comenzar")
                                        : PublicUICopy.text("\(value) minutes before", "\(value) minutos antes")).tag(value)
                    }
                    if ![0, 1, 5, 10, 15, 30].contains(lead) { Text(PublicUICopy.text("Custom · \(lead) minutes", "Personalizado · \(lead) minutos")).tag(lead) }
                }.onChange(of: lead) { _, value in saveLead(value) }
                Stepper(PublicUICopy.text("Custom minutes: \(lead)", "Minutos personalizados: \(lead)"), value: $lead, in: 0...60, step: 1)
                    .onChange(of: lead) { _, value in saveLead(value) }
                Picker(PublicUICopy.text("Reminder sound", "Sonido del recordatorio"), selection: $sound) {
                    ForEach(MeetingReminderSound.allCases) { Text($0.title).tag($0) }
                }.onChange(of: sound) { _, value in
                    AppPreferences.meetingReminderSound = value
                    Task { await reconcileReminders() }
                }
                Button(PublicUICopy.text("Preview sound", "Probar el sonido")) { sound.preview() }.disabled(sound == .silent)
                LabeledContent(PublicUICopy.text("System permission", "Permiso del sistema"), value: statusText)
                LabeledContent(PublicUICopy.text("Alerts", "Alertas"), value: alertStatusText)
                LabeledContent(PublicUICopy.text("Sound", "Sonido"), value: soundStatusText)
                switch authorizationStatus {
                case .authorized?, .provisional?:
                    Button(PublicUICopy.text("Send Test Notification", "Enviar notificación de prueba")) { Task { await sendTestNotification() } }
                case .notDetermined?, nil:
                    Text(PublicUICopy.text("Hall-e has not asked macOS yet, so no reminder can appear. Choose Allow Notifications to ask now.",
                                           "Hall-e todavía no se lo ha pedido a macOS, así que no puede aparecer ningún recordatorio. Elige Permitir notificaciones para pedirlo ahora."))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(NotificationsSettingsCopy.allowNotifications) { Task { await requestPermission() } }
                default:
                    Text(PublicUICopy.text("Enable Allow Notifications for Hall-e in System Settings, then return here.",
                                           "Activa Permitir notificaciones para Hall-e en Ajustes del Sistema y vuelve aquí."))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(PublicUICopy.text("Open Hall-e Notification Settings…", "Abrir los ajustes de notificaciones de Hall-e…")) { SystemSettingsOpener.openNotificationSettings() }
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
            Section(PublicUICopy.text("Quiet hours", "Horas de silencio")) {
                Picker(PublicUICopy.text("From", "Desde"), selection: $quietStart) { ForEach(0..<24) { Text(hour($0)).tag($0) } }.onChange(of: quietStart) { _, value in AppPreferences.quietHoursStart = value; Task { await reconcileReminders() } }
                Picker(PublicUICopy.text("Until", "Hasta"), selection: $quietEnd) { ForEach(0..<24) { Text(hour($0)).tag($0) } }.onChange(of: quietEnd) { _, value in AppPreferences.quietHoursEnd = value; Task { await reconcileReminders() } }
                Text(PublicUICopy.text("Hall-e will not schedule alerts whose delivery time falls inside quiet hours.",
                                       "Hall-e no programará avisos cuya hora de entrega caiga dentro de las horas de silencio.")).font(.caption).foregroundStyle(.secondary)
            }
            Section(PublicUICopy.text("Morning agenda", "Agenda matutina")) {
                Toggle(PublicUICopy.text("Send a daily agenda", "Enviar una agenda diaria"), isOn: $morningEnabled).onChange(of: morningEnabled) { _, value in
                    AppPreferences.morningAgendaEnabled = value
                    NotificationScheduler.shared.morningAgendaPreferenceChanged()
                    if value { Task { await NotificationScheduler.shared.requestAuthorizationIfNeeded(); await refreshStatus() } }
                }
                Text(PublicUICopy.text("When enabled, Hall-e sends one brief after your first mouse activity between 4:00 a.m. and noon local time. macOS Focus still applies. The alert previews a few meetings; choose Open Today for the full agenda.",
                                       "Cuando está activado, Hall-e envía un resumen tras tu primera actividad con el mouse entre las 4:00 a.m. y el mediodía, hora local. El modo Concentración de macOS se sigue aplicando. El aviso muestra algunas reuniones; elige Abrir Hoy para ver la agenda completa."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(PublicUICopy.text("Actions", "Acciones")) { Label(PublicUICopy.text("Join, open agenda, prepare note, and snooze are available from supported notifications.",
                                                                                        "Unirse, abrir la agenda, preparar una nota y posponer están disponibles desde las notificaciones compatibles."), systemImage: "bell.badge") }
        }
        .formStyle(.grouped)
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
        permissionMessage = authorizationStatus == .denied ? NotificationsSettingsCopy.accessDenied : nil
    }
    private func sendTestNotification() async {
        testNotificationGeneration += 1
        let generation = testNotificationGeneration
        do {
            let identifier = try await NotificationScheduler.shared.sendTestNotification()
            guard generation == testNotificationGeneration, !Task.isCancelled else { return }
            permissionMessage = NotificationsSettingsCopy.testRequestAccepted
            try? await Task.sleep(for: .seconds(3))
            guard generation == testNotificationGeneration, !Task.isCancelled else { return }
            let delivered = await NotificationScheduler.shared.testNotificationWasDelivered(identifier: identifier)
            guard generation == testNotificationGeneration, !Task.isCancelled else { return }
            permissionMessage = delivered
                ? NotificationsSettingsCopy.testDelivered
                : NotificationsSettingsCopy.testNotVisibleYet
        } catch {
            guard generation == testNotificationGeneration, !Task.isCancelled else { return }
            permissionMessage = error.localizedDescription
        }
    }
    private var statusText: String { NotificationsSettingsCopy.systemPermission(authorizationStatus) }
    private var alertStatusText: String {
        NotificationsSettingsCopy.alertStatus(authorizationStatus, alertSetting: alertSetting)
    }
    private var soundStatusText: String {
        NotificationsSettingsCopy.soundStatus(authorizationStatus, soundSetting: soundSetting, soundTitle: sound.title)
    }
    private func hour(_ value: Int) -> String { DateComponents(calendar: .current, hour: value).date?.formatted(date: .omitted, time: .shortened) ?? "\(value):00" }
}

/// The reminder pane's copy that is decided in code rather than written into a
/// view: the three permission status lines and the messages the test
/// notification leaves behind. Kept out of the view so both renderings can be
/// read without a window.
enum NotificationsSettingsCopy {
    /// Named here because two sentences on the pane tell people to choose it;
    /// the button and those sentences must say the same thing.
    static var allowNotifications: String {
        PublicUICopy.text("Allow Notifications", "Permitir notificaciones")
    }

    static var accessDenied: String {
        PublicUICopy.text("macOS denied access. Use the button below to enable Hall-e.",
                          "macOS denegó el acceso. Usa el botón de abajo para activar Hall-e.")
    }

    static var testRequestAccepted: String {
        PublicUICopy.text("macOS accepted the request. Checking Notification Center…",
                          "macOS aceptó la solicitud. Revisando el Centro de notificaciones…")
    }

    static var testDelivered: String {
        PublicUICopy.text("Delivered to Notification Center. Focus or notification settings may still affect the banner.",
                          "Entregada al Centro de notificaciones. La Concentración o los ajustes de notificaciones todavía pueden afectar al aviso.")
    }

    static var testNotVisibleYet: String {
        PublicUICopy.text("Not visible in Notification Center yet. Check Focus and Scheduled Summary; it may appear later.",
                          "Todavía no se ve en el Centro de notificaciones. Revisa Concentración y el Resumen programado; puede aparecer más tarde.")
    }

    static func systemPermission(_ status: UNAuthorizationStatus?) -> String {
        switch status {
        case .authorized?: return PublicUICopy.text("Allowed", "Permitido")
        case .provisional?: return PublicUICopy.text("Provisional", "Provisional")
        case .denied?: return PublicUICopy.text("Denied", "Denegado")
        case .notDetermined?: return PublicUICopy.text("Not requested", "Sin solicitar")
        case .ephemeral?: return PublicUICopy.text("Temporary", "Temporal")
        case nil: return PublicUICopy.text("Checking…", "Revisando…")
        default: return PublicUICopy.text("Restricted", "Restringido")
        }
    }

    static func alertStatus(_ status: UNAuthorizationStatus?,
                            alertSetting: UNNotificationSetting?) -> String {
        if alertSetting == .disabled {
            return PublicUICopy.text("Blocked in macOS System Settings", "Bloqueado en Ajustes del Sistema de macOS")
        }
        switch status {
        case .authorized?, .provisional?: return PublicUICopy.text("Enabled in macOS", "Activado en macOS")
        case .denied?: return PublicUICopy.text("Blocked in macOS", "Bloqueado en macOS")
        case .notDetermined?, nil: return PublicUICopy.text("Not checked yet", "Todavía sin revisar")
        default: return PublicUICopy.text("Unavailable", "No disponible")
        }
    }

    static func soundStatus(_ status: UNAuthorizationStatus?,
                            soundSetting: UNNotificationSetting?,
                            soundTitle: String) -> String {
        if soundSetting == .disabled {
            return PublicUICopy.text("Blocked in macOS System Settings", "Bloqueado en Ajustes del Sistema de macOS")
        }
        switch status {
        case .authorized?, .provisional?:
            return PublicUICopy.text("Hall-e sound: \(soundTitle); macOS may mute it",
                                     "Sonido de Hall-e: \(soundTitle); macOS puede silenciarlo")
        case .denied?:
            return PublicUICopy.text("Unavailable while notifications are blocked",
                                     "No disponible mientras las notificaciones estén bloqueadas")
        default:
            return PublicUICopy.text("Hall-e sound: \(soundTitle)", "Sonido de Hall-e: \(soundTitle)")
        }
    }
}
