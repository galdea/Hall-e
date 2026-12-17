import AppKit
import SwiftUI

@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    static let shared = OnboardingWindowController()
    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 690),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = L10n.text("onboarding.title"); window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.minSize = NSSize(width: 660, height: 600)
        window.center()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    func show() {
        if window?.isVisible == true {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            return
        }
        window?.contentView = NSHostingView(rootView: OnboardingView { [weak self] completed in
            self?.finished = completed
            self?.close()
        })
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    /// True only when the user reached the end and pressed "Open Imba-Context".
    private var finished = false

    func windowWillClose(_ notification: Notification) {
        if !finished { MCPSetupIntent.shared.selected = nil }
        window?.contentView = nil
        // Every way out of this window ends first run: closing it or choosing
        // "Explore first" must not make onboarding reappear at the next launch.
        AppPreferences.onboarding.windowClosed(finished: finished)
        finished = false
        WorkspaceWindowController.shared.show()
    }

    /// Quitting while the setup window is open ends first run too: AppKit does
    /// not send `windowWillClose` on termination.
    func noteTerminationWhileOpen() {
        guard window?.isVisible == true else { return }
        AppPreferences.onboarding.windowClosed(finished: false)
    }
}
