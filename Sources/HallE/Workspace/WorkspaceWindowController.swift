import AppKit
import SwiftUI

@MainActor
final class WorkspaceWindowController {
    static let shared = WorkspaceWindowController()
    private var window: NSWindow?
    private let model = WorkspaceViewModel()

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
        model.route = .meetings
        model.selection = .recording(id)
        show()
    }

    func showMeeting(dedupKey: String) {
        model.openMeeting(dedupKey: dedupKey)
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
        window.title = "Hall-e"
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.minSize = NSSize(width: 1000, height: 600)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setFrameAutosaveName("Hall-e Workspace")
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
    }
}
