import Foundation
import AVFoundation

// Public API of this file — ADR 0011 D5's orphan pass, split into the pure
// decision and the one call that touches AVFoundation.
//
//   struct ScreenRecorderRecoveryReport
//   struct ScreenRecorderRecoveryPlan
//       static func make(audit:durations:) -> ScreenRecorderRecoveryPlan
//       var clips: [ScreenClip]?        what to persist, nil when there are none
//       var recovered / completed / unreadable / missing: [String]
//       var changesAnything: Bool
//   enum ScreenRecorderClipProbe
//       static func durationSeconds(of:) async -> TimeInterval?
//
// Two kinds of orphan, and they are not the same thing:
//
// * a clip file with **no metadata at all** — a lost or never-written
//   `session.json`. Its index entry is rebuilt from the name and the file, and
//   its offset stays unknown, because the offset is the one value a file cannot
//   carry. The notice says *"start unknown"* rather than guessing a number.
// * an entry **with** metadata whose duration was never written — the app
//   crashed or was quit mid-clip. The duration and size are read off the file.
//
// Nothing here deletes. A file that cannot be opened is reported and kept:
// `RecordingStore`'s "nothing expires, rotates or prunes" guarantee covers video,
// and an unopenable file may still be recoverable by something else.

struct ScreenRecorderRecoveryReport: Equatable, Sendable {
    var sessionsChanged = 0
    /// Clip files that had no metadata and now have an index entry.
    var recovered: [String] = []
    /// Interrupted clips whose duration and size were filled in.
    var completed: [String] = []
    /// Files that could not be read. Reported, never deleted.
    var unreadable: [String] = []
    /// Index entries whose file is gone.
    var missing: [String] = []

    var needsAttention: Bool {
        !recovered.isEmpty || !completed.isEmpty || !unreadable.isEmpty || !missing.isEmpty
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        ScreenRecorderRecoveryReport(
            sessionsChanged: lhs.sessionsChanged + rhs.sessionsChanged,
            recovered: lhs.recovered + rhs.recovered,
            completed: lhs.completed + rhs.completed,
            unreadable: lhs.unreadable + rhs.unreadable,
            missing: lhs.missing + rhs.missing)
    }
}

struct ScreenRecorderRecoveryPlan: Equatable {
    var clips: [ScreenClip]?
    var recovered: [String] = []
    var completed: [String] = []
    var unreadable: [String] = []
    var missing: [String] = []

    /// True when the session's `screenClips` would actually change. The pass
    /// writes nothing otherwise, so a library full of healthy meetings is read
    /// at launch and never rewritten.
    func changesAnything(from existing: [ScreenClip]?) -> Bool { clips != existing }

    var report: ScreenRecorderRecoveryReport {
        ScreenRecorderRecoveryReport(sessionsChanged: 0, recovered: recovered,
                                     completed: completed, unreadable: unreadable, missing: missing)
    }

    /// `durations` holds whatever the probe could read, keyed by file name. A
    /// name that is absent, or maps to `nil`, is a file that could not be read.
    static func make(audit: ScreenClipAudit,
                     durations: [String: TimeInterval?]) -> ScreenRecorderRecoveryPlan {
        var plan = ScreenRecorderRecoveryPlan(clips: nil)
        plan.missing = audit.missingFiles
        var clips: [ScreenClip] = []
        for clip in audit.clips {
            var updated = clip
            // A clip with no metadata at all is "recovered"; one whose entry
            // exists but never got a duration was interrupted and is "completed".
            if audit.recoveredFromDisk.contains(clip.fileName) {
                plan.recovered.append(clip.fileName)
            }
            if !clip.isFinalized {
                if let probed = durations[clip.fileName] ?? nil, probed > 0 {
                    updated.durationSeconds = probed
                    if audit.unfinalized.contains(clip.fileName) {
                        plan.completed.append(clip.fileName)
                    }
                } else {
                    // Keep the entry exactly as it is. An unreadable file is a
                    // thing to tell the user about, not a thing to tidy away.
                    plan.unreadable.append(clip.fileName)
                }
            }
            clips.append(updated)
        }
        plan.clips = clips.isEmpty ? nil : clips
        return plan
    }
}

enum ScreenRecorderClipProbe {
    /// The real length of a clip file, or `nil` when it cannot be read — which
    /// is also what an interrupted, unfragmented file looks like.
    static func durationSeconds(of url: URL) async -> TimeInterval? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return nil }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }
}
