import AppKit
import SwiftUI

/// Owns the NSStatusItem and the agenda popover.
/// Left click toggles the popover; right click shows a utility menu.
@MainActor
final class StatusItemController: NSObject {
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    /// The last screen-recording problem a notification was posted for.
    /// `.halleScreenRecordingChanged` fires repeatedly for one outcome, and a
    /// notification per render would be its own kind of noise.
    private var lastNotifiedScreenProblem: ScreenRecordingProblem?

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
    /// `screenBusy` is the picker being up or a clip being closed — neither is
    /// a recording, and both used to look exactly like idle up here, which is
    /// how "waiting for you to pick a window" went unnoticed until the meeting
    /// was over. A defaulted parameter, so the pinned parity renderings of the
    /// two older states are unchanged.
    /// `screenNoPicture` is a clip that is running while the surface it was
    /// pointed at sends nothing. It is still a recording — the picture may
    /// arrive — but the menu bar must not look identical to one that is
    /// capturing, because with the popover closed this is the only surface
    /// that can say so before the clip ends.
    static func statusImage(recording: Bool, screenRecording: Bool = false,
                            screenBusy: Bool = false,
                            screenNoPicture: Bool = false) -> NSImage? {
        let name = screenRecording ? (screenNoPicture ? "rectangle.dashed" : "rectangle.on.rectangle")
            : (screenBusy ? "rectangle.dashed"
               : (recording ? "record.circle.fill" : "calendar.badge.clock"))
        // VoiceOver reads this instead of the symbol, so it is the only place the indicator says
        // out loud that something is being recorded.
        let description: String
        if screenRecording && screenNoPicture {
            description = PublicUICopy.text("Hall-e · recording, no picture yet",
                                            "Hall-e · grabando, sin imagen todavía")
        } else if recording || screenRecording {
            description = PublicUICopy.text("Hall-e · recording", "Hall-e · grabando")
        } else if screenBusy {
            description = PublicUICopy.text("Hall-e · choosing a screen", "Hall-e · eligiendo una pantalla")
        } else {
            description = "Hall-e"
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        // Templates take `contentTintColor`; the solid red dot is drawn as-is.
        image?.isTemplate = screenRecording || screenBusy || !recording
        return image
    }

    /// The one line the menu bar can say about screen recording, as a pure
    /// function of the three states that are not "idle". A failure keeps the
    /// audio indicator it has — a clip that did not happen must not look like
    /// a meeting that stopped — and says what happened in the tool tip, which
    /// is the only text that survives the popover closing.
    static func screenToolTip(recordingClip: Bool, busy: Bool, problem: ScreenRecordingProblem?,
                              noPicture: Bool = false) -> String? {
        if recordingClip {
            guard !noPicture else {
                return PublicUICopy.text("Hall-e is recording a screen, but no picture has arrived yet",
                                         "Hall-e está grabando una pantalla, pero todavía no llega ninguna imagen")
            }
            return PublicUICopy.text("Hall-e is recording a screen", "Hall-e está grabando una pantalla")
        }
        if busy {
            return PublicUICopy.text("Hall-e is waiting for you to choose a window or screen",
                                     "Hall-e espera a que elijas una ventana o una pantalla")
        }
        guard problem != nil else { return nil }
        return PublicUICopy.text("Hall-e is not recording a screen",
                                 "Hall-e no está grabando ninguna pantalla")
    }

    func setRecordingIndicator(_ recording: Bool) {
        // Re-read rather than take a parameter: this runs on every
        // `.halleRecordingChanged`, and a screen clip's own state change posts
        // the same notification, so both have to be read in one place.
        let center = ScreenRecordingCenter.shared
        let screen = center.isRecordingClip
        // The picker being up, and only that. Closing a file is not something
        // the owner is being waited on for, and it used to put "waiting for
        // you to choose a window" in the menu bar while a clip was being
        // finalized.
        let busy = center.isChoosingSurface
        let noPicture = screen && center.noPictureYet
        let problem = center.model.problem
        statusItem.button?.image = Self.statusImage(recording: recording, screenRecording: screen,
                                                     screenBusy: busy, screenNoPicture: noPicture)
        statusItem.button?.contentTintColor = screen ? .systemPurple
            : (recording ? .systemRed : (busy ? .systemPurple : nil))
        let audioTip = recording ? PublicUICopy.text("Hall-e is recording", "Hall-e está grabando") : nil
        // Both lines, when there are two. The screen line used to replace the
        // audio one, so a clip that failed earlier in a meeting left the menu
        // bar saying only "Hall-e is not recording a screen" while the
        // meeting's audio was still being recorded.
        let tips = [audioTip, Self.screenToolTip(recordingClip: screen, busy: busy, problem: problem,
                                                 noPicture: noPicture)]
        statusItem.button?.toolTip = Self.toolTip(lines: tips)
        notifyIfNothingShowsTheProblem(problem)
    }

    /// The menu bar's tool tip, from whichever lines there are. `nil` when
    /// there is nothing to say, which is what clears a stale tip.
    static func toolTip(lines: [String?]) -> String? {
        let present = lines.compactMap { $0 }
        return present.isEmpty ? nil : present.joined(separator: "\n")
    }

    /// Posts at most one notification per problem, and only when neither the
    /// popover nor the Workspace window is on screen to carry it. Pure so the
    /// rule can be checked without a window.
    static func shouldNotify(problem: ScreenRecordingProblem?, popoverShown: Bool,
                             workspaceVisible: Bool,
                             lastNotified: ScreenRecordingProblem?) -> Bool {
        guard let problem else { return false }
        // ADR 0011: a stream error and a low-disk stop stay in the in-app
        // banner and the clip list, whatever else is on screen.
        guard problem.mayNotify else { return false }
        guard !popoverShown, !workspaceVisible else { return false }
        return problem != lastNotified
    }

    private func notifyIfNothingShowsTheProblem(_ problem: ScreenRecordingProblem?) {
        guard let problem else {
            lastNotifiedScreenProblem = nil
            return
        }
        let popoverShown = popover.isShown
        let workspaceVisible = WorkspaceWindowController.shared.isOnScreen
        guard popoverShown || workspaceVisible else {
            guard Self.shouldNotify(problem: problem, popoverShown: false, workspaceVisible: false,
                                    lastNotified: lastNotifiedScreenProblem) else { return }
            lastNotifiedScreenProblem = problem
            NotificationScheduler.shared.postScreenRecordingProblem(problem)
            return
        }
        // A surface is carrying it, so it counts as read. A `.failed` state
        // lives until the next start; without this the owner would read the
        // sentence in the popover, close it, and get a notification about it
        // minutes later — at the next `.halleRecordingChanged`, when the
        // meeting stops and nothing is on screen any more.
        lastNotifiedScreenProblem = problem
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
            // "Start recording" acts; the window it used to open is the item
            // below it, with the ellipsis the HIG asks for.
            menu.addItem(withTitle: StatusMenuCopy.startRecording, action: #selector(startRecording), keyEquivalent: "").target = target
            menu.addItem(withTitle: StatusMenuCopy.recordingOptions, action: #selector(showRecordingOptions), keyEquivalent: "").target = target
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
                case .stop, .recordDefault, .record, .needsConsent:
                    entry.target = target
                }
                if item.isAlternate {
                    // Shown only while Option is held, in place of the plain
                    // "Record screen" above it. The default stays one click.
                    entry.isAlternate = true
                    entry.keyEquivalentModifierMask = [.option]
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
        case .recordDefault, .record(.light): #selector(recordScreenLight)
        case .record(.highDefinition): #selector(recordScreenHighDefinition)
        case .needsConsent: #selector(readScreenRecordingReminder)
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

    @objc private func showRecordingOptions() { WorkspaceNavigation.showRecordingOptions() }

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

    /// The unanswered-reminder case has its own item now
    /// (`ScreenRecordingMenuState.Item.needsConsent`), whose title says the
    /// reminder comes first, so this one only ever records.
    private func startScreenClip(_ quality: ScreenClipQuality) {
        guard ScreenRecordingConsent.gate(hasConsent: ScreenRecordingConsent.isGranted) == .proceed else {
            readScreenRecordingReminder()
            return
        }
        Task { @MainActor in await ScreenRecordingCenter.shared.start(quality: quality) }
    }

    /// Opens the popover **with the one-time reminder already open** — the
    /// item that leads here says so in its own title. Asked for after the
    /// popover is shown, because `showPopover` posts `.hallePopoverWillShow`,
    /// which the row collapses on; the request is state the row takes whenever
    /// it next appears, so it cannot be dropped by a subscription that does
    /// not exist yet on the first ever show.
    @objc private func readScreenRecordingReminder() {
        showPopover()
        ScreenRecordingCenter.shared.requestConsentReminder()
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
