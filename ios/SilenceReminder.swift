import Foundation

/// A reminder needs continuous observations from a working microphone. A gap,
/// interruption or missing sample starts a fresh window instead of inventing silence.
struct SilenceReminder {
    private var quietSince: Date?
    private var lastSample: Date?
    private var suppressedUntilSound = false
    private(set) var prompted = false

    mutating func observe(at now: Date, power: Float?) -> Bool {
        if let previous = lastSample, now < previous || now.timeIntervalSince(previous) > 3 {
            quietSince = nil
            prompted = false
        }
        lastSample = now
        guard let power, power.isFinite else {
            quietSince = nil
            prompted = false
            return false
        }
        if power > -45 {
            quietSince = nil
            prompted = false
            suppressedUntilSound = false
            return false
        }
        guard !suppressedUntilSound, !prompted else { return false }
        if let since = quietSince {
            if now.timeIntervalSince(since) >= 20 { prompted = true; return true }
        } else {
            quietSince = now
        }
        return false
    }

    mutating func keepRecording() {
        quietSince = nil
        prompted = false
        suppressedUntilSound = true
    }
}
