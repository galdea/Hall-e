import SwiftUI
import AppKit
import AVFoundation

enum MeetingArtifactMode: String, CaseIterable, Identifiable {
    case recording, transcript
    var id: String { rawValue }
}

struct RecordingPromptBanner: View {
    @State private var recorder = RecordingService.shared
    @State private var screen = ScreenRecordingCenter.shared

    var body: some View {
        // The screen row widens the condition only while a clip is running or a
        // stream error is waiting to be read (ADR 0011 D7), so an ordinary
        // meeting's banner appears exactly as often as it does today.
        if recorder.isRecording, recorder.noticeText != nil || screen.showsInBanner {
            VStack(spacing: 0) {
                if let notice = recorder.noticeText { noticeRow(notice) }
                if screen.showsInBanner { ScreenRecordingBannerRow() }
            }
            .background(Color.red.opacity(0.08))
        }
    }

    private func noticeRow(_ notice: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "record.circle.fill").foregroundStyle(.red)
            Text(notice).font(.caption).lineLimit(2)
            Spacer()
            if recorder.scheduledEndPromptVisible {
                Button("Extend 5 min") { recorder.extendScheduledEnd() }.controlSize(.small)
            } else if recorder.silencePromptVisible {
                Button("Keep") { recorder.keepRecordingAfterSilence() }.controlSize(.small)
            } else if recorder.canRetryMeetingAudio {
                Button(PublicUICopy.text("Retry meeting audio", "Reintentar audio de la reunión")) { recorder.retryMeetingAudio() }.controlSize(.small)
            }
            Button("Stop") {
                // Through the center, never straight to the service: a running
                // clip has to be finalized first (ADR 0011 D3).
                ScreenRecordingCenter.stopMeetingRecording(
                    reason: recorder.scheduledEndPromptVisible ? .scheduledEnd : recorder.silencePromptVisible ? .silencePrompt : .manual)
            }.controlSize(.small).buttonStyle(.borderedProminent).tint(.red)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

struct RecordingTransportView: View {
    let session: RecordingSession
    @State private var playback = RecordingPlaybackService.shared
    @State private var seekingValue: TimeInterval = 0
    @State private var isSeeking = false

    private var active: Bool { playback.activeSessionID == session.id }
    private var current: TimeInterval { active ? playback.currentTime : 0 }
    private var duration: TimeInterval { active ? playback.duration : Self.fileDuration(session) }

    var body: some View {
        // A session delivered as text has no transport to show. One line says
        // why, in place of controls that would do nothing, and it carries the
        // provenance the transport would otherwise have shown.
        if session.isTextOnly {
            VStack(alignment: .leading, spacing: 4) {
                Label(PublicUICopy.text("Transcript only · no audio was saved on this Mac",
                                        "Solo transcripción · no se guardó audio en esta Mac"),
                      systemImage: "text.quote")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text(Self.provenance(session))
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button(PublicUICopy.text("Reveal", "Mostrar")) {
                        NSWorkspace.shared.activateFileViewerSelecting([session.folderURL])
                    }
                    .buttonStyle(.link).font(.caption)
                }
            }
        } else {
            transport
        }
    }

    private var transport: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                Button { playback.toggle(session) } label: {
                    Image(systemName: active && playback.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 18)
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                Slider(value: Binding(get: { isSeeking ? seekingValue : current }, set: { seekingValue = $0 }),
                       in: 0...max(1, duration), onEditingChanged: { editing in
                    isSeeking = editing
                    if !editing { playback.seek(to: seekingValue) }
                })
                Text("\((isSeeking ? seekingValue : current).artifactDuration) / \(duration.artifactDuration)")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary).frame(width: 82)
            }
            if active, let error = playback.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Text(Self.provenance(session))
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([session.playbackURL]) }
                    .buttonStyle(.link).font(.caption)
            }
        }
    }

    /// Where this session came from, in the one short line the badge has room
    /// for. An account import names the processor when the service named one,
    /// the way a file import names the file it came from.
    static func provenance(_ session: RecordingSession) -> String {
        // A session can carry both, when an account recording was recognised as
        // audio already imported from a file (ADR 0009 §11). The file is what
        // the playing audio actually came from, so it keeps the line.
        if let file = session.importedAudio {
            return PublicUICopy.text("Imported from \(file.originalFileName)",
                                     "Importado desde \(file.originalFileName)")
        }
        if let account = session.accountImport {
            if let provider = account.provider, !provider.isEmpty {
                return PublicUICopy.text("Imported from your account · \(provider.capitalized)",
                                         "Importado desde tu cuenta · \(provider.capitalized)")
            }
            return PublicUICopy.text("Imported from your account", "Importado desde tu cuenta")
        }
        return session.stopReason.map { "Stopped: \($0.displayName)" } ?? "Local recording"
    }

    private static func fileDuration(_ session: RecordingSession) -> TimeInterval {
        (try? AVAudioPlayerDuration.duration(url: session.playbackURL)) ?? 0
    }
}

struct TranscriptReaderView: View {
    let session: RecordingSession
    @State private var query = ""
    @State private var showRetranscriptionConfirmation = false

    private var transcript: String { TranscriptStore.load(session)?.speakerLabeledText ?? "" }
    /// What leaves the app. The on-screen reader and the search above it stay
    /// the transcript alone; anything copied or exported carries the
    /// screen-recording notice on top, because that copy is exactly what gets
    /// pasted into a chat with an AI (ADR 0011 D6).
    private var transcriptForSharing: String {
        ScreenRecordingArtifacts.withNotice(transcript,
                                            clips: ScreenRecordingArtifacts.clips(for: session))
    }
    /// What Copy and Export are enabled by. A transcription that completed with
    /// no segments is a real state this view already names on screen — and a
    /// meeting in that state can still have video, whose notice is the one
    /// thing worth sharing. Gating on the raw transcript would disable the only
    /// button that could surface it (ADR 0011 D6).
    private var canShareTranscript: Bool {
        ScreenRecordingArtifacts.canShare(transcript: transcript,
                                          clips: ScreenRecordingArtifacts.clips(for: session))
    }
    private var visibleText: String {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return transcript }
        let matches = transcript.components(separatedBy: .newlines).filter {
            $0.localizedCaseInsensitiveContains(query)
        }
        return matches.isEmpty ? "No transcript lines match “\(query)”." : matches.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search transcript", text: $query).textFieldStyle(.plain)
                Button { copyTranscript() } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).help("Copy transcript")
                    .disabled(!canShareTranscript)
                Button { exportTranscript() } label: { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.borderless).help("Export transcript")
                    .disabled(!canShareTranscript)
                // Offered only when there is audio to run again. On a text-only
                // session the button would confirm and then do nothing, so it
                // is replaced by the one-line reason it is unavailable.
                if session.transcriptStatus == .completed, !session.isTextOnly {
                    Button { showRetranscriptionConfirmation = true } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Re-transcribe recording")
                }
                if let note = session.notePath {
                    Button { openNote(note) } label: { Image(systemName: "note.text") }
                        .buttonStyle(.borderless).help("Open meeting note")
                }
            }
            if session.isTextOnly {
                Text(MeetingTranscriptionAction.unavailable(.textOnly).help)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let metadata = TranscriptStore.load(session)?.providerMetadata {
                Text("Transcribed with \(metadata.provider.capitalized) · speaker labels are anonymous")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            if !transcript.isEmpty {
                if session.transcriptStatus != .completed {
                    Label(PublicUICopy.text("Partial transcript · some audio still needs processing", "Transcripción parcial · aún falta procesar parte del audio"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                ScrollView {
                    Text(visibleText).font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minHeight: 150, maxHeight: 420)
                if session.transcriptStatus == .failed { TranscriptionRecoveryControls(session: session) }
            } else {
                Label(transcriptStatusText, systemImage: transcriptStatusSymbol)
                    .font(.caption).foregroundStyle(.secondary).padding(.vertical, 12)
                if session.transcriptStatus == .failed { TranscriptionRecoveryControls(session: session) }
            }
        }
        .confirmationDialog("Re-transcribe this recording?", isPresented: $showRetranscriptionConfirmation,
                            titleVisibility: .visible) {
            Button("Re-transcribe", role: .destructive) {
                RecordingCoordinator.retranscribe(session: session)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The existing transcript will be replaced using the current engine and language settings.")
        }
    }

    private var transcriptStatusText: String {
        switch session.transcriptStatus {
        // A held import (cloud cost not confirmed) is not in the queue, so
        // saying it is waiting would be untrue.
        case .pending: session.transcriptionJob?.status == .cancelled
            ? "No transcription was requested; use Transcribe when you want one."
            : "Transcript is waiting to be processed."
        case .inProgress: "Transcript is being generated…"
        case .completed: "The completed transcript is empty."
        case .failed: "Transcription failed; the recording remains available."
        }
    }
    private var transcriptStatusSymbol: String {
        session.transcriptStatus == .failed ? "exclamationmark.triangle" : "waveform"
    }
    private func exportTranscript() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Hall-e transcript.txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let shared = transcriptForSharing
        guard !shared.isEmpty else { return }
        do { try shared.write(to: url, atomically: true, encoding: .utf8) }
        catch { NSAlert(error: error).runModal() }
    }

    private func copyTranscript() {
        let shared = transcriptForSharing
        guard !shared.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(shared, forType: .string)
    }
    private func openNote(_ relative: String) {
        guard let root = VaultAccess.currentVaultURL() else { return }
        let folder = ObsidianVaultConfig.load()?.subfolderName ?? "Hall-e"
        NSWorkspace.shared.open(root.appendingPathComponent(folder).appendingPathComponent(relative))
    }
}

/// Actionable recovery for a durable transcription failure. The retry always
/// starts from the persisted audio/checkpoints, never from an in-memory task.
struct TranscriptionRecoveryControls: View {
    let session: RecordingSession

    private var job: TranscriptionJob { session.transcriptionJob ?? .legacy(status: session.transcriptStatus) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = job.lastError, !error.isEmpty {
                Text(error).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if job.status == .ambiguousBilling, job.cloud?.provider == .speechmatics {
                AmbiguousSpeechmaticsRecovery(session: session)
            }
            Text(TranscriptionErrorSanitizer.guidance(for: job.lastError))
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if job.status != .ambiguousBilling {
                    Button("Retry") { RecordingCoordinator.retry(session: session) }
                        .buttonStyle(.borderedProminent)
                    Button("Retry all failed") { RecordingCoordinator.retryAll() }
                        .buttonStyle(.bordered)
                }
                Button("Reveal audio") { NSWorkspace.shared.activateFileViewerSelecting([session.folderURL]) }
                    .buttonStyle(.bordered)
            }
        }
        .padding(9)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct AmbiguousSpeechmaticsRecovery: View {
    let session: RecordingSession
    @State private var jobID = ""
    @State private var busy = false
    @State private var message: String?
    @State private var showNewAttemptConfirmation = false

    private var checkpoint: CloudTranscriptionJob? { session.transcriptionJob?.cloud }
    private var region: String { checkpoint?.providerRegion?.uppercased() ?? "unknown region" }
    private var estimatedCost: String {
        String(format: "$%.2f", checkpoint?.estimatedCostUSD ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Speechmatics may already have accepted this audio. Hall-e will not upload it again automatically.")
                .font(.caption).foregroundStyle(.orange)
            HStack {
                Text("Original region: \(region)").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Open Speechmatics jobs") {
                    NSWorkspace.shared.open(URL(string: "https://portal.speechmatics.com/")!)
                }.buttonStyle(.link).font(.caption)
            }
            HStack(spacing: 7) {
                TextField("Existing Speechmatics job ID", text: $jobID)
                    .textFieldStyle(.roundedBorder).disabled(busy)
                Button("Verify and restore") { verify() }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || jobID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Button("I checked; upload a new attempt…") { showNewAttemptConfirmation = true }
                .buttonStyle(.bordered).disabled(busy)
            if let message { Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        .confirmationDialog("Upload this audio to Speechmatics again?", isPresented: $showNewAttemptConfirmation,
                            titleVisibility: .visible) {
            Button("Upload new attempt", role: .destructive) { startNewAttempt() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You confirmed that no matching job exists in the \(region) account. The earlier request may still be charged, and this upload may create a second charge (estimated \(estimatedCost)). Existing transcript files will be kept unless a replacement completes.")
        }
    }

    private func verify() {
        let id = jobID.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true; message = "Checking the job in Speechmatics \(region)…"
        Task { @MainActor in
            do {
                let status = try await RecordingCoordinator.recoverSpeechmaticsJob(sessionID: session.id, jobID: id)
                message = "Verified matching job (\(status)); retrieving its transcript…"
                await RecordingCoordinator.resumeQueuedJobsWhenIdle()
            } catch {
                message = error.localizedDescription
            }
            busy = false
        }
    }

    private func startNewAttempt() {
        busy = true; message = "Starting the separately confirmed attempt…"
        Task { @MainActor in
            do {
                try RecordingCoordinator.authorizeNewSpeechmaticsAttempt(
                    sessionID: session.id, userConfirmedPossibleDuplicateCharge: true)
                await RecordingCoordinator.resumeQueuedJobsWhenIdle()
                message = "Attempt queued. The existing transcript is kept until a replacement completes."
            } catch {
                message = error.localizedDescription
            }
            busy = false
        }
    }
}

struct MeetingArtifactPanel: View {
    let session: RecordingSession
    @Binding var mode: MeetingArtifactMode?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Picker("", selection: Binding(get: { mode ?? .recording }, set: { mode = $0 })) {
                    Label("Recording", systemImage: "waveform").tag(MeetingArtifactMode.recording)
                    Label("Transcript", systemImage: "text.quote").tag(MeetingArtifactMode.transcript)
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 250)
                Spacer()
                Button { mode = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Close")
            }
            if mode == .transcript { TranscriptReaderView(session: session) }
            else { RecordingTransportView(session: session) }
        }
        .padding(10)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
    }
}

private enum AVAudioPlayerDuration {
    static func duration(url: URL) throws -> TimeInterval {
        try AVAudioPlayer(contentsOf: url).duration
    }
}

private extension TimeInterval {
    var artifactDuration: String {
        guard isFinite else { return "00:00" }
        let seconds = max(0, Int(self))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

private extension RecordingStopReason {
    var displayName: String {
        switch self {
        case .manual: "manually"
        case .scheduledEnd: "scheduled end"
        case .sourceEnded: "audio source ended"
        case .silencePrompt: "silence confirmation"
        case .recorderFinished: "audio finished"
        case .recorderFailed: "recorder error"
        case .sharedSessionEnded: "shared recording moved or disconnected"
        }
    }
}
