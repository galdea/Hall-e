import Foundation

struct RecordingLifecyclePolicy: Equatable {
    var silenceThresholdDB: Float = -45
    var silenceDuration: TimeInterval = 20
    var initialGrace: TimeInterval = 0
    var endPromptTimeout: TimeInterval = 60
    var sourceEndConfirmation: TimeInterval = 6
    var silenceEnabled = true
    var silenceAutoStop = true
    var silencePromptTimeout: TimeInterval = 20
    /// Whether the scheduled meeting end is acted on at all. Imba-Context keeps
    /// recording past the calendar end unless the user opted in (Settings →
    /// Recording), so the capture carries its scheduled end either way and
    /// this is what decides whether the state machine does anything with it.
    var scheduledEndEnabled = true
}

enum RecordingLifecycleAction: Equatable {
    case promptForSilence
    case cancelSilencePrompt
    case promptForScheduledEnd
    case stop(RecordingStopReason)
}

struct RecordingLifecycleState: Equatable {
    var startedAt: Date
    var scheduledEndAt: Date?
    var silenceBeganAt: Date?
    var silenceSuppressedUntilVoice = false
    var scheduledEndPromptedAt: Date?
    var sourceEndedAt: Date?
    var silencePromptedAt: Date?
    var lastObservedAt: Date?

    mutating func observe(now: Date, audioPowerDB: Float, sourceActive: Bool?,
                          policy: RecordingLifecyclePolicy = .init()) -> [RecordingLifecycleAction] {
        var actions: [RecordingLifecycleAction] = []
        if let previous = lastObservedAt, now.timeIntervalSince(previous) > 3 || now < previous {
            if silencePromptedAt != nil { actions.append(.cancelSilencePrompt) }
            silenceBeganAt = nil
            silencePromptedAt = nil
            silenceSuppressedUntilVoice = false
        }
        lastObservedAt = now

        if let sourceActive {
            if sourceActive {
                sourceEndedAt = nil
            } else if let sourceEndedAt {
                if now.timeIntervalSince(sourceEndedAt) >= policy.sourceEndConfirmation {
                    return [.stop(.sourceEnded)]
                }
            } else {
                sourceEndedAt = now
            }
        }

        if policy.scheduledEndEnabled, let scheduledEndAt, now >= scheduledEndAt {
            if policy.endPromptTimeout <= 0 { return [.stop(.scheduledEnd)] }
            if let promptedAt = scheduledEndPromptedAt {
                if now.timeIntervalSince(promptedAt) >= policy.endPromptTimeout {
                    return [.stop(.scheduledEnd)]
                }
            } else {
                scheduledEndPromptedAt = now
                actions.append(.promptForScheduledEnd)
            }
        }

        guard policy.silenceEnabled, audioPowerDB.isFinite else {
            if silencePromptedAt != nil { actions.append(.cancelSilencePrompt) }
            silenceBeganAt = nil
            silencePromptedAt = nil
            return actions
        }
        guard now.timeIntervalSince(startedAt) >= policy.initialGrace else { return actions }
        if audioPowerDB > policy.silenceThresholdDB {
            if silencePromptedAt != nil { actions.append(.cancelSilencePrompt) }
            silenceBeganAt = nil
            silencePromptedAt = nil
            silenceSuppressedUntilVoice = false
        } else if let promptedAt = silencePromptedAt {
            if policy.silenceAutoStop && now.timeIntervalSince(promptedAt) >= policy.silencePromptTimeout {
                return [.stop(.silencePrompt)]
            }
        } else if !silenceSuppressedUntilVoice {
            if let silenceBeganAt {
                if now.timeIntervalSince(silenceBeganAt) >= policy.silenceDuration {
                    silencePromptedAt = now
                    actions.append(.promptForSilence)
                }
            } else {
                silenceBeganAt = now
            }
        }
        return actions
    }

    mutating func extend(by interval: TimeInterval, now: Date = Date()) {
        scheduledEndAt = now.addingTimeInterval(interval)
        scheduledEndPromptedAt = nil
    }

    mutating func keepAfterSilence() {
        silencePromptedAt = nil
        silenceBeganAt = nil
        silenceSuppressedUntilVoice = true
    }

    mutating func resetSilenceObservation() {
        silenceBeganAt = nil
        silencePromptedAt = nil
        silenceSuppressedUntilVoice = false
        lastObservedAt = nil
    }
}

/// Only one question may own the recording banner. The scheduled-end question
/// and the silence question share `activePromptID`, so a silence prompt raised
/// in the same tick would steal the notification identity from the banner's
/// *Extend 5 min* button, and a silence cancellation would take the
/// scheduled-end question off screen while the state machine kept counting
/// down to the stop.
enum RecordingPromptArbiter {
    /// Drops a silence prompt that would displace the scheduled-end question.
    static func resolve(_ actions: [RecordingLifecycleAction],
                        scheduledEndVisible: Bool) -> [RecordingLifecycleAction] {
        guard scheduledEndVisible || actions.contains(.promptForScheduledEnd) else { return actions }
        return actions.filter { $0 != .promptForSilence }
    }

    /// Whether a silence cancellation may clear the shared prompt state, or
    /// must leave the scheduled-end question standing.
    static func silenceCancelClearsBanner(scheduledEndVisible: Bool) -> Bool { !scheduledEndVisible }
}

/// Watches the microphone recorder's own clock. `AVAudioRecorder.currentTime`
/// stops advancing when the input device goes away without a delegate callback
/// — an unplugged or disconnected mic — and that is not silence: it is audio
/// nobody is capturing, and the user has to be told so.
struct RecordingInputStallMonitor: Equatable {
    /// Ticks of a frozen clock before Imba-Context says anything. One is ordinary
    /// jitter; three seconds of no progress is not.
    static let stallTicks = 3

    private(set) var stalledTicks = 0
    private var lastTime: TimeInterval = 0

    /// The recorder captured something since the previous tick. Silence
    /// detection only means anything while this holds.
    var isAdvancing: Bool { stalledTicks == 0 }

    /// The clock has been frozen long enough to be a fault, not a hiccup.
    var isStalled: Bool { stalledTicks >= Self.stallTicks }

    mutating func observe(recorderTime: TimeInterval) {
        if recorderTime > lastTime { stalledTicks = 0 } else { stalledTicks += 1 }
        lastTime = max(lastTime, recorderTime)
    }
}

/// Fresh capture meters can establish silence even when SoundAnalysis is
/// unavailable. Missing/stalled capture must never be interpreted as silence.
enum RecordingAudioActivity {
    static func voice(classified: Bool?, powerDB: Float) -> Bool? {
        guard powerDB.isFinite else { return nil }
        return classified ?? (powerDB > RecordingLifecyclePolicy().silenceThresholdDB)
    }

    static func combined(microphone: Bool?, system: Bool?) -> Bool? {
        if microphone == true || system == true { return true }
        guard let microphone, let system else { return nil }
        return microphone || system
    }
}
