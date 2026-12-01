import Foundation

/// Seams the agenda/notification UI calls. Recording is always available;
/// the note actions need a notes folder, which `canOpenObsidian` reports.
@MainActor
protocol FeatureHooks: AnyObject {
    func prepareNote(for event: UnifiedEvent)
    func openInObsidian(_ event: UnifiedEvent)
    func startRecording(for event: UnifiedEvent)
    func startCallRecording()
    var canOpenObsidian: Bool { get }
}

/// Global hook registry. One implementation is present from the first call:
/// recording must not wait for a notes folder to be chosen.
@MainActor
enum Features {
    static let current: FeatureHooks = AppFeatureHooks()
}
