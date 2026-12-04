import AppKit
import SwiftUI

/// Owns the NSStatusItem and the agenda popover.
/// Left click toggles the popover; right click shows a utility menu.
@MainActor
final class StatusItemController: NSObject {
    private let statusItem: NSStatusItem
    private let popover = NSPopover()

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            let image = Self.statusImage(recording: false)
            button.image = image
            if image == nil { button.title = "Hall-e" } // fallback if SF Symbol missing
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem.isVisible = true
        NotificationCenter.default.addObserver(self, selector: #selector(openMeetingNotification(_:)),
                                               name: .halleOpenMeeting, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(openTodayNotification(_:)),
                                               name: .halleOpenToday, object: nil)

        popover.contentSize = NSSize(width: 460, height: 620)
        // Debug runs keep the popover pinned (and floated, below) so it can be
        // screenshotted without fighting other apps for focus.
        popover.behavior = ProcessInfo.processInfo.environment["HALLE_DEBUG_SHOW_POPOVER"] == "1"
            ? .applicationDefined : .transient
        popover.animates = false
        popover.contentViewController = NSHostingController(rootView: PopoverRootView())

        NotificationCenter.default.addObserver(forName: .halleRecordingChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setRecordingIndicator(RecordingService.shared.isRecording) }
        }
        NotificationCenter.default.addObserver(forName: .halleScreenRecordingChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setRecordingIndicator(RecordingService.shared.isRecording) }
        }
    }

    /// ADR 0011 D7 wants a visible indicator while a screen is being recorded,
    /// and the popover is transient — it closes the moment the system picker
    /// takes focus — so the status item is the one indicator that survives.
    /// A screen clip outranks the audio state because it is the shorter, more
    /// surprising thing to be running.
    static func statusImage(recording: Bool, screenRecording: Bool = false) -> NSImage? {
        let name = screenRecording ? "rectangle.on.rectangle"
            : (recording ? "record.circle.fill" : "calendar.badge.clock")
        // VoiceOver reads this instead of the symbol, so it is the only place the indicator says
        // out loud that something is being recorded.
        let description = recording || screenRecording
            ? PublicUICopy.text("Hall-e · recording", "Hall-e · grabando") : "Hall-e"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        // Templates take `contentTintColor`; the solid red dot is drawn as-is.
        image?.isTemplate = screenRecording || !recording
        return image
    }

    func setRecordingIndicator(_ recording: Bool) {
        // Re-read rather than take a parameter: this runs on every
        // `.halleRecordingChanged`, and a screen clip's own state change posts
        // the same notification, so both have to be read in one place.
        let screen = ScreenRecordingCenter.shared.isRecordingClip
        statusItem.button?.image = Self.statusImage(recording: recording, screenRecording: screen)
        statusItem.button?.contentTintColor = screen ? .systemPurple : (recording ? .systemRed : nil)
        statusItem.button?.toolTip = screen
            ? PublicUICopy.text("Hall-e is recording a screen", "Hall-e está grabando una pantalla")
            : (recording ? PublicUICopy.text("Hall-e is recording", "Hall-e está grabando") : nil)
    }

    // MARK: - Click handling

    @objc private func statusItemClicked(_ sender: Any?) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            showMenu()
        } else {
            togglePopover()
        }
    }

    func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    func showPopover() {
        guard let button = statusItem.button else { return }
        if !DebugFixtures.isActive { RefreshScheduler.shared.refreshIfStale() }
        // The popover keeps one hosting controller for the app's lifetime, so
        // its SwiftUI state survives every close. Announce the reopen so the
        // period views can land on today again instead of on whichever day was
        // current when Hall-e last launched.
        NotificationCenter.default.post(name: .hallePopoverWillShow, object: nil)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // Agent apps are never frontmost by default; activate so the popover gets key events.
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        if ProcessInfo.processInfo.environment["HALLE_DEBUG_SHOW_POPOVER"] == "1" {
            popover.contentViewController?.view.window?.level = .floating
        }
    }

    /// Builds the right-click menu from plain state so its copy can be asserted
    /// without a status bar. `target` is nil only in tests.
    /// `screen` is `nil` for a caller that does not care about screen recording
    /// — the menu is then exactly what it was before ADR 0011, item for item.
    /// `showMenu()` passes the live state.
    static func makeMenu(nextMeeting: UnifiedEvent?, isRecording: Bool, recordingTitle: String?,
                         target: AnyObject?,
                         screen: ScreenRecordingMenuState? = nil) -> NSMenu {
        let menu = NSMenu()
        if let event = nextMeeting {
            let meeting = menu.addItem(withTitle: StatusMenuCopy.nextMeeting(event.title),
                                       action: #selector(openMeetingItem(_:)), keyEquivalent: "")
            meeting.target = target
            meeting.representedObject = event.dedupKey
            if let link = event.meetingURL, URL(string: link) != nil {
                let join = menu.addItem(withTitle: StatusMenuCopy.join, action: #selector(joinMeeting(_:)), keyEquivalent: "")
                join.target = target
                join.representedObject = event
            }
            menu.addItem(.separator())
        }
        if isRecording {
            let active = menu.addItem(withTitle: StatusMenuCopy.recordingInProgress(recordingTitle),
                                      action: nil, keyEquivalent: "")
            active.isEnabled = false
            let stop = menu.addItem(withTitle: StatusMenuCopy.stopRecording, action: #selector(stopRecording), keyEquivalent: "")
            stop.target = target
            menu.addItem(.separator())
        } else {
            menu.addItem(withTitle: StatusMenuCopy.startRecording, action: #selector(startRecording), keyEquivalent: "").target = target
            menu.addItem(withTitle: StatusMenuCopy.recordWhatsAppCall, action: #selector(recordWhatsAppCall), keyEquivalent: "").target = target
            menu.addItem(.separator())
        }
        // ADR 0011 §2 and §4. The popover closes the moment the system picker
        // takes focus, so this is the surface that still says a screen is being
        // recorded — and the one that can stop it.
        if let screen, !screen.items.isEmpty {
            for item in screen.items {
                let entry = menu.addItem(withTitle: ScreenRecordingCopy.menuTitle(item),
                                         action: Self.screenAction(for: item), keyEquivalent: "")
                switch item {
                case .unavailable:
                    // Visible but disabled, with the reason in its own title
                    // (ADR 0011 D3).
                    entry.isEnabled = false
                case .stop, .record:
                    entry.target = target
                }
            }
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: StatusMenuCopy.openWorkspace, action: #selector(openWorkspace), keyEquivalent: "w").target = target
        menu.addItem(withTitle: StatusMenuCopy.importAudioFiles, action: #selector(importAudioFiles), keyEquivalent: "").target = target
        menu.addItem(.separator())
        menu.addItem(withTitle: StatusMenuCopy.settings, action: #selector(openSettings), keyEquivalent: ",").target = target
        menu.addItem(withTitle: StatusMenuCopy.refresh, action: #selector(refresh), keyEquivalent: "r").target = target
        menu.addItem(.separator())
        menu.addItem(withTitle: StatusMenuCopy.quit, action: #selector(quit), keyEquivalent: "q").target = target
        return menu
    }

    private static func screenAction(for item: ScreenRecordingMenuState.Item) -> Selector? {
        switch item {
        case .stop: #selector(stopScreenRecording)
        case .record(.light): #selector(recordScreenLight)
        case .record(.highDefinition): #selector(recordScreenHighDefinition)
        case .unavailable: nil
        }
    }

    private func showMenu() {
        if !DebugFixtures.bypassSignIn && AccountAgendaModel.shared.account.map({ !$0.expired }) != true && !RecordingService.shared.isRecording {
            let menu = NSMenu()
            menu.addItem(withTitle: PublicUICopy.text("Sign in to Hall-e", "Iniciar sesión en Hall-e"), action: #selector(openWorkspace), keyEquivalent: "").target = self
            menu.addItem(withTitle: StatusMenuCopy.quit, action: #selector(quit), keyEquivalent: "").target = self
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
            return
        }
        let menu = Self.makeMenu(nextMeeting: WorkspaceNavigation.nextMeeting(in: AppState.shared.agenda),
                                 isRecording: RecordingService.shared.isRecording,
                                 recordingTitle: RecordingService.shared.currentSession?.eventTitle,
                                 target: self,
                                 screen: .live())

        // Temporarily attach the menu so the status item shows it, then detach so
        // left click keeps toggling the popover.
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openMeetingNotification(_ notification: Notification) {
        guard let key = notification.userInfo?["dedupKey"] as? String,
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task { @MainActor in
            popover.performClose(nil)
            WorkspaceWindowController.shared.showMeeting(dedupKey: key)
        }
    }

    @objc private func openTodayNotification(_ notification: Notification) {
        let epoch = notification.userInfo?["agendaDate"] as? Double
        Task { @MainActor in
            popover.performClose(nil)
            WorkspaceWindowController.shared.showToday(date: epoch.map(Date.init(timeIntervalSince1970:)))
        }
    }

    @objc private func importAudioFiles() {
        popover.performClose(nil)
        AudioImportCenter.shared.chooseFiles()
    }

    @objc private func openMeetingItem(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        WorkspaceWindowController.shared.showMeeting(dedupKey: key)
    }

    @objc private func joinMeeting(_ sender: NSMenuItem) {
        guard let event = sender.representedObject as? UnifiedEvent else { return }
        MeetingLauncher.join(event)
    }

    @objc private func startRecording() { WorkspaceNavigation.startRecording() }

    @objc private func refresh() {
        NotificationCenter.default.post(name: .halleManualRefresh, object: nil)
    }

    @objc private func stopRecording() {
        // Through the center: a running screen clip is finalized first, or the
        // pipeline's copy of the session loses it (ADR 0011 D3).
        ScreenRecordingCenter.stopMeetingRecording()
    }

    @objc private func stopScreenRecording() {
        Task { @MainActor in await ScreenRecordingCenter.shared.stop() }
    }

    @objc private func recordScreenLight() { startScreenClip(.light) }
    @objc private func recordScreenHighDefinition() { startScreenClip(.highDefinition) }

    /// The one-time confirmation (ADR 0011 D7) lives in the popover's control,
    /// and `ScreenRecordingCenter.start` returns silently until it is answered.
    /// A menu item that quietly did nothing would be the worst of both, so an
    /// unanswered confirmation opens the popover instead of starting a clip.
    private func startScreenClip(_ quality: ScreenClipQuality) {
        guard ScreenRecordingConsent.gate(hasConsent: ScreenRecordingConsent.isGranted) == .proceed else {
            showPopover()
            return
        }
        Task { @MainActor in await ScreenRecordingCenter.shared.start(quality: quality) }
    }

    @objc private func recordWhatsAppCall() {
        guard DebugFixtures.bypassSignIn || AccountAgendaModel.shared.account.map({ !$0.expired }) == true else {
            WorkspaceWindowController.shared.show()
            return
        }
        Features.current.startCallRecording()
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func openWorkspace() { WorkspaceWindowController.shared.show() }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

extension Notification.Name {
    static let halleOpenMeeting = Notification.Name("cl.gabriel.hall-e.openMeeting")
    static let halleManualRefresh = Notification.Name("cl.gabriel.hall-e.manualRefresh")
    static let hallePopoverWillShow = Notification.Name("cl.gabriel.hall-e.popoverWillShow")
}
