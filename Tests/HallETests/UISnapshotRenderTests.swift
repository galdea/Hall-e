import Testing
import Foundation
import AppKit
import SwiftUI
@testable import HallE

// A way to *see* the Mac UI without launching the app against the owner's data
// and without a single macOS permission prompt.
//
// Every test here is skipped unless `HALLE_UI_SNAPSHOT_DIR` names a directory,
// so an ordinary `swift test` is byte-for-byte unaffected. When it is set, the
// suite hosts each root view in an offscreen `NSWindow`, lets the run loop
// settle the `.task` work, and writes a PNG per view per appearance per
// language.
//
// What keeps it safe:
//   * `HALLE_DEBUG_FIXTURES=1` + `HALLE_DEBUG_DATA_DIR` are installed *before*
//     any singleton is touched, so `AppPaths` points at a fresh temporary
//     directory and `AppDatabase` opens a database that did not exist a second
//     ago. The bootstrap refuses to render if that is not true.
//   * the Keychain is answered by an empty in-process backend for the whole
//     render, so no secret is ever read and no authorization dialog can appear;
//   * no capture backend is installed and `RecordingService.start` is never
//     called, so no microphone, system-audio tap or `SCContentSharingPicker`
//     is reached. The recording UI is staged through render seams instead.

// MARK: - Harness

enum UISnapshotHarness {
    /// The suite's on/off switch, read without touching anything else.
    nonisolated static var requestedDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["HALLE_UI_SNAPSHOT_DIR"],
              !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    nonisolated static var isRequested: Bool { requestedDirectory != nil }

    struct Variant {
        let appearance: NSAppearance.Name
        let appearanceName: String
        let language: String
    }

    /// Light and dark, English and Spanish: the four a design review compares.
    static let variants: [Variant] = [
        Variant(appearance: .aqua, appearanceName: "light", language: "en"),
        Variant(appearance: .aqua, appearanceName: "light", language: "es"),
        Variant(appearance: .darkAqua, appearanceName: "dark", language: "en"),
        Variant(appearance: .darkAqua, appearanceName: "dark", language: "es"),
    ]

    /// Runs once, at the start of every test. Returns the directory the PNGs
    /// go in. Async because the fixtures only arrive once the main actor is
    /// allowed to suspend: GRDB publishes them from another queue, and a test
    /// that only spins the run loop never lets that delivery land.
    @MainActor
    static func prepared() async -> URL {
        // `output`, never `bootstrap()`: the lazy static is what makes the
        // isolation root unique *once*. Calling the builder again would mint a
        // second root and leave the already-open database behind in the first.
        let directory = output
        if !ready {
            let began = Date()
            await waitUntil(timeout: 60) {
                !AppState.shared.agenda.isEmpty && !AppState.shared.accounts.isEmpty
            }
            fixtureReport = "\(AppState.shared.accounts.count) account(s), "
                + "\(AppState.shared.agenda.count) meeting(s) after "
                + String(format: "%.1fs", Date().timeIntervalSince(began))
            ready = true
        }
        return directory
    }

    @MainActor private static var ready = false

    /// What the fixtures actually produced, so a run that rendered empty states
    /// says why instead of looking like a design.
    @MainActor static var fixtureReport = ""

    @MainActor private static let output: URL = bootstrap()

    @MainActor private static func bootstrap() -> URL {
        guard let directory = requestedDirectory else {
            preconditionFailure("UISnapshotHarness used without HALLE_UI_SNAPSHOT_DIR")
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // 1. Isolation first, before anything reads AppPaths.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-ui-snapshots-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("HALLE_DEBUG_FIXTURES", "1", 1)
        setenv("HALLE_DEBUG_DATA_DIR", root.path, 1)

        // 2. Prove it, rather than trusting it: a miss here would open the
        //    owner's real library. The directory's own name carries a UUID
        //    minted a line ago, so containing it is proof — and unlike a prefix
        //    it survives `/var` vs `/private/var`, which the two sides spell
        //    differently.
        let marker = root.lastPathComponent
        precondition(AppPaths.appSupport.path.contains(marker),
                     "Application Support is not isolated: \(AppPaths.appSupport.path)")
        precondition(AppPaths.recordingsDir.path.contains(marker),
                     "Recordings are not isolated: \(AppPaths.recordingsDir.path)")
        precondition(AppDatabase.shared.dbQueue.path.contains(marker),
                     "The database is not isolated: \(AppDatabase.shared.dbQueue.path)")

        // 3. An app object the views can ask for fonts, appearance and the
        //    application icon. `.accessory` is what `main.swift` uses; nothing
        //    here ever calls `NSApp.activate`, so no window takes focus.
        NSApplication.shared.setActivationPolicy(.accessory)

        // 4. The same sample data the app's own fixtures hook inserts. GRDB
        //    publishes it from its own queue; `prepared()` waits for it to
        //    land, because rendering before it does produces a popover full of
        //    empty states, which is a lie about the design.
        DebugFixtures.loadIfRequested()
        AppState.shared.startObserving()

        // 5. No capture engine anywhere: the fallback controller answers "why
        //    not?" and records nothing.
        ScreenRecorderCenter.install(nil)

        return directory
    }

    /// Lets both schedulers run: `Task.sleep` suspends the main actor, which is
    /// the only way work published from another queue reaches it, and the run
    /// loop turn in between is what drives AppKit's display cycles.
    @MainActor static func settle(_ seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            turnRunLoop()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor static func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            turnRunLoop()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// One turn of the main run loop. Its own function because `RunLoop.run` is
    /// marked unavailable from an async context, and the callers above are the
    /// legitimate exception: they alternate it with a real suspension.
    @MainActor private static func turnRunLoop() {
        _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }

    /// Renders one view into `<name>-<appearance>-<language>.png`.
    ///
    /// Known limit: a `.borderedProminent` button comes out as a plain bezel,
    /// without its accent (or red) fill, so these images cannot show which
    /// control a view makes primary. Tried on 2026-12-11 and none changed the
    /// picture: an `NSWindow` subclass answering `true` for `isKeyWindow` /
    /// `isMainWindow`, `.environment(\.controlActiveState, .key)`, posting
    /// `didBecomeKey` / `didBecomeMain` for the window, and `NSApp.isActive`
    /// forced to `true`. Why is not established — the likeliest reading is
    /// that `cacheDisplay` does not draw that fill at all. Until someone
    /// finds out, the fill needs a real screenshot of the running app.
    ///
    /// `width` is fixed; a `height` of `nil` means "as tall as the view wants",
    /// which is how the small controls are captured without clipping them.
    @MainActor
    @discardableResult
    static func render<V: View>(_ name: String,
                                width: CGFloat,
                                height: CGFloat?,
                                variant: Variant,
                                settleFor: TimeInterval = 1.0,
                                _ content: @escaping () -> V) async -> URL {
        let appearance = NSAppearance(named: variant.appearance)!
        let previousLanguage = AppLanguageStore.shared.language
        defer { AppLanguageStore.shared.language = previousLanguage }
        // Both mechanisms: the task-local covers everything this call awaits,
        // and the store covers a re-render SwiftUI starts on its own later.
        AppLanguageStore.shared.language = variant.language == "es" ? .spanish : .english

        let file = output.appendingPathComponent("\(name)-\(variant.appearanceName)-\(variant.language).png")
        await KeychainStore.$backendOverride.withValue(EmptyKeychainBackend()) {
            await PublicUICopy.$languageOverride.withValue(variant.language) {
                // The same window shape the app's own controllers use, with a
                // real titlebar — `.fullSizeContentView` moves SwiftUI's top
                // safe area and makes the recording banner sit over the sidebar.
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height ?? 10),
                                      styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                      backing: .buffered, defer: false)
                window.appearance = appearance
                window.isReleasedWhenClosed = false
                window.backgroundColor = .windowBackgroundColor
                // Far off every display: ordered in so AppKit runs real display
                // cycles (a never-ordered window leaves split views blank), but
                // never activated and never visible to the owner.
                window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))

                // `NSHostingController`, not a bare `NSHostingView`: it is what
                // carries a SwiftUI `.toolbar` into the window, and the
                // workspace window is built this way in the app.
                //
                // The window background is painted *by SwiftUI*, under the same
                // appearance the rest of the view resolves. An offscreen
                // `NSBitmapImageRep` keeps none of the window's own drawing, and
                // compositing one in afterwards silently did nothing — every
                // image came out transparent, which a viewer shows as white.
                let controller = NSHostingController(
                    rootView: content().background(Color(nsColor: .windowBackgroundColor)))
                window.contentViewController = controller
                window.appearance = appearance
                window.orderFrontRegardless()

                var size = NSSize(width: width, height: height ?? 10)
                if height == nil {
                    window.setContentSize(NSSize(width: width, height: 10))
                    controller.view.layoutSubtreeIfNeeded()
                    size.height = max(44, ceil(controller.view.fittingSize.height))
                }
                window.setContentSize(size)
                controller.view.layoutSubtreeIfNeeded()
                await settle(settleFor)
                controller.view.layoutSubtreeIfNeeded()
                controller.view.displayIfNeeded()

                write(host: controller.view, size: controller.view.bounds.size, to: file)
                if let problem = audit(file, variant: variant) {
                    Issue.record("\(file.lastPathComponent): \(problem)")
                }
                window.orderOut(nil)
                window.contentViewController = nil
            }
        }
        return file
    }

    /// Fixed at 2x so a "before" and an "after" image are the same pixel size
    /// whatever display the machine happens to have.
    private static let scale: CGFloat = 2

    @MainActor
    private static func write(host: NSView, size: NSSize, to file: URL) {
        guard let drawn = bitmap(size: size) else { return }
        host.cacheDisplay(in: NSRect(origin: .zero, size: size), to: drawn)
        guard let data = drawn.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: file)
    }

    /// Reads the file back and describes what is wrong with it, or `nil` when
    /// it looks like a real render. `> 2 kB` is not enough of a check: a whole
    /// run of transparent images, white text on nothing, passed that happily.
    private static func audit(_ file: URL, variant: Variant) -> String? {
        guard let data = try? Data(contentsOf: file), let rep = NSBitmapImageRep(data: data) else {
            return "no image was written"
        }
        var samples = 0, opaque = 0
        var luminance = 0.0
        let stepX = max(1, rep.pixelsWide / 48), stepY = max(1, rep.pixelsHigh / 48)
        for x in stride(from: 0, to: rep.pixelsWide, by: stepX) {
            for y in stride(from: 0, to: rep.pixelsHigh, by: stepY) {
                guard let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                samples += 1
                if pixel.alphaComponent > 0.99 { opaque += 1 }
                luminance += 0.2126 * Double(pixel.redComponent)
                    + 0.7152 * Double(pixel.greenComponent)
                    + 0.0722 * Double(pixel.blueComponent)
            }
        }
        guard samples > 0 else { return "the image has no pixels" }
        let solid = Double(opaque) / Double(samples)
        let mean = luminance / Double(samples)
        if solid < 0.98 {
            return String(format: "only %.0f%% of it is opaque — the background did not draw", solid * 100)
        }
        if variant.appearanceName == "dark", mean > 0.5 {
            return String(format: "a dark render that came out light (mean luminance %.2f)", mean)
        }
        if variant.appearanceName == "light", mean < 0.4 {
            return String(format: "a light render that came out dark (mean luminance %.2f)", mean)
        }
        return nil
    }

    private static func bitmap(size: NSSize) -> NSBitmapImageRep? {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                   pixelsWide: Int(size.width * scale),
                                   pixelsHigh: Int(size.height * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)
        rep?.size = size
        return rep
    }
}

/// Answers "no secret stored" without ever reaching the login keychain, so a
/// render can never raise the authorization dialog `KeychainStore` warns about.
private struct EmptyKeychainBackend: KeychainBackend {
    func value(service: String, account: String) throws -> String? { nil }
    func store(_ value: String, service: String, account: String) throws {}
    func remove(service: String, account: String) -> Bool { false }
    func contains(service: String, account: String) -> Bool { false }
}

// MARK: - The suite

@Suite("UI snapshots · offscreen renders of the Mac UI",
       .enabled(if: UISnapshotHarness.isRequested,
                "set HALLE_UI_SNAPSHOT_DIR to render the Mac UI to PNGs"),
       .serialized)
@MainActor
struct UISnapshotRenderTests {

    private var variants: [UISnapshotHarness.Variant] { UISnapshotHarness.variants }

    private func render<V: View>(_ name: String, width: CGFloat, height: CGFloat?,
                                 settleFor: TimeInterval = 1.0,
                                 _ content: @escaping (UISnapshotHarness.Variant) -> V) async {
        for variant in variants {
            let file = await UISnapshotHarness.render(name, width: width, height: height,
                                                      variant: variant, settleFor: settleFor) { content(variant) }
            #expect(FileManager.default.fileExists(atPath: file.path), "\(file.lastPathComponent) was not written")
            let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
            let bytes = (attributes?[.size] as? Int) ?? 0
            // A blank or clipped render collapses to a few hundred bytes of PNG.
            #expect(bytes > 2_000, "\(file.lastPathComponent) is suspiciously small (\(bytes) bytes)")
        }
    }

    // MARK: 1 · The menu-bar popover, idle, in each mode

    @Test func popoverInEveryMode() async {
        _ = await UISnapshotHarness.prepared()
        #expect(!AppState.shared.agenda.isEmpty,
                "fixtures did not land before rendering: \(UISnapshotHarness.fixtureReport)")
        #expect(!AppState.shared.accounts.isEmpty,
                "fixtures did not land before rendering: \(UISnapshotHarness.fixtureReport)")
        // The staged meeting recording is one-way, so everything idle has to
        // run before it. If the suite is ever reordered, this says so.
        #expect(!RecordingService.shared.isRecording,
                "a meeting recording is already staged — the idle images would carry its banner")
        for mode in ["day", "week", "month"] {
            // Read in `PopoverRootView`'s own `@State` initializer, so it has
            // to be in place before the view is built.
            setenv("HALLE_DEBUG_POPOVER_MODE", mode, 1)
            await render("popover-\(mode)", width: 460, height: 620) { _ in PopoverRootView() }
        }
        unsetenv("HALLE_DEBUG_POPOVER_MODE")
    }

    // MARK: 2 · The screen-recording control, one image per affordance

    // MARK: - Popover states the fixtures never produce (slice 2)

    /// The fixtures always hold a meeting that is running, so the popover's
    /// default render only ever shows the "record this meeting" block. These
    /// hand `PopoverRootView` an agenda through its render seam: no meetings at
    /// all, a full day with nothing running, and a month with a day picked
    /// that is not today.
    private func invented(_ key: String, _ title: String, start: Date, minutes: Int = 45,
                          allDay: Bool = false, response: String = "accepted", link: String? = nil,
                          location: String? = nil, project: String? = nil,
                          color: String = "#3B82F6") -> UnifiedEvent {
        let source = "[{\"accountEmail\":\"mara@example.test\",\"calendarId\":\"c\",\"eventId\":\"\(key)\","
            + "\"responseStatus\":\"accepted\",\"colorHex\":\"\(color)\"}]"
        return UnifiedEvent(dedupKey: "snap-\(key)", title: title, startTs: start,
                            endTs: start.addingTimeInterval(TimeInterval(minutes * 60)), isAllDay: allDay,
                            status: "confirmed", effectiveResponse: response, meetingURL: link,
                            location: location, winnerAccountEmail: "mara@example.test",
                            projectId: project, sourcesJSON: source)
    }

    /// Nothing running and nothing within half an hour; finished meetings
    /// before now, the rest after, and three more on a day three days out.
    private func busyAgenda(now: Date = Date()) -> [UnifiedEvent] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let later = calendar.date(byAdding: .day, value: 3, to: today)!
        func on(_ day: Date, _ hour: Int, _ minute: Int = 0) -> Date {
            calendar.date(byAdding: DateComponents(hour: hour, minute: minute), to: day)!
        }
        return [
            invented("allday", "Company offsite", start: today, minutes: 24 * 60, allDay: true, project: "Atlas"),
            invented("past1", "Weekly sync", start: now.addingTimeInterval(-4 * 3600), project: "Atlas"),
            invented("past2", "Hiring debrief", start: now.addingTimeInterval(-2 * 3600), minutes: 30,
                     color: "#10B981"),
            invented("next", "Quarterly roadmap review with the whole product and design group",
                     start: now.addingTimeInterval(50 * 60), link: "https://meet.google.com/abc-defg-hij",
                     project: "Atlas"),
            invented("tent", "Vendor call", start: now.addingTimeInterval(2 * 3600), response: "tentative",
                     link: "https://zoom.us/j/123", project: "Studio", color: "#10B981"),
            invented("decl", "Optional town hall", start: now.addingTimeInterval(3 * 3600), response: "declined"),
            invented("room", "Budget walkthrough", start: now.addingTimeInterval(4 * 3600),
                     location: "Sala Andes, piso 4", project: "Studio"),
            invented("d3a", "Sprint planning", start: on(later, 9), minutes: 60, project: "Atlas"),
            invented("d3b", "1:1 Mara", start: on(later, 11, 30), minutes: 30,
                     link: "https://meet.google.com/abc-defg-hij", color: "#10B981"),
            invented("d3c", "Design critique", start: on(later, 15), location: "Studio"),
        ]
    }

    @Test func popoverStatesTheFixturesNeverProduce() async {
        _ = await UISnapshotHarness.prepared()
        #expect(!RecordingService.shared.isRecording,
                "a meeting recording is already staged — the idle images would carry its banner")
        await render("popover-empty", width: 460, height: 620) { _ in
            PopoverRootView(mode: .day, agenda: [])
        }
        let busy = busyAgenda()
        for mode in PopoverMode.allCases {
            await render("popover-busy-\(mode.rawValue)", width: 460, height: 620) { _ in
                PopoverRootView(mode: mode, agenda: busy)
            }
        }
        // A selected day that is not today: today keeps its accent numeral,
        // the picked day gets the neutral circle and its own list.
        var selection = PopoverPeriodSelection()
        selection.select(Calendar.current.date(byAdding: .day, value: 3, to: Date())!)
        await render("popover-month-selected", width: 460, height: 620) { _ in
            PopoverRootView(mode: .month, selection: selection, agenda: busy)
        }
        await render("popover-day-other", width: 460, height: 620) { _ in
            PopoverRootView(mode: .day, selection: selection, agenda: busy)
        }
    }


    @Test func everyScreenRecordingAffordance() async {
        _ = await UISnapshotHarness.prepared()
        let started = Date().addingTimeInterval(-95)
        // Built inside the render, not here: two of these states carry a
        // sentence, and a string read before the language is in place would be
        // English under a Spanish button.
        let cases: [(String, () -> ScreenRecordingControlModel)] = [
            ("consent", { .make(state: .idle, hasConsent: false) }),
            ("start", { .make(state: .idle, hasConsent: true) }),
            ("choosing", { .make(state: .choosingSurface, hasConsent: true) }),
            ("recording", { .make(state: .recording(startedAt: started, quality: .light), hasConsent: true) }),
            ("finishing", { .make(state: .finishing, hasConsent: true) }),
            ("blocked", { .make(state: .unavailable(reason: ScreenRecordingAvailability.noMeetingReason),
                                hasConsent: true) }),
            ("failed", { .make(state: .failed(message: ScreenRecordingCopy.clipNotRecorded,
                                              problem: .clipNotRecorded), hasConsent: true) }),
            // Slice 1: the three silent non-starts, each with the control the
            // owner gets to act on it.
            ("picker-dismissed",
             { .make(state: .failed(message: ScreenRecordingAvailability.pickerDismissedReason,
                                    problem: .pickerDismissed), hasConsent: true) }),
            ("no-picture",
             { .make(state: .failed(message: ScreenRecorderSessionError.noPictureReceived.localizedDescription,
                                    problem: .noPicture), hasConsent: true) }),
            ("permission-denied",
             { .make(state: .failed(message: ScreenRecordingPermissionError().localizedDescription,
                                    problem: .permissionDenied), hasConsent: true) }),
            // A clip that is running while the surface sends nothing. The
            // recording is kept — the picture may still arrive — so this is
            // the state that used to be an elapsed counter over a black file.
            ("recording-no-picture", {
                var model = ScreenRecordingControlModel.make(
                    state: .recording(startedAt: started, quality: .light), hasConsent: true)
                model.message = ScreenRecordingCopy.noPictureYet
                model.isProblem = true
                return model
            }),
        ]
        for (name, model) in cases {
            await render("screen-control-\(name)", width: 460, height: nil, settleFor: 0.4) { _ in
                // 432 points is what the control actually gets: the popover is
                // 460 wide and its quick-actions row pads 14 on each side.
                ScreenRecordingControl(injectedModel: model())
                    .frame(width: 432, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
        // The first-use reminder with its text open: the same row the control
        // shows, one click further in.
        await render("screen-control-consent-open", width: 460, height: nil, settleFor: 0.4) { _ in
            ScreenRecordingConsentRow(expanded: true, onAccept: {})
                .frame(width: 432, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 10)
        }
        // The floating name panel. Since the four entry points start the
        // capture directly, this is the surface carrying the consent notice
        // that used to live only in the New Recording window — so it has to be
        // looked at, in both languages, at the panel's real 420-point width.
        // 452 wide with 16 points of margin, so the view still lays out at the
        // panel's own 420 and its wrapping is the real one. The margin is for
        // the opacity audit: the rounded text field and the two buttons reach
        // the view's edges, and their antialiased corners sample as not quite
        // opaque when they sit flush against the window.
        await render("ad-hoc-name-panel", width: 452, height: nil, settleFor: 0.4) { _ in
            AdHocNameView(placeholder: "Recording · 11 Dec, 3:08 AM", onAnswer: { _ in })
                .padding(16)
        }
    }

    // MARK: 3 · The workspace window

    @Test func workspaceRoutes() async {
        _ = await UISnapshotHarness.prepared()
        #expect(!RecordingService.shared.isRecording,
                "a meeting recording is already staged — the idle images would carry its banner")
        let store = WorkspacePlaceStore()
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: WorkspacePlaceStore.key)
        defer {
            if let previous { defaults.set(previous, forKey: WorkspacePlaceStore.key) }
            else { defaults.removeObject(forKey: WorkspacePlaceStore.key) }
        }
        for route in WorkspaceRoute.allCases {
            // The route is restored from the place store at `init`, so writing
            // it first needs no change to `WorkspaceRootView`.
            store.save(route)
            await render("workspace-\(route.rawValue)", width: 1180, height: 760, settleFor: 1.6) { _ in
                WorkspaceRootView()
            }
        }
    }

    // MARK: 4 · Settings, one image per pane

    @Test func everySettingsPane() async {
        _ = await UISnapshotHarness.prepared()
        let connected = AppState.shared.accounts.filter { $0.email != MacCalendarProvider.accountID }
        let visibility = SettingsVisibility(hasAccount: AccountAgendaModel.shared.account != nil,
                                            hasCalendarAccount: !connected.isEmpty)
        // Reminders is left out on purpose: `NotificationsSettingsView` asks
        // `UNUserNotificationCenter.current()` for its settings in `.task`, and
        // that call raises an uncaught exception — not an error — in a process
        // with no application bundle, which would take the whole run down. It
        // is named in `docs/design/mac-ux/notes/harness.md`.
        let panes = SettingsNavigation.search("", visibility: visibility).filter { $0 != .reminders }
        #expect(!panes.isEmpty)
        for pane in panes {
            await render("settings-\(pane.rawValue)", width: 820, height: 600, settleFor: 1.4) { _ in
                SettingsView(section: pane)
            }
        }
    }

    // MARK: 5 · Onboarding, and the New Recording window

    @Test func onboardingSteps() async {
        _ = await UISnapshotHarness.prepared()
        let previous = AppPreferences.onboardingStep
        defer { AppPreferences.onboardingStep = previous }
        for step in 0...SetupReadiness.lastStep {
            AppPreferences.onboardingStep = step
            await render("onboarding-step\(step + 1)", width: 720, height: 690, settleFor: 1.6) { _ in
                OnboardingView { _ in }
            }
        }
    }

    @Test func newRecordingWindow() async {
        _ = await UISnapshotHarness.prepared()
        await render("new-recording", width: 560, height: 510, settleFor: 1.4) { _ in
            NewRecordingView {}
        }
    }

    // MARK: 6 · The popover with a meeting being recorded

    /// Last on purpose. Staging a meeting recording is one-way — it is never
    /// returned to `.idle`, because that would let the coordinator pick up
    /// queued transcription jobs — and the red banner it raises would
    /// otherwise appear in every image rendered after it.
    @Test func popoverWhileAMeetingIsRecording() async {
        _ = await UISnapshotHarness.prepared()
        guard let event = AppState.shared.agenda.first(where: { $0.meetingURL != nil }) ?? AppState.shared.agenda.first else {
            Issue.record("no fixture event to stage a recording from")
            return
        }
        var session = RecordingSession(event: event, notePath: nil)
        session.state = .recording
        // One way only: `RecordingService` is never returned to `.idle` here,
        // because that would let the coordinator pick up queued transcription
        // jobs. The process renders and exits.
        RecordingService.shared.stageRecordingForRendering(session, elapsed: 937)
        #expect(RecordingService.shared.isRecording)

        setenv("HALLE_DEBUG_POPOVER_MODE", "day", 1)
        await render("popover-recording", width: 460, height: 620) { _ in PopoverRootView() }
        unsetenv("HALLE_DEBUG_POPOVER_MODE")

        // The two other recording states of the focus block (slice 2). The
        // staged session belongs to a fixture meeting, so an agenda without
        // it is "recording something else".
        let now = Date()
        let other = invented("other", "Vendor call", start: now.addingTimeInterval(-300),
                             link: "https://zoom.us/j/123", project: "Studio", color: "#10B981")
        // D — another meeting is running while the recording goes on.
        await render("popover-recording-other", width: 460, height: 620) { _ in
            PopoverRootView(mode: .day, agenda: [other])
        }
        // E — recording, and nothing running or near.
        await render("popover-recording-only", width: 460, height: 620) { _ in
            PopoverRootView(mode: .day, agenda: [])
        }
    }
}
