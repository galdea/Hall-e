import Foundation

/// Which per-meeting note actions a row offers. Recording is not listed here
/// because it is never withheld: it writes to the recording library and only
/// attaches a note when one exists. The note actions need a reachable notes
/// folder, so they stay hidden until a vault is configured rather than appear
/// as buttons that cannot work.
struct MeetingActionAvailability: Equatable {
    let canPrepareNote: Bool
    let canOpenProjectNote: Bool

    init(vaultAvailable: Bool) {
        canPrepareNote = vaultAvailable
        canOpenProjectNote = vaultAvailable
    }

    @MainActor
    init(hooks: FeatureHooks = Features.current) {
        self.init(vaultAvailable: hooks.canOpenObsidian)
    }
}
