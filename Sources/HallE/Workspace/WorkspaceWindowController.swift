import AppKit
import SwiftUI

@MainActor
final class WorkspaceWindowController {
    static let shared = WorkspaceWindowController()
    private var window: NSWindow?
    private let model = WorkspaceViewModel()

    var isForeground: Bool {
        guard NSApp.isActive, let window, window.isVisible, !window.isMiniaturized else { return false }
        return window.isKeyWindow || window.attachedSheet?.isKeyWindow == true
    }

    /// On screen at all — not necessarily key. Read before posting a
    /// notification about something the window's own banner already shows.
    var isOnScreen: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized
    }

    func createGoogleEvent(on day: Date) {
        model.accountTask = nil
        model.newGoogleEvent = .init(day: day)
        show()
    }

    func showAccountAgenda(_ task: AccountAgendaTask) {
        model.accountTask = task
        show()
    }

    func showRecording(id: UUID) {
        model.openRecording(id: id)
        show()
    }

    func showMeeting(dedupKey: String) {
        model.openMeeting(dedupKey: dedupKey)
        show()
    }

    /// ⌘F from the main menu. The key equivalent fires wherever the app is
    /// frontmost, so it only answers for the workspace window: pressing it in
    /// Settings or onboarding should not drag another window forward.
    func focusSearch() {
        guard let window, window.isKeyWindow else { return }
        model.focusSearch()
    }

    /// Opens the project list on someone else's project the person belongs to.
    func showSharedProject(id: String?) {
        model.route = .projects
        model.searchQuery = ""
        model.selection = id.map(WorkspaceSelection.sharedProject)
        show()
    }

    func showToday(date: Date? = nil) {
        model.openToday(date: date)
        show()
    }

    func show() {
        if let window {
            let wasHidden = !window.isVisible
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if wasHidden { NotificationCenter.default.post(name: .atlasWorkspaceDidOpen, object: nil) }
            return
        }
        let controller = NSHostingController(rootView: WorkspaceRootView(model: model))
        // The Workspace has its own bar: titles and toolbars set by inner panes stay off the window.
        controller.sceneBridgingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.title = DebugFixtures.accountFlow ? "Imba Context Test · synthetic accounts only" : "Imba Context"
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.minSize = NSSize(width: 1000, height: 600)
        // The Workspace draws its own bar, with the IMBA wordmark, up to the top edge.
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("Imba-Context Workspace")
        // Screenshot seam: look at the other appearance without changing the system's.
        if DebugFixtures.isActive, let name = ProcessInfo.processInfo.environment["HALLE_DEBUG_APPEARANCE"] {
            window.appearance = NSAppearance(named: name == "light" ? .aqua : .darkAqua)
        }
        window.center()
        // Observed rather than set as the delegate: SwiftUI's hosting keeps that slot.
        NotificationCenter.default.addObserver(dismissal, selector: #selector(OutsideClickDismissal.windowDidResignKey(_:)),
                                               name: NSWindow.didResignKeyNotification, object: window)
        window.makeKeyAndOrderFront(nil)
        // Nothing is being typed yet: no field should open with the focus ring on.
        window.makeFirstResponder(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
    }

    private let dismissal = OutsideClickDismissal()

    /// The rule behind `OutsideClickDismissal`, exposed for tests.
    nonisolated static func shouldDismissOnOutsideClick(visible: Bool, miniaturized: Bool, hasSheet: Bool, hasChildWindows: Bool,
                                                        modalRunning: Bool, keyBelongsToWindow: Bool, signedIn: Bool) -> Bool {
        visible && !miniaturized && signedIn && !hasSheet && !hasChildWindows && !modalRunning && !keyBelongsToWindow
    }

    /// A click anywhere outside the Workspace puts it away, like the popover it
    /// opens from. It stays while the person is in the middle of something:
    /// a sheet (new project, settings), a file panel, one of its own popovers
    /// or menus, or before signing in, when the browser has to take over.
    /// The window is only hidden; what was open is there again next time.
    private final class OutsideClickDismissal: NSObject {
        @objc func windowDidResignKey(_ notification: Notification) {
            guard let window = notification.object as? NSWindow else { return }
            // Wait a turn: the window that takes the keyboard is not known yet.
            DispatchQueue.main.async {
                // A window put up for a screenshot harness has no popover to come back from.
                if DebugFixtures.isActive, ProcessInfo.processInfo.environment["HALLE_DEBUG_SHOW_WORKSPACE"] == "1" { return }
                guard WorkspaceWindowController.shouldDismissOnOutsideClick(visible: window.isVisible, miniaturized: window.isMiniaturized,
                                         hasSheet: window.attachedSheet != nil,
                                         hasChildWindows: (window.childWindows ?? []).contains { $0.isVisible },
                                         modalRunning: NSApp.modalWindow != nil,
                                         keyBelongsToWindow: Self.belongs(NSApp.keyWindow, to: window),
                                         signedIn: DebugFixtures.bypassSignIn
                                             || AccountAgendaModel.shared.account.map { !$0.expired } == true) else { return }
                window.orderOut(nil)
            }
        }

        /// True while the keyboard is still with the Workspace: the window took
        /// it back, or one of its own popovers, menus or sheets has it. When the
        /// app is no longer active nothing of ours has it, whatever AppKit still
        /// remembers as the key window.
        static func belongs(_ key: NSWindow?, to window: NSWindow) -> Bool {
            guard NSApp.isActive else { return false }
            if window.isKeyWindow { return true }
            var current = key
            while let candidate = current, candidate !== window {
                guard let owner = candidate.parent ?? candidate.sheetParent else { return false }
                if owner === window { return true }
                current = owner
            }
            return false
        }
    }
}
