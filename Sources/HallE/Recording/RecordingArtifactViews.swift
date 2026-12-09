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
        if recorder.isRecording {
            VStack(alignment: .leading, spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { liveSources }
                    VStack(alignment: .leading, spacing: 4) { liveSources }
                }
                .font(.caption).padding(.horizontal, 12).padding(.vertical, 6)
                if let notice = recorder.noticeText { noticeRow(notice) }
                if screen.showsInBanner { ScreenRecordingBannerRow() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08))
        }
    }

    @ViewBuilder private var liveSources: some View {
        sourceLevel(PublicUICopy.text("Microphone", "Micrófono"), icon: "mic", power: recorder.microphonePowerDB)
        if recorder.expectsOutputAudio {
            sourceLevel(PublicUICopy.text("Mac audio", "Audio del Mac"), icon: "speaker.wave.2", power: recorder.outputPowerDB)
        } else {
            Label(PublicUICopy.text("Mac audio off", "Audio del Mac desactivado"), systemImage: "speaker.slash")
                .foregroundStyle(.secondary)
        }
    }

    private func sourceLevel(_ title: String, icon: String, power: Float?) -> some View {
        let signal = RecordingSignalLevel(powerDB: power)
        return Label { Text(title + " · " + signal.label).monospacedDigit() } icon: {
            Image(systemName: icon).foregroundStyle(signal == .noSamples ? Color.orange : Color.primary)
        }
        .accessibilityElement(children: .combine)
    }

    private func noticeRow(_ notice: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "record.circle.fill").foregroundStyle(.red)
            Text(notice).font(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if recorder.scheduledEndPromptVisible {
                Button(PublicUICopy.text("Extend 5 min", "Extender 5 min")) { recorder.extendScheduledEnd() }.controlSize(.small)
            } else if recorder.silencePromptVisible {
                Button(PublicUICopy.text("Keep", "Seguir")) { recorder.keepRecordingAfterSilence() }.controlSize(.small)
            } else if recorder.canRetryMeetingAudio {
                Button(PublicUICopy.text("Retry meeting audio", "Reintentar audio de la reunión")) { recorder.retryMeetingAudio() }.controlSize(.small)
            }
            Button(PublicUICopy.text("Stop", "Detener")) {
                // Through the center, never straight to the service: a running
                // clip has to be finalized first (ADR 0011 D3).
                ScreenRecordingCenter.stopMeetingRecording(
                    reason: recorder.scheduledEndPromptVisible ? .scheduledEnd : recorder.silencePromptVisible ? .silencePrompt : .manual)
            }.controlSize(.small).buttonStyle(.borderedProminent).tint(.red)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

/// A completed transcript can consist entirely of the microphone track. Keep
/// the recording source visible alongside playback and the calendar transcript.
private struct SavedAudioSourceNotice: View {
    let session: RecordingSession

    var body: some View {
        if session.isFinished, !session.isTextOnly,
           session.accountImport == nil, session.importedAudio == nil {
            if case .failed(let reason) = session.state {
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
            if let notice = session.audioCaptureNotice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            } else if session.systemAudioFileName == nil {
                Label(PublicUICopy.text("No Mac audio track was saved.", "No se guardó una pista de audio del Mac."),
                      systemImage: "speaker.slash").font(.caption).foregroundStyle(.secondary)
            }
        }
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
        // A session with no local audio (either arrived as text from phone/cloud
        // or had its local audio automatically removed after transcription was
        // confirmed) shows an honest status line instead of broken playback controls.
        if session.isTextOnly {
            VStack(alignment: .leading, spacing: 4) {
                Label(Self.noAudioSummary(session),
                      systemImage: session.wasAudioPruned ? "checkmark.circle" : "text.quote")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Text(Self.provenance(session))
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    if session.transcriptStatus == .completed {
                        Button(PublicUICopy.text("Open .md", "Abrir .md")) {
                            if let url = TranscriptMarkdownMaterializer.ensureMaterialized(for: session) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.link).font(.caption)
                    }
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
            SavedAudioSourceNotice(session: session)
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
                Button(PublicUICopy.text("Reveal", "Mostrar")) { NSWorkspace.shared.activateFileViewerSelecting([session.playbackURL]) }
                    .buttonStyle(.link).font(.caption)
            }
        }
    }

    /// Honest bilingual summary shown in place of playback controls when a
    /// session has no local audio files on disk.
    static func noAudioSummary(_ session: RecordingSession) -> String {
        if session.wasAudioPruned {
            return PublicUICopy.text(
                "Transcript saved · audio automatically deleted",
                "Transcripción guardada · audio eliminado automáticamente")
        }
        return PublicUICopy.text(
            "Transcript only · no audio was saved on this Mac",
            "Solo transcripción · no se guardó audio en este Mac")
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
        return session.stopReason.map {
            PublicUICopy.text("Stopped: \($0.displayName)", "Detenida: \($0.displayName)")
        } ?? PublicUICopy.text("Local recording", "Grabación local")
    }

    private static func fileDuration(_ session: RecordingSession) -> TimeInterval {
        (try? AVAudioPlayerDuration.duration(url: session.playbackURL)) ?? 0
    }
}

struct TranscriptReaderView: View {
    let session: RecordingSession
    @State private var query = ""
    @State private var showRetranscriptionConfirmation = false
    @State private var loaded: LoadedTranscript?
    @State private var loadedSessionID: UUID?
    @State private var durableCheckpoint: DurablePipelineCheckpoint?

    /// Cache key that changes whenever the recording switches or its transcript
    /// status/completion changes, triggering an off-main-actor reload.
    private var loadKey: String {
        let completed = session.transcriptionJob?.completedAt?.timeIntervalSinceReferenceDate ?? 0
        return "\(session.id.uuidString)|\(session.transcriptStatus.rawValue)|\(completed)|\(session.folderPath ?? "")"
    }

    private var activeLoaded: LoadedTranscript? {
        if loadedSessionID == session.id { return loaded }
        return TranscriptReadCache.cached(session)
    }

    /// What the three share actions are enabled by. A transcription that completed with
    /// no segments is a real state this view already names on screen — and a
    /// meeting in that state can still have video, whose notice is the one
    /// thing worth sharing. Gating on the raw transcript would disable the only
    /// button that could surface it (ADR 0011 D6).
    private func canShareTranscript(_ current: LoadedTranscript?) -> Bool {
        ScreenRecordingArtifacts.canShare(transcript: current?.text ?? "",
                                          clips: ScreenRecordingArtifacts.clips(for: session))
    }
    private func visibleText(_ loaded: LoadedTranscript?) -> String {
        guard let loaded else { return "" }
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return loaded.text }
        let matches = loaded.lines.filter { $0.localizedCaseInsensitiveContains(query) }
        return matches.isEmpty
            ? PublicUICopy.text("No transcript lines match “\(query)”.",
                                "Ninguna línea de la transcripción coincide con «\(query)».")
            : matches.joined(separator: "\n")
    }

    var body: some View {
        // Loaded once off the main actor via `.task(id:)` and cached, rather
        // than decoding `transcript.json` synchronously on every render or keystroke.
        let current = activeLoaded
        let transcript = current?.text ?? ""
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(PublicUICopy.text("Search transcript", "Buscar en la transcripción"), text: $query)
                    .textFieldStyle(.plain)
                // Offered only when there is audio to run again. On a text-only
                // session the button would confirm and then do nothing, so it
                // is replaced by the one-line reason it is unavailable.
                if session.transcriptStatus == .completed, !session.isTextOnly {
                    Button { showRetranscriptionConfirmation = true } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help(PublicUICopy.text("Re-transcribe recording", "Volver a transcribir la grabación"))
                }
                if let note = session.notePath {
                    Button { openNote(note) } label: { Image(systemName: "note.text") }
                        .buttonStyle(.borderless).help(PublicUICopy.text("Open meeting note", "Abrir la nota de la reunión"))
                }
            }
            // The three exits, at the top of the transcript rather than beside
            // the search field: Copy is the owner's first-named action and has
            // to read as a button, not as one more icon in a row of icons.
            // A public link and the meeting's photos both need a copy on the
            // service to point at — from auto-cloud transcription, phone sync,
            // or the Mac transcript archive.
            let archived = AccountAgendaModel.shared.shareTarget(for: session)
            let archivedMeeting = archived.flatMap { target in
                AccountAgendaModel.shared.cache.meetings.first { $0.id == target.meetingId }
            }
            let canOpenMarkdown: Bool = {
                guard !ImbaDurablePipelineFlag.isEnabled() else {
                    guard let checkpoint = durableCheckpoint else { return true }
                    return checkpoint.stage == .indexed || checkpoint.finalMarkdownPath != nil
                }
                return true
            }()
            TranscriptShareBar(document: {
                                   TranscriptShareBuilder.document(for: session,
                                                                   photos: archivedMeeting?.attachedPhotos ?? [])
                               },
                               isEnabled: canShareTranscript(current),
                               shareTarget: archived,
                               openMarkdown: canOpenMarkdown ? {
                                   TranscriptMarkdownMaterializer.ensureMaterialized(
                                       for: session,
                                       photos: archivedMeeting?.attachedPhotos ?? []
                                   )
                               } : nil)
            if let archivedMeeting { AccountMeetingPhotoStrip(meeting: archivedMeeting) }
            if session.wasAudioPruned {
                Text(MeetingTranscriptionAction.unavailable(.audioPruned).help)
                    .font(.caption).foregroundStyle(.secondary)
            } else if session.isTextOnly {
                Text(MeetingTranscriptionAction.unavailable(.textOnly).help)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let metadata = current?.providerMetadata {
                Text(PublicUICopy.text("Transcribed with \(metadata.provider.capitalized) · speaker labels are anonymous",
                                       "Transcrita con \(metadata.provider.capitalized) · las etiquetas de hablante son anónimas"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            if !transcript.isEmpty {
                if session.transcriptStatus != .completed {
                    Label(PublicUICopy.text("Partial transcript · some audio still needs processing", "Transcripción parcial · aún falta procesar parte del audio"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                ScrollView {
                    Text(visibleText(current)).font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minHeight: 150, maxHeight: 420)
                if session.transcriptStatus == .failed { TranscriptionRecoveryControls(session: session) }
            } else {
                Label(transcriptStatusText, systemImage: transcriptStatusSymbol)
                    .font(.caption).foregroundStyle(.secondary).padding(.vertical, 12)
                if session.transcriptStatus == .failed { TranscriptionRecoveryControls(session: session) }
            }
        }
        .task(id: loadKey) {
            let result = await TranscriptReadCache.loadAsync(session)
            let checkpoint = await RecordingCoordinator.durableCheckpoint(for: session.id)
            guard !Task.isCancelled else { return }
            loaded = result
            loadedSessionID = session.id
            durableCheckpoint = checkpoint
        }
        .onReceive(NotificationCenter.default.publisher(for: .halleRecordingChanged)) { _ in
            Task { @MainActor in
                durableCheckpoint = await RecordingCoordinator.durableCheckpoint(for: session.id)
            }
        }
        .confirmationDialog(PublicUICopy.text("Re-transcribe this recording?", "¿Volver a transcribir esta grabación?"),
                            isPresented: $showRetranscriptionConfirmation,
                            titleVisibility: .visible) {
            Button(PublicUICopy.text("Re-transcribe", "Volver a transcribir"), role: .destructive) {
                RecordingCoordinator.retranscribe(session: session)
            }
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) {}
        } message: {
            Text(PublicUICopy.text("The existing transcript will be replaced using the current engine and language settings.",
                                   "La transcripción existente se reemplazará usando el motor y el idioma actuales."))
        }
    }

    private var transcriptStatusText: String {
        switch session.transcriptStatus {
        // A held import (cloud cost not confirmed) is not in the queue, so
        // saying it is waiting would be untrue.
        case .pending: session.transcriptionJob?.status == .cancelled
            ? PublicUICopy.text("No transcription was requested; use Transcribe when you want one.",
                                "No se solicitó ninguna transcripción; usa Transcribir cuando quieras una.")
            : PublicUICopy.text("Transcript is waiting to be processed.",
                                "La transcripción está esperando a procesarse.")
        case .inProgress: PublicUICopy.text("Transcript is being generated…",
                                            "La transcripción se está generando…")
        case .completed: PublicUICopy.text("The completed transcript is empty.",
                                           "La transcripción terminada está vacía.")
        case .failed: PublicUICopy.text("Transcription failed; the recording remains available.",
                                        "La transcripción falló; la grabación sigue disponible.")
        }
    }
    private var transcriptStatusSymbol: String {
        session.transcriptStatus == .failed ? "exclamationmark.triangle" : "waveform"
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
            } else if job.status == .ambiguousBilling, let cloud = job.cloud,
                      cloud.provider != .speechmatics, CloudFallbackPolicy.requiresReview(cloud) {
                Button(PublicUICopy.text("Transcribe on this Mac", "Transcribir en este Mac")) {
                    do { try RecordingCoordinator.recoverDeepgramOnDevice(sessionID: session.id) }
                    catch { NSAlert(error: error).runModal() }
                }
                .disabled(!session.isFinished || !session.hasPlayableAudio || RecordingCoordinator.isProcessing(sessionID: session.id))
            }
            Text(TranscriptionErrorSanitizer.guidance(for: job.lastError))
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if job.status != .ambiguousBilling {
                    Button(PublicUICopy.text("Retry", "Reintentar")) { RecordingCoordinator.retry(session: session) }
                        .buttonStyle(.borderedProminent)
                    Button(PublicUICopy.text("Retry all failed", "Reintentar todas las fallidas")) { RecordingCoordinator.retryAll() }
                        .buttonStyle(.bordered)
                }
                Button(PublicUICopy.text("Reveal audio", "Mostrar el audio")) { NSWorkspace.shared.activateFileViewerSelecting([session.folderURL]) }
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
    private var region: String {
        checkpoint?.providerRegion?.uppercased()
            ?? PublicUICopy.text("unknown region", "región desconocida")
    }
    private var estimatedCost: String {
        String(format: "$%.2f", checkpoint?.estimatedCostUSD ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(PublicUICopy.text("Speechmatics may already have accepted this audio. Hall-e will not upload it again automatically.",
                                   "Puede que Speechmatics ya haya aceptado este audio. Hall-e no lo subirá otra vez de forma automática."))
                .font(.caption).foregroundStyle(.orange)
            HStack {
                Text(PublicUICopy.text("Original region: \(region)", "Región original: \(region)"))
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button(PublicUICopy.text("Open Speechmatics jobs", "Abrir los trabajos de Speechmatics")) {
                    NSWorkspace.shared.open(URL(string: "https://portal.speechmatics.com/")!)
                }.buttonStyle(.link).font(.caption)
            }
            HStack(spacing: 7) {
                TextField(PublicUICopy.text("Existing Speechmatics job ID", "ID de un trabajo existente de Speechmatics"),
                          text: $jobID)
                    .textFieldStyle(.roundedBorder).disabled(busy)
                Button(PublicUICopy.text("Verify and restore", "Verificar y restaurar")) { verify() }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || jobID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Button(PublicUICopy.text("I checked; upload a new attempt…", "Ya revisé; subir un intento nuevo…")) { showNewAttemptConfirmation = true }
                .buttonStyle(.bordered).disabled(busy)
            if let message { Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        .confirmationDialog(PublicUICopy.text("Upload this audio to Speechmatics again?",
                                              "¿Subir este audio a Speechmatics otra vez?"),
                            isPresented: $showNewAttemptConfirmation,
                            titleVisibility: .visible) {
            Button(PublicUICopy.text("Upload new attempt", "Subir un intento nuevo"), role: .destructive) { startNewAttempt() }
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) {}
        } message: {
            Text(PublicUICopy.text("You confirmed that no matching job exists in the \(region) account. The earlier request may still be charged, and this upload may create a second charge (estimated \(estimatedCost)). Existing transcript files will be kept unless a replacement completes.",
                                   "Confirmaste que no existe un trabajo equivalente en la cuenta de \(region). La solicitud anterior aún podría cobrarse, y esta subida podría generar un segundo cobro (estimado en \(estimatedCost)). Los archivos de transcripción existentes se conservarán salvo que se complete un reemplazo."))
        }
    }

    private func verify() {
        let id = jobID.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true
        message = PublicUICopy.text("Checking the job in Speechmatics \(region)…",
                                    "Revisando el trabajo en Speechmatics \(region)…")
        Task { @MainActor in
            do {
                let status = try await RecordingCoordinator.recoverSpeechmaticsJob(sessionID: session.id, jobID: id)
                message = PublicUICopy.text("Verified matching job (\(status)); retrieving its transcript…",
                                            "Trabajo equivalente verificado (\(status)); obteniendo su transcripción…")
                await RecordingCoordinator.resumeQueuedJobsWhenIdle()
            } catch {
                message = error.localizedDescription
            }
            busy = false
        }
    }

    private func startNewAttempt() {
        busy = true
        message = PublicUICopy.text("Starting the separately confirmed attempt…",
                                    "Iniciando el intento confirmado por separado…")
        Task { @MainActor in
            do {
                try RecordingCoordinator.authorizeNewSpeechmaticsAttempt(
                    sessionID: session.id, userConfirmedPossibleDuplicateCharge: true)
                await RecordingCoordinator.resumeQueuedJobsWhenIdle()
                message = PublicUICopy.text("Attempt queued. The existing transcript is kept until a replacement completes.",
                                            "Intento en cola. La transcripción existente se conserva hasta que se complete un reemplazo.")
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
                    Label(PublicUICopy.text("Recording", "Grabación"), systemImage: "waveform")
                        .tag(MeetingArtifactMode.recording)
                    Label(PublicUICopy.text("Transcript", "Transcripción"), systemImage: "text.quote")
                        .tag(MeetingArtifactMode.transcript)
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 250)
                Spacer()
                Button { mode = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help(PublicUICopy.text("Close", "Cerrar"))
            }
            if mode == .transcript {
                SavedAudioSourceNotice(session: session)
                TranscriptReaderView(session: session)
            } else {
                RecordingTransportView(session: session)
            }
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
        case .manual: PublicUICopy.text("manually", "manualmente")
        case .scheduledEnd: PublicUICopy.text("scheduled end", "fin programado")
        case .sourceEnded: PublicUICopy.text("audio source ended", "la fuente de audio terminó")
        case .silencePrompt: PublicUICopy.text("silence confirmation", "confirmación de silencio")
        case .recorderFinished: PublicUICopy.text("audio finished", "el audio terminó")
        case .recorderFailed: PublicUICopy.text("recorder error", "error del grabador")
        case .sharedSessionEnded: PublicUICopy.text("shared recording moved or disconnected",
                                                    "la grabación compartida se movió o se desconectó")
        }
    }
}
