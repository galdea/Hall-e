import SwiftUI

/// One clock for every view that shows "now".
///
/// Each meeting row used to own a `TimelineView(.periodic…)`, so a day with
/// twenty meetings woke the app twenty times a minute — and it kept doing so
/// while the window sat behind another app. `SharedClock` publishes one `now`
/// to the whole view tree instead: views read `clock.now` and re-render when it
/// changes, and the single timer runs only while at least one of them is on
/// screen in an active window.
///
/// The time source is injectable so the ticking rules can be tested without
/// sleeping and without a window.
@Observable @MainActor final class SharedClock {
    static let shared = SharedClock()

    private(set) var now: Date
    let interval: Duration
    private let source: () -> Date
    private var readers = 0
    private var ticker: Task<Void, Never>?

    init(interval: Duration = .seconds(30), source: @escaping () -> Date = { Date() }) {
        self.interval = interval
        self.source = source
        self.now = source()
    }

    /// Whether the timer should be running. Pure so the rule is testable.
    static func shouldTick(readers: Int) -> Bool { readers > 0 }

    /// Whether a view in this activation state counts as watching the clock.
    /// Anything other than a plainly inactive window counts as visible: a clock
    /// frozen by a state we did not anticipate would hide a meeting that has
    /// started, which is far worse than one extra tick a minute.
    static func isWatching(_ state: ControlActiveState) -> Bool { state != .inactive }

    /// Re-reads the time source. Called by the timer and whenever the clock
    /// resumes, so a view returning to a visible window never shows a stale time.
    func tick() { now = source() }

    func addReader() {
        readers += 1
        syncTicker()
    }

    func removeReader() {
        readers = max(0, readers - 1)
        syncTicker()
    }

    /// Visible for tests: whether the timer is running right now.
    var isTicking: Bool { ticker != nil }

    private func syncTicker() {
        guard Self.shouldTick(readers: readers) else {
            ticker?.cancel()
            ticker = nil
            return
        }
        tick()
        guard ticker == nil else { return }
        ticker = Task { @MainActor [weak self, interval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, Self.shouldTick(readers: self.readers) else { return }
                self.tick()
            }
        }
    }
}

private struct SharedClockReader: ViewModifier {
    let clock: SharedClock
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var reading = false

    func body(content: Content) -> some View {
        content
            .onAppear { setReading(SharedClock.isWatching(controlActiveState)) }
            .onDisappear { setReading(false) }
            .onChange(of: controlActiveState) { _, state in
                setReading(SharedClock.isWatching(state))
            }
    }

    private func setReading(_ value: Bool) {
        guard value != reading else { return }
        reading = value
        if value { clock.addReader() } else { clock.removeReader() }
    }
}

extension View {
    /// Keeps the shared clock ticking while this view is on screen in an active
    /// window. Every view that reads `SharedClock.shared.now` applies it.
    func readsSharedClock(_ clock: SharedClock) -> some View {
        modifier(SharedClockReader(clock: clock))
    }
}
