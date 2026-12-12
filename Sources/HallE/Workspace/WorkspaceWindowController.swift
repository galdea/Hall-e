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
        model.showAccountAgenda = false
        model.newGoogleEvent = .init(day: day)
        show()
    }

    func showAccountAgenda(meetingID: String? = nil) {
        model.focusedAccountMeetingID = meetingID
        model.showAccountAgenda = true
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
        // AppKit's own way in, when SwiftUI's search field is a standard search
        // toolbar item: it expands the field and takes the keyboard focus, and
        // it works again after the focus has moved on. Presenting the field is
        // the fallback for when it is not one.
        window.toolbar?.items.lazy.compactMap { $0 as? NSSearchToolbarItem }
            .first?.beginSearchInteraction()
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
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let controller = NSHostingController(rootView: WorkspaceRootView(model: model))
        let window = NSWindow(contentViewController: controller)
        window.title = DebugFixtures.accountFlow ? "Imba-Context Test · synthetic accounts only" : "Imba-Context"
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.minSize = NSSize(width: 1000, height: 600)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setFrameAutosaveName("Imba-Context Workspace")
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
    }
}
