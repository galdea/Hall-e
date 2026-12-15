import CryptoKit
import EventKit
import Foundation
import SwiftUI

/// On-device availability mirroring for calendars already exposed by Apple Calendar.
/// No event subjects, attendees, or account credentials leave this device.
@MainActor
final class LocalCalendarProtection: ObservableObject {
    struct CalendarChoice: Identifiable, Hashable {
        let id: String
        let title: String
        let source: String
        var label: String { "\(source) · \(title)" }
    }

    @Published private(set) var calendars: [CalendarChoice] = []
    @Published private(set) var enabled = false
    @Published private(set) var cloudProtectionActive = false
    @Published private(set) var message = ""
    /// True when `message` reports a failure, so the UI renders it as an error.
    @Published private(set) var messageIsError = false
    @Published private(set) var lastUpdated: Date?
    private let store = EKEventStore()
    private var owner = ""
    private var observer: NSObjectProtocol?
    private var refreshTask: Task<Void, Never>?

    init() {
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        refreshTask?.cancel()
    }

    private var prefix: String { "imba.localCalendar.\(owner)." }
    private var selectedIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: prefix + "calendars") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: prefix + "calendars") }
    }
    private var marker: String {
        if let value = UserDefaults.standard.string(forKey: prefix + "marker") { return value }
        let value = "Imba Context · \(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(value, forKey: prefix + "marker")
        return value
    }

    func configure(ownerID: String?, isActive: Bool, cloudProtectionActive: Bool = false) async {
        let next = ownerID.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() } ?? ""
        if next != owner {
            refreshTask?.cancel()
            refreshTask = nil
            owner = next
            enabled = !owner.isEmpty && UserDefaults.standard.bool(forKey: prefix + "enabled")
            calendars = []
            lastUpdated = nil
            report("")
        }
        guard !owner.isEmpty else { return }
        await setCloudProtectionActive(cloudProtectionActive)
        await loadCalendars()
        if isActive { startForegroundRefresh() } else { refreshTask?.cancel(); refreshTask = nil }
        if enabled && isActive { await refresh() }
    }

    var isAuthorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    func isSelected(_ id: String) -> Bool { selectedIDs.contains(id) }
    var selectedCount: Int { selectedIDs.count }

    func prepare() async {
        guard !owner.isEmpty else { return }
        if isAuthorized { await loadCalendars() }
    }

    func requestPermissionAndEnable() async {
        guard !cloudProtectionActive else { report("La protección de cuenta ya está activa. Desactívala primero si quieres usar la protección local de este iPhone."); return }
        guard !owner.isEmpty else { report("Inicia sesión para configurar esta protección."); return }
        do {
            let granted = try await store.requestFullAccessToEvents()
            guard granted else { report("Permite acceso al calendario en Ajustes para activarla.", isError: true); return }
            await loadCalendars()
            report(calendars.count >= 2 ? "Elige dos o más calendarios para compartir su disponibilidad." : "Conecta al menos dos calendarios editables en Apple Calendar.")
        } catch {
            report("No se pudo acceder al calendario. Revisa los permisos de Imba Context en Ajustes.", isError: true)
        }
    }

    func setEnabled(_ value: Bool) async {
        guard value else { await disable(); return }
        guard !cloudProtectionActive else { report("La protección de cuenta ya está activa. La sincronización local está pausada."); return }
        guard selectedIDs.count >= 2 else { report("Elige al menos dos calendarios editables."); return }
        enabled = true
        UserDefaults.standard.set(true, forKey: prefix + "enabled")
        report("Activa en este iPhone. Se actualizará mientras Imba Context esté abierto.")
        startForegroundRefresh()
        await refresh()
    }

    func setCloudProtectionActive(_ value: Bool) async {
        guard cloudProtectionActive != value else { return }
        cloudProtectionActive = value
        if value && enabled {
            await disable()
            report("La protección de cuenta está activa; se retiraron solo los bloques locales de Imba sin cambios manuales.")
        }
    }

    func disable() async {
        enabled = false
        UserDefaults.standard.set(false, forKey: prefix + "enabled")
        refreshTask?.cancel(); refreshTask = nil
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            report("Protección desactivada. Los bloques de Imba siguen en el calendario hasta que habilites el acceso y los limpies desde este iPhone.")
            return
        }
        let deleted = cleanupOwnedBlocks()
        report(deleted == 0 ? "Protección desactivada." : "Protección desactivada. Se retiraron \(deleted) bloques de Imba sin cambios manuales.")
    }

    func toggleCalendar(_ id: String) async {
        var ids = selectedIDs
        if ids.contains(id) {
            cleanupOwnedBlocks(in: id)
            ids.remove(id)
        } else { ids.insert(id) }
        selectedIDs = ids
        if enabled {
            if ids.count < 2 { await disable() }
            else { await refresh() }
        }
    }

    func refresh() async {
        guard enabled, !cloudProtectionActive, !owner.isEmpty, EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return }
        await loadCalendars()
        let selected = calendars.filter { selectedIDs.contains($0.id) }
        guard selected.count >= 2 else { report("Selecciona al menos dos calendarios editables."); return }
        guard selected.count == selectedIDs.count else {
            report("Pausa: falta acceso a uno de tus calendarios seleccionados. Revisa la conexión antes de sincronizar.", isError: true)
            return
        }
        let from = Calendar.current.startOfDay(for: .now)
        guard let to = Calendar.current.date(byAdding: .day, value: 21, to: from) else { return }
        var desired = Set<String>()
        var failedWrites = 0
        for source in selected {
            guard let calendar = store.calendar(withIdentifier: source.id) else { report("Falta un calendario. Se pausó la sincronización.", isError: true); return }
            let predicate = store.predicateForEvents(withStart: from, end: to, calendars: [calendar])
            for event in store.events(matching: predicate) where Self.isBusySource(event) {
                guard let start = event.startDate, let end = event.endDate, end > start, end > Date() else { continue }
                for target in selected where target.id != source.id {
                    let key = Self.slotKey(target: target.id, start: start, end: end)
                    desired.insert(key)
                    if !upsertBlock(target: target, start: start, end: end) { failedWrites += 1 }
                }
            }
        }
        removeStaleBlocks(desired: desired, from: from, to: to)
        lastUpdated = .now
        if failedWrites == 0 {
            report("Actualizada en este iPhone · puede tardar unos minutos.")
        } else {
            report("Algunos horarios no se pudieron marcar. Revisa que todos los calendarios sigan siendo editables.", isError: true)
        }
    }

    /// Every message goes through here so the error flag never goes stale on a later confirmation.
    private func report(_ text: String, isError: Bool = false) {
        message = text
        messageIsError = isError && !text.isEmpty
    }

    static func isBusySource(_ event: EKEvent) -> Bool {
        shouldMirror(isAllDay: event.isAllDay, isCancelled: event.status == .canceled,
                     isFree: event.availability == .free,
                     isDeclined: event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } == true,
                     title: event.title)
    }

    static func shouldMirror(isAllDay: Bool, isCancelled: Bool, isFree: Bool, isDeclined: Bool, title: String?) -> Bool {
        guard !isAllDay, !isCancelled, !isFree, !isDeclined else { return false }
        // "Ocupado" is reserved by Imba on every platform, preventing echo loops.
        return title != "Ocupado"
    }

    private func startForegroundRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(120))
                guard !Task.isCancelled else { break }
                await self?.refresh()
            }
        }
    }

    private func loadCalendars() async {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { calendars = []; return }
        calendars = store.calendars(for: .event)
            .filter { $0.allowsContentModifications && ($0.type == .exchange || $0.type == .calDAV) }
            .map { CalendarChoice(id: $0.calendarIdentifier, title: $0.title, source: $0.source.title) }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    private func upsertBlock(target: CalendarChoice, start: Date, end: Date) -> Bool {
        guard let calendar = store.calendar(withIdentifier: target.id), calendar.allowsContentModifications else { return false }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: [calendar])
        let note = blockNote(start: start, end: end)
        let existing = store.events(matching: predicate).first { Self.isOwnedBlock($0, note: note, marker: marker, start: start, end: end) }
        if existing != nil { return true }
        let block = EKEvent(eventStore: store)
        block.calendar = calendar
        block.title = "Ocupado"
        block.startDate = start
        block.endDate = end
        block.notes = note
        block.availability = .busy
        block.isAllDay = false
        block.alarms = []
        do { try store.save(block, span: .thisEvent, commit: true); return true }
        catch { return false }
    }

    private func cleanupOwnedBlocks() -> Int {
        let now = Calendar.current.startOfDay(for: .now)
        guard let end = Calendar.current.date(byAdding: .day, value: 21, to: now) else { return 0 }
        var deleted = 0
        for calendar in store.calendars(for: .event) where selectedIDs.contains(calendar.calendarIdentifier) {
            deleted += cleanupOwnedBlocks(in: calendar.calendarIdentifier, from: now, to: end)
        }
        return deleted
    }

    @discardableResult
    private func cleanupOwnedBlocks(in calendarID: String, from: Date = Calendar.current.startOfDay(for: .now), to endOverride: Date? = nil) -> Int {
        let end = endOverride ?? Calendar.current.date(byAdding: .day, value: 21, to: from) ?? from
        guard let calendar = store.calendar(withIdentifier: calendarID), calendar.allowsContentModifications else { return 0 }
        let predicate = store.predicateForEvents(withStart: from, end: end, calendars: [calendar])
        var deleted = 0
        for event in store.events(matching: predicate) where Self.isUntouchedOwnedBlock(event, marker: marker) {
            do { try store.remove(event, span: .thisEvent, commit: true); deleted += 1 } catch { }
        }
        return deleted
    }

    private func removeStaleBlocks(desired: Set<String>, from: Date, to: Date) {
        for calendar in store.calendars(for: .event) where selectedIDs.contains(calendar.calendarIdentifier) {
            let predicate = store.predicateForEvents(withStart: from, end: to, calendars: [calendar])
            for event in store.events(matching: predicate) where Self.isUntouchedOwnedBlock(event, marker: marker) {
                guard let start = event.startDate, let end = event.endDate else { continue }
                let key = Self.slotKey(target: calendar.calendarIdentifier, start: start, end: end)
                if !desired.contains(key) { try? store.remove(event, span: .thisEvent, commit: true) }
            }
        }
    }

    private func blockNote(start: Date, end: Date) -> String {
        "\(marker) · \(Int64((start.timeIntervalSince1970 * 1000).rounded())):\(Int64((end.timeIntervalSince1970 * 1000).rounded()))"
    }

    static func isOwnedBlock(_ event: EKEvent, note: String, marker: String, start: Date, end: Date) -> Bool {
        isUntouchedOwnedBlock(event, marker: marker)
            && event.notes == note && event.startDate == start && event.endDate == end
    }

    static func isUntouchedOwnedBlock(_ event: EKEvent, marker: String) -> Bool {
        guard event.title == "Ocupado", let notes = event.notes, notes.hasPrefix(marker + " · "),
              !event.isAllDay, event.availability == .busy, event.attendees?.isEmpty != false,
              event.recurrenceRules?.isEmpty != false, event.alarms?.isEmpty != false,
              event.location == nil, event.url == nil else { return false }
        let fields = notes.dropFirst((marker + " · ").count).split(separator: ":")
        guard fields.count == 2, let start = Int64(fields[0]), let end = Int64(fields[1]) else { return false }
        let eventStart = event.startDate.timeIntervalSince1970 * 1000
        let eventEnd = event.endDate.timeIntervalSince1970 * 1000
        guard eventStart.isFinite, eventEnd.isFinite,
              eventStart >= Double(Int64.min), eventStart < Double(Int64.max),
              eventEnd >= Double(Int64.min), eventEnd < Double(Int64.max) else { return false }
        return Int64(eventStart.rounded()) == start && Int64(eventEnd.rounded()) == end
    }

    private static func slotKey(target: String, start: Date, end: Date) -> String {
        "\(target)|\(start.timeIntervalSince1970)|\(end.timeIntervalSince1970)"
    }
}
