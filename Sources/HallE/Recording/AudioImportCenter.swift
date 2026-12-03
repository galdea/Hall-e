import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// App-side entry point for "Import audio files…" and drag-and-drop. It binds
/// `AudioImporter` to the real library and project list, assigns sidecar
/// projects through `ProjectAssignmentStore`, and then wakes the existing
/// transcription queue. It adds no provider call of its own: whether a cloud
/// engine runs, and under which consent and spend guard, is decided by
/// `RecordingCoordinator` exactly as for a finished recording.
@MainActor
@Observable
final class AudioImportCenter {
    static let shared = AudioImportCenter()

    /// Everything an import touches beyond its own logic. The defaults bind
    /// the real library, project list, engine resolution and transcription
    /// queue; tests replace them with temporary directories and fakes, so the
    /// batch queue and the cost confirmation can be exercised without the
    /// app's library, preferences, Keychain or any provider call.
    @MainActor
    struct Dependencies {
        var recordingsRoot: () -> URL = { AppPaths.recordingsDir }
        var projects: () -> [Project] = { AliasStore.shared.projects }
        var existingSessions: (URL) -> [RecordingSession] = { root in
            if let owner = AccountAgendaModel.shared.partition {
                return (try? RecordingStore.accountSessions(in: root, partition: owner, database: .shared)) ?? []
            }
            return DebugFixtures.bypassSignIn ? RecordingStore.sessions(in: root) : []
        }
        var ownerPartition: () -> String? = { AccountAgendaModel.shared.partition }
        var accountEmail: () -> String = { AppPreferences.primaryAccountEmail ?? "" }
        /// The engine the queue would pick for these new jobs, resolved before
        /// anything is copied so a cloud batch can be held back.
        /// Async: resolving it asks the Keychain which cloud providers are
        /// configured, which must not block the main actor.
        var resolveEngine: () async -> SolvedTranscriptionEngine = { await AudioImportCenter.liveEngine() }
        var assignProjects: (AudioImportReport, [RecordingSession]) async -> AudioImportReport = { report, sessions in
            var copy = report
            await AudioImportCenter.assignProjects(&copy, sessions: sessions,
                                                   store: ProjectAssignmentStore(database: .shared, aliasStore: .shared,
                                                                                 didAssign: {}))
            return copy
        }
        var wakeQueue: () async -> Void = { await RecordingCoordinator.resumeQueuedJobsWhenIdle() }
        /// Queues one held session through the ordinary manual path, so
        /// consent, the monthly spend guard and the retry rules are the same
        /// ones a recording goes through.
        var requestTranscription: (UUID) -> Void = { RecordingCoordinator.requestTranscription(sessionID: $0) }
        var didFinish: () -> Void = {
            NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
            WorkspaceWindowController.shared.show()
        }
    }

    /// What the window is showing about the last import.
    enum Presentation: Equatable {
        /// A cloud engine would run: the estimate is shown and nothing is
        /// queued until the user says so.
        case confirmCloud(AudioImportCostEstimate, AudioImportReport)
        /// `held` means the user said "Not now": the recordings are in the
        /// library, waiting for the Transcribe button on each one.
        case summary(AudioImportReport, held: Bool)

        var report: AudioImportReport {
            switch self {
            case .confirmCloud(_, let report): report
            case .summary(let report, _): report
            }
        }
    }

    let dependencies: Dependencies
    private(set) var isImporting = false
    /// The sheet shows while this is set. Kept here, not in a view, because
    /// the workspace root is rebuilt when the app language changes. One value
    /// for both sheets: two `.sheet` modifiers on the same view do not stack.
    private var reportOwner: String?
    private var lastPresentation: Presentation?
    var presentation: Presentation? {
        get { reportOwner == dependencies.ownerPartition() ? lastPresentation : nil }
        set { reportOwner = dependencies.ownerPartition(); lastPresentation = newValue }
    }
    private let requiresAccount: Bool
    private var pending: [(files: [URL], owner: String?)] = []
    private var drainTask: Task<Void, Never>?

    /// Nil means the live dependencies; the default value cannot be written in
    /// the signature because it is main-actor isolated.
    init(dependencies: Dependencies? = nil) {
        requiresAccount = dependencies == nil && !DebugFixtures.bypassSignIn
        self.dependencies = dependencies ?? Dependencies()
    }

    static func liveEngine() async -> SolvedTranscriptionEngine {
        await TranscriptionEngineResolver.resolve(preference: AppPreferences.transcriptionEngine,
                                                  language: AppPreferences.transcriptionLanguage,
                                                  availability: RecordingCoordinator.cloudAvailability())
    }

    func chooseFiles() {
        WorkspaceWindowController.shared.show()
        let owner = dependencies.ownerPartition()
        guard !requiresAccount || owner != nil else { return }
        let panel = NSOpenPanel()
        panel.title = PublicUICopy.text("Import audio files", "Importar archivos de audio")
        panel.message = PublicUICopy.text(
            "Hall-e copies each file into its library and transcribes it with your current settings. The originals are not changed. Select any .halle.json sidecars together with their audio.",
            "Hall-e copia cada archivo a su biblioteca y lo transcribe con tu configuración actual. Los originales no se modifican. Selecciona los archivos .halle.json junto con su audio.")
        panel.prompt = PublicUICopy.text("Import", "Importar")
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        // JSON is selectable so `.halle.json` sidecars can be picked with their
        // audio: the sandboxed App Store build can read only what the user
        // selected or dropped, not a sibling file next to it.
        panel.allowedContentTypes = AudioImportFormat.supportedExtensions.sorted()
            .compactMap { UTType(filenameExtension: $0) } + [.json]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, dependencies.ownerPartition() == owner else { return }
        importFiles(panel.urls)
    }

    /// Batches are processed one at a time, so a drop during a menu import
    /// cannot race the duplicate check.
    func importFiles(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        let owner = dependencies.ownerPartition()
        guard !files.isEmpty, !requiresAccount || owner != nil else { return }
        pending.append((files, owner))
        guard !isImporting else { return }
        isImporting = true
        drainTask = Task {
            while let batch = pending.first { await drain(owner: batch.owner) }
            isImporting = false
        }
    }

    /// Waits for every queued batch, including one appended while another was
    /// running. Used by tests; the app observes `isImporting` instead.
    func waitForImports() async {
        while isImporting { await drainTask?.value }
    }

    private func drain(owner: String?) async {
        var total = AudioImportReport()
        // Resolved once, before anything is copied: a cloud batch is written
        // held, so there is no window in which another wake-up could upload it
        // before the user has seen the estimate.
        let engine = await dependencies.resolveEngine()
        // An import started while an estimate is still on screen replaces that
        // sheet. Fold the waiting files into the new question so they are not
        // left held without one. (With an on-device engine there is no
        // question to fold into; those files stay held, and each one still has
        // its own Transcribe button.)
        var carried = AudioImportReport()
        if case .confirmCloud(_, let waiting)? = presentation, engine.isCloud { carried = waiting }
        while let first = pending.first, first.owner == owner {
            let batch = pending.removeFirst()
            guard owner == dependencies.ownerPartition() else { continue }
            let root = dependencies.recordingsRoot()
            var importer = AudioImporter(recordingsRoot: root,
                                         projects: dependencies.projects(),
                                         existingSessions: dependencies.existingSessions(root),
                                         accountEmail: dependencies.accountEmail(), ownerPartition: owner)
            importer.holdTranscription = engine.isCloud
            let result = await importer.importFiles(batch.files)
            guard owner == dependencies.ownerPartition() else { continue }
            total.merge(await dependencies.assignProjects(result, importer.existingSessions))
        }
        guard owner == dependencies.ownerPartition() else { return }
        var shown = carried
        shown.merge(total)
        if let estimate = AudioImportCostEstimate.make(engine: engine, files: shown.imported) {
            Log.rec.info("imported \(shown.imported.count, privacy: .public) audio file(s); awaiting cloud confirmation")
            presentation = .confirmCloud(estimate, shown)
        } else {
            if !shown.imported.isEmpty {
                Log.rec.info("imported \(shown.imported.count, privacy: .public) audio file(s); waking transcription queue")
                let wake = dependencies.wakeQueue
                Task { await wake() }
            }
            presentation = .summary(shown, held: false)
        }
        dependencies.didFinish()
    }

    /// "Transcribe": queue each held session through the normal manual path.
    func confirmCloudTranscription() {
        guard case .confirmCloud(_, let report) = presentation else { return }
        Log.rec.info("cloud transcription confirmed for \(report.imported.count, privacy: .public) imported file(s)")
        for item in report.imported { dependencies.requestTranscription(item.sessionID) }
        presentation = .summary(report, held: false)
    }

    /// "Not now": the imports stay in the library un-queued. Nothing is
    /// uploaded, and each recording's own Transcribe button still works.
    func declineCloudTranscription() {
        guard case .confirmCloud(_, let report) = presentation else { return }
        Log.rec.info("cloud transcription declined for \(report.imported.count, privacy: .public) imported file(s)")
        presentation = .summary(report, held: true)
    }

    /// Writes through the same store the project chooser uses. The app passes
    /// a no-op `didAssign`: the default schedules a provider-backed refresh of
    /// every project per file, before any transcript exists to summarise.
    static func assignProjects(_ report: inout AudioImportReport, sessions: [RecordingSession],
                               store: ProjectAssignmentStore) async {
        for index in report.imported.indices {
            let item = report.imported[index]
            guard let projectID = item.projectID,
                  let event = sessions.first(where: { $0.id == item.sessionID })?.eventSnapshot else { continue }
            do {
                try await store.assign(projectID: projectID, to: event, rememberFuture: false)
            } catch {
                report.imported[index].projectID = nil
                report.imported[index].projectProblem = PublicUICopy.text(
                    "Could not assign project “\(item.projectName ?? projectID)”: \(error.localizedDescription)",
                    "No se pudo asignar el proyecto “\(item.projectName ?? projectID)”: \(error.localizedDescription)")
            }
        }
    }
}

/// Drop target and summary sheet for the workspace window.
struct AudioImportSupport: ViewModifier {
    @State private var center = AudioImportCenter.shared
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return false }
                center.importFiles(files)
                return true
            } isTargeted: { isTargeted = $0 }
            .overlay {
                if isTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                        .overlay {
                            Label(PublicUICopy.text("Drop audio files to import them", "Suelta archivos de audio para importarlos"),
                                  systemImage: "square.and.arrow.down")
                                .font(.title3.weight(.semibold))
                                .padding(14)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        }
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .sheet(isPresented: Binding(get: { center.presentation != nil },
                                        set: { if !$0 { center.presentation = nil } })) {
                switch center.presentation {
                case .confirmCloud(let estimate, _):
                    // Dismissing without choosing leaves the imports held:
                    // nothing is uploaded until the user asks for it.
                    AudioImportCostConfirmationView(estimate: estimate,
                                                    onTranscribe: { center.confirmCloudTranscription() },
                                                    onNotNow: { center.declineCloudTranscription() })
                case .summary(let report, let held):
                    AudioImportSummaryView(report: report, held: held) { center.presentation = nil }
                case nil:
                    EmptyView()
                }
            }
    }
}

struct AudioImportImportButton: View {
    @State private var center = AudioImportCenter.shared

    var body: some View {
        Button { center.chooseFiles() } label: {
            Label(center.isImporting ? PublicUICopy.text("Importing…", "Importando…")
                                     : PublicUICopy.text("Import audio files…", "Importar archivos de audio…"),
                  systemImage: "square.and.arrow.down")
        }
        .disabled(center.isImporting)
        .help(PublicUICopy.text("Import audio files, or drop them on this window",
                                "Importa archivos de audio o suéltalos en esta ventana"))
    }
}

/// Shown after the files are copied and before anything is queued, when the
/// engine the queue would use sends audio to a paid provider. The numbers come
/// from the same rate constants the spend ledger records, and nothing is
/// reserved or uploaded while this sheet is up.
struct AudioImportCostConfirmationView: View {
    let estimate: AudioImportCostEstimate
    let onTranscribe: () -> Void
    let onNotNow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(PublicUICopy.text("Transcribe these recordings in the cloud?",
                                     "¿Transcribir estas grabaciones en la nube?"),
                  systemImage: "cloud")
                .font(.title2.weight(.semibold))
            Text(PublicUICopy.text(
                "The files are already in your library. Transcribing them with \(estimate.engine.displayName) uploads their audio and is charged to your account.",
                "Los archivos ya están en tu biblioteca. Transcribirlos con \(estimate.engine.displayName) sube su audio y se cobra a tu cuenta."))
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text(PublicUICopy.text("Files", "Archivos")).foregroundStyle(.secondary)
                    Text("\(estimate.fileCount)")
                }
                GridRow {
                    Text(PublicUICopy.text("Total audio", "Audio total")).foregroundStyle(.secondary)
                    Text(estimate.durationText)
                }
                GridRow {
                    Text(PublicUICopy.text("Estimated cost", "Costo estimado")).foregroundStyle(.secondary)
                    Text(estimate.costText).fontWeight(.semibold)
                }
            }
            Text(PublicUICopy.text(
                "This is an estimate from the provider's published rate, not a quote. Your monthly spending limit still applies.",
                "Es una estimación según la tarifa publicada del proveedor, no un precio final. Tu límite de gasto mensual se sigue aplicando."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(PublicUICopy.text("Not now", "Ahora no")) { onNotNow() }
                    .keyboardShortcut(.cancelAction)
                Button(PublicUICopy.text("Transcribe", "Transcribir")) { onTranscribe() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(minWidth: 460, idealWidth: 500)
    }
}

struct AudioImportSummaryView: View {
    let report: AudioImportReport
    /// The user chose "Not now": say the recordings are waiting instead of
    /// claiming a transcription is queued.
    var held = false
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(PublicUICopy.text("Import finished", "Importación terminada"), systemImage: "square.and.arrow.down")
                .font(.title2.weight(.semibold))
            HStack(spacing: 8) {
                HalleStatusBadge(text: PublicUICopy.text("\(report.imported.count) imported", "\(report.imported.count) importados"),
                                 tone: report.imported.isEmpty ? .neutral : .success)
                HalleStatusBadge(text: PublicUICopy.text("\(report.duplicates.count) duplicates skipped", "\(report.duplicates.count) duplicados omitidos"),
                                 tone: .neutral)
                HalleStatusBadge(text: PublicUICopy.text("\(report.unsupported.count) unsupported", "\(report.unsupported.count) no compatibles"),
                                 tone: report.unsupported.isEmpty ? .neutral : .warning)
                HalleStatusBadge(text: PublicUICopy.text("\(report.failed.count) failed", "\(report.failed.count) con error"),
                                 tone: report.failed.isEmpty ? .neutral : .error)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !report.imported.isEmpty {
                        section(PublicUICopy.text("Imported", "Importados")) {
                            ForEach(report.imported, id: \.sessionID) { item in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).fontWeight(.medium)
                                    Text([item.fileName, item.projectName].compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let problem = item.projectProblem {
                                        Label(problem, systemImage: "exclamationmark.triangle")
                                            .font(.caption).foregroundStyle(.orange)
                                    }
                                    if let note = item.sidecarNote {
                                        Label(note, systemImage: "doc.badge.gearshape")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    skipped(PublicUICopy.text("Already in the library", "Ya estaban en la biblioteca"), report.duplicates)
                    skipped(PublicUICopy.text("Not supported", "No compatibles"), report.unsupported)
                    skipped(PublicUICopy.text("Could not import", "No se pudieron importar"), report.failed)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !report.imported.isEmpty {
                Text(held
                     ? PublicUICopy.text(
                        "Nothing was sent for transcription. Each recording is in your library with a Transcribe button, which uses your current engine, consent and spending settings.",
                        "No se envió nada a transcribir. Cada grabación está en tu biblioteca con un botón Transcribir, que usa tu motor, consentimiento y límite de gasto actuales.")
                     : PublicUICopy.text(
                        "Transcription is queued with your current engine, consent and spending settings. Progress and any error appear on each recording, where you can retry.",
                        "La transcripción quedó en cola con tu motor, consentimiento y límite de gasto actuales. El progreso y cualquier error aparecen en cada grabación, donde puedes reintentar."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if let first = report.imported.first {
                    Button(PublicUICopy.text("Show recording", "Ver grabación")) {
                        onDone()
                        WorkspaceWindowController.shared.showRecording(id: first.sessionID)
                    }
                }
                Button(PublicUICopy.text("Done", "Listo")) { onDone() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 320, idealHeight: 420)
    }

    @ViewBuilder
    private func skipped(_ title: String, _ items: [AudioImportReport.Skipped]) -> some View {
        if !items.isEmpty {
            section(title) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.fileName).fontWeight(.medium)
                        Text(item.reason).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }
}
