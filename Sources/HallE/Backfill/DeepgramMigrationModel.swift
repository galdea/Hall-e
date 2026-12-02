import Foundation
import Observation

/// Drives the ADR 0004 migration gates in order. Each step is a separate,
/// explicit act: nothing here runs on launch, and no step is skipped by a
/// button being pressed out of order — the controller re-validates every gate.
///
/// `DeepgramMigrationSection`, the Settings view that drove these steps, was
/// never referenced by any pane and has been deleted. The gate sequence stays
/// here, beside the ops it calls, while the owner decides whether the migration
/// is still wanted; nothing runs it today.
@Observable @MainActor final class DeepgramMigrationModel {
    var manifestURL: URL?
    var manifest: HistoricalBackfillManifest?
    var selections: [DeepgramSampleSelection] = []
    var sampleReport: DeepgramABSampleReport?
    var reconciliation: HistoricalBackfillReconciliation?
    var acknowledgeDrift = false
    var status: String?
    var busy: String?

    /// Presence only: the query returns no secret data, so macOS never raises
    /// an authorization dialog, and repeated reads come from the warm cache.
    var keyStored: Bool { KeychainStore.exists(account: KeychainStore.deepgramTranscriptionAccount) }
    var audioConsent: Bool { AppPreferences.allowCloudAudioTranscription }
    var engineIsDeepgram: Bool {
        AppPreferences.transcriptionEngine == .deepgram || AppPreferences.transcriptionEngine == .auto
    }
    var drift: String? { manifest.flatMap(HistoricalBackfillController.baselineDrift) }
    var samplesApproved: Bool { manifest?.sampleReportsApprovedAt != nil }

    /// Gate 2. Hashes local artifacts only; sends nothing.
    func generateManifest() {
        do {
            let url = try HistoricalBackfillController.makeManifest()
            manifestURL = url
            manifest = try HistoricalBackfillController.loadManifest(url)
            acknowledgeDrift = false
            status = manifest.map {
                "\($0.items.count) recordings · \(Int($0.items.reduce(0) { $0 + $1.durationSeconds } / 60)) min · $\(String(format: "%.2f", $0.estimatedCostUSD)) estimated"
            }
        } catch { status = error.localizedDescription }
    }

    func selectSamples() {
        selections = DeepgramABSampleRunner.selectRepresentatives()
        status = selections.isEmpty
            ? "No recording has readable audio to sample."
            : "\(selections.count) representative recordings selected · $\(String(format: "%.2f", selections.reduce(0) { $0 + DeepgramConfiguration.estimatedCostUSD(duration: $1.durationSeconds) })) estimated"
    }

    /// Gate 4. Transcribes the samples into a review folder. It never replaces an
    /// active transcript, so a rejected sample leaves everything untouched.
    func runSamples() async {
        guard !selections.isEmpty else { status = "Select representative recordings first."; return }
        busy = "Transcribing \(selections.count) A/B samples with Deepgram…"
        defer { busy = nil }
        do {
            let report = try await DeepgramABSampleRunner.run(selections: selections)
            sampleReport = report
            let failed = report.outcomes.filter { !$0.succeeded }
            status = failed.isEmpty
                ? "\(report.outcomes.count) samples written · $\(String(format: "%.2f", report.billedEstimateUSD)) billed. Review comparison.md in each folder."
                : "\(report.outcomes.count - failed.count) succeeded, \(failed.count) failed: \(failed.compactMap(\.error).joined(separator: " / "))"
        } catch { status = error.localizedDescription }
    }

    /// Gate 5. Records that a person read the comparisons and accepted them.
    func acceptSamples() {
        guard let manifestURL, let report = sampleReport else {
            status = "Generate a manifest and run the A/B samples first."; return
        }
        do {
            try HistoricalBackfillController.recordABApproval(manifestURL: manifestURL,
                                                              sessionIDs: report.acceptedSessionIDs,
                                                              sampleReviewAccepted: true)
            manifest = try HistoricalBackfillController.loadManifest(manifestURL)
            status = "A/B acceptance recorded for \(report.acceptedSessionIDs.count) recordings."
        } catch { status = error.localizedDescription }
    }

    /// Gates 6–8. Serial, checkpointed after every recording, and it reuses any
    /// cached A/B response so a sampled recording is not paid for twice.
    func runBackfill() async {
        guard let manifestURL, let manifest else { status = "Generate a manifest first."; return }
        busy = "Re-transcribing \(manifest.items.count) recordings with Deepgram…"
        defer { busy = nil }
        do {
            let authorization = HistoricalBackfillController.makeAuthorization(
                for: manifest, approvedSpendUSD: manifest.estimatedCostUSD,
                samplesAccepted: manifest.sampleReportsApprovedAt != nil,
                acknowledgedBaselineDrift: acknowledgeDrift)
            try await HistoricalBackfillController.run(manifestURL: manifestURL, authorization: authorization)
            let reloaded = try HistoricalBackfillController.loadManifest(manifestURL)
            self.manifest = reloaded
            let value = HistoricalBackfillController.reconcile(reloaded)
            reconciliation = value
            status = "Completed \(value.completed)/\(value.expected) · failed \(value.failed) · ambiguous \(value.ambiguous) · skipped \(value.skipped)"
        } catch { status = error.localizedDescription }
    }
}
