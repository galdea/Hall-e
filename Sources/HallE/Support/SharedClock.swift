import SwiftUI
import AppKit

/// One clock for every view that shows "now".
///
/// Each meeting row used to own a `TimelineView(.periodic…)`, so a day with
/// twenty meetings woke the app twenty times a minute, and it kept doing so
/// while every window was hidden. `SharedClock` publishes one `now` to the view
/// tree instead: views read `clock.now` and re-render when it changes, and the
/// single timer runs only while at least one of them is on screen and the app
/// has a visible window.
///
/// Visibility, not focus: Imba-Context sitting beside a call is the ordinary case, and
/// an agenda that stops marking meetings as started because another app is
/// frontmost would be worse than the timers this replaces. An unknown occlusion
/// state counts as visible for the same reason.
///
/// The time source is injectable so the rules are testable without sleeping.
@Observable @MainActor final class SharedClock {
    static let shared = SharedClock(observesApplicationOcclusion: true)

    private(set) var now: Date
    let interval: Duration
    private let source: () -> Date
    private var readers = 0
    private var visible = true
    private var ticker: Task<Void, Never>?
    private var occlusionObserver: NSObjectProtocol?

    init(interval: Duration = .seconds(30), source: @escaping () -> Date = { Date() },
         observesApplicationOcclusion: Bool = false) {
        self.interval = interval
        self.source = source
        self.now = source()
        if observesApplicationOcclusion { observeApplicationOcclusion() }
    }

    /// Whether the timer should be running. Pure so the rule is testable.
    static func shouldTick(readers: Int, visible: Bool) -> Bool { readers > 0 && visible }

    /// Re-reads the time source. Called by the timer and whenever the clock
    /// resumes, so a view coming back to a visible window never shows a stale
    /// time — and never a stale "Next" badge in place of "Now".
    func tick() { now = source() }

    /// A view that reads `now` appeared.
    func addReader() {
        readers += 1
        syncTicker()
    }

    func removeReader() {
        readers = max(0, readers - 1)
        syncTicker()
    }

    func setVisible(_ value: Bool) {
        guard value != visible else { return }
        visible = value
        syncTicker()
    }

    /// Visible for tests: whether the timer is running right now.
    var isTicking: Bool { ticker != nil }

    /// Starts from "visible" and only ever believes a change notification: this
    /// object is created the first time a view reads it, which can be before the
    /// window it lives in has been shown. Reading the occlusion state there could
    /// freeze the clock until a change that never comes.
    private func observeApplicationOcclusion() {
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeOcclusionStateNotification,
            object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    SharedClock.shared.setVisible(Self.isVisible(NSApplication.shared.occlusionState))
                }
            }
    }

    static func isVisible(_ state: NSApplication.OcclusionState) -> Bool {
        state.contains(.visible)
    }

    private func syncTicker() {
        guard Self.shouldTick(readers: readers, visible: visible) else {
            ticker?.cancel()
            ticker = nil
            return
        }
        // Only a resume re-reads the time: a row appearing mid-scroll must not
        // mutate `now` and invalidate every other reader with it.
        guard ticker == nil else { return }
        tick()
        ticker = Task { @MainActor [weak self, interval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, Self.shouldTick(readers: self.readers, visible: self.visible) else { return }
                self.tick()
            }
        }
    }
}

private struct SharedClockReader: ViewModifier {
    let clock: SharedClock
    @State private var reading = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard !reading else { return }
                reading = true
                clock.addReader()
            }
            .onDisappear {
                guard reading else { return }
                reading = false
                clock.removeReader()
            }
    }
}

extension View {
    /// Keeps the shared clock ticking while this view is on screen. Every view
    /// that reads `SharedClock.shared.now` applies it.
    func readsSharedClock(_ clock: SharedClock) -> some View {
        modifier(SharedClockReader(clock: clock))
    }
}
