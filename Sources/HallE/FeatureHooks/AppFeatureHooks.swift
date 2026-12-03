import Foundation
import AppKit

/// Implements the agenda/notification feature seams. Recording runs straight
/// into the recording coordinator and never depends on a notes folder; only the
/// note actions use the Obsidian layer, and the UI hides them without a vault.
///
/// The collaborators are injected so tests can observe a call without driving
/// the capture stack or a modal; the defaults are the production paths.
@MainActor
final class AppFeatureHooks: FeatureHooks {
    private let vaultAvailable: @MainActor () -> Bool
    private let beginRecording: @MainActor (UnifiedEvent) -> Void
    private let beginCallRecording: @MainActor () -> Void
    private let isPreview: @MainActor () -> Bool

    init(vaultAvailable: @escaping @MainActor () -> Bool = { ObsidianVaultConfig.load() != nil && VaultAccess.isReachable() },
         beginRecording: @escaping @MainActor (UnifiedEvent) -> Void = { RecordingCoordinator.startRecording(for: $0) },
         beginCallRecording: @escaping @MainActor () -> Void = { RecordingCoordinator.startCallRecording() },
         isPreview: @escaping @MainActor () -> Bool = { DebugFixtures.isActive }) {
        self.vaultAvailable = vaultAvailable
        self.beginRecording = beginRecording
        self.beginCallRecording = beginCallRecording
        self.isPreview = isPreview
    }

    /// Preview fixtures are synthetic meetings: they must not reach the real
    /// notes folder, so the note actions stay hidden there as well.
    var canOpenObsidian: Bool { !isPreview() && vaultAvailable() }

    func prepareNote(for event: UnifiedEvent) {
        makeNote(for: event, open: true)
    }

    func openInObsidian(_ event: UnifiedEvent) {
        makeNote(for: event, open: true)
    }

    func startRecording(for event: UnifiedEvent) {
        guard !isPreview() else { Log.app.info("startRecording ignored: preview fixtures"); return }
        beginRecording(event)
    }

    func startCallRecording() {
        guard !isPreview() else { Log.app.info("startCallRecording ignored: preview fixtures"); return }
        beginCallRecording()
    }

    private func makeNote(for event: UnifiedEvent, open: Bool) {
        guard !isPreview() else { Log.app.info("prepareNote ignored: preview fixtures"); return }
        guard VaultAccess.isReachable() else {
            notifyVaultUnreachable(); return
        }
        guard let service = MeetingNoteService.make() else { return }
        Task.detached {
            do {
                let descriptor = try service.createOrFindMeetingNote(for: event, projectName: event.projectId)
                if open {
                    await MainActor.run {
                        LocalNoteOpener.open(vaultRelativePath: descriptor.vaultRelativePath)
                    }
                }
                Log.obsidian.info("meeting note ready (created=\(descriptor.wasCreated, privacy: .public))")
            } catch {
                Log.obsidian.error("note creation failed: \(error, privacy: .public)")
                await MainActor.run { self.notifyError(error) }
            }
        }
    }

    private func notifyVaultUnreachable() {
        let alert = NSAlert()
        alert.messageText = PublicUICopy.text("Notes folder not available", "La carpeta de notas no está disponible")
        alert.informativeText = PublicUICopy.text(
            "Choose your notes folder, or check that it still exists, in Settings → Privacy & data → Notes.",
            "Elige tu carpeta de notas, o comprueba que siga existiendo, en Ajustes → Privacidad y datos → Notas.")
        alert.runModal()
    }

    private func notifyError(_ error: Error) {
        Log.obsidian.error("obsidian error surfaced: \(error.localizedDescription, privacy: .public)")
    }
}
