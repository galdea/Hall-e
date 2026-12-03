import Foundation

/// A wired jack or Bluetooth profile can change on the same Core Audio device.
struct RecordingOutputRoute: Equatable {
    let device: UInt32
    let dataSource: UInt32?
    let sampleRate: Double?
}

/// The AAC writer spans route changes. Only samples written since the latest
/// change or interruption can tell the silence policy that the output works.
struct RecordingOutputMonitor {
    enum Warning { case quiet, stalled }
    struct Result {
        let resetSilence: Bool
        let confirmsOutput: Bool
        let warning: Warning?
        let notify: Bool
        let recovered: Bool
    }
    private var route: RecordingOutputRoute?
    private var checkBegan: TimeInterval
    private var acceptSignalAfter: TimeInterval = -.infinity
    private var stalled = false
    private var writerFailed = false
    private var quietReminderSent = false
    private var needsRecoveryNotice = false

    init(route: RecordingOutputRoute?, now: TimeInterval) {
        self.route = route
        checkBegan = now
    }

    mutating func recheck(route: RecordingOutputRoute?, now: TimeInterval) {
        self.route = route
        checkBegan = now
        acceptSignalAfter = now
        // A route change or wake can restore callbacks, but it cannot repair
        // this writer. Leave its existing fault notification in effect.
        stalled = writerFailed
        quietReminderSent = false
    }

    func confirmed(on currentRoute: RecordingOutputRoute?, lastAudibleFrame: TimeInterval?) -> Bool {
        guard let lastAudibleFrame else { return false }
        return route == currentRoute && !stalled && lastAudibleFrame >= acceptSignalAfter
    }

    mutating func observe(route: RecordingOutputRoute?, now: TimeInterval,
                          framesAreFresh: Bool, lastAudibleFrame: TimeInterval?, writeFailed: Bool) -> Result {
        let changed = self.route != route
        if changed { recheck(route: route, now: now) }
        if writeFailed { writerFailed = true }
        if writerFailed || (!framesAreFresh && (stalled || now - checkBegan > 4)) {
            let newlyStalled = !stalled
            stalled = true
            needsRecoveryNotice = true
            acceptSignalAfter = now
            return Result(resetSilence: changed || newlyStalled, confirmsOutput: false,
                          warning: .stalled, notify: newlyStalled, recovered: false)
        }
        if stalled && framesAreFresh {
            // Keep the partial file and its missing-audio notice. Resuming
            // callbacks alone is insufficient proof that the new route has sound.
            stalled = false
            checkBegan = now
            quietReminderSent = false
        }
        let verified = framesAreFresh && confirmed(on: route, lastAudibleFrame: lastAudibleFrame)
        let recovered = needsRecoveryNotice && verified
        if recovered { needsRecoveryNotice = false }
        let waiting = !verified && now - checkBegan >= 8
        let remind = waiting && !quietReminderSent && now - checkBegan >= 15
        if remind { quietReminderSent = true }
        return Result(resetSilence: changed, confirmsOutput: verified,
                      warning: waiting ? .quiet : nil, notify: remind, recovered: recovered)
    }
}
