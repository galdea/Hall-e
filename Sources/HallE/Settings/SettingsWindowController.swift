import AppKit
import SwiftUI

/// Single retained Settings window. Agent apps aren't frontmost by default,
/// so showing it always activates the app first.
@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = DebugFixtures.accountFlow ? "Imba-Context Test · synthetic accounts only" : L10n.text("common.settings")
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView())
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Opens Settings at one pane. The window is retained, so a deep link
    /// replaces the hosted root rather than reusing a stale selection.
    func show(section: SettingsSection) {
        window?.contentView = NSHostingView(rootView: SettingsView(section: section))
        show()
    }

    /// Same, from a stored or scripted identifier — including the ids used
    /// before Settings became four places.
    func show(identifier: String) {
        guard let section = SettingsSection.resolve(identifier: identifier) else { return show() }
        show(section: section)
    }
}
