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

    private(set) var isImporting = false
    /// The summary sheet shows while this is set. Kept here, not in a view,
    /// because the workspace root is rebuilt when the app language changes.
    var report: AudioImportReport?

    private var pending: [[URL]] = []

    func chooseFiles() {
        WorkspaceWindowController.shared.show()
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
        guard panel.runModal() == .OK else { return }
        importFiles(panel.urls)
    }

    /// Batches are processed one at a time, so a drop during a menu import
    /// cannot race the duplicate check.
    func importFiles(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        pending.append(files)
        guard !isImporting else { return }
        isImporting = true
        Task { await drain() }
    }

    private func drain() async {
        var total = AudioImportReport()
        while !pending.isEmpty {
            let batch = pending.removeFirst()
            var importer = AudioImporter(recordingsRoot: AppPaths.recordingsDir,
                                         projects: AliasStore.shared.projects,
                                         existingSessions: RecordingStore.allSessions(),
                                         accountEmail: AppPreferences.primaryAccountEmail ?? "")
            var result = await importer.importFiles(batch)
            await Self.assignProjects(&result, sessions: importer.existingSessions,
                                      store: ProjectAssignmentStore(database: .shared, aliasStore: .shared,
                                                                    didAssign: {}))
            total.merge(result)
        }
        isImporting = false
        NotificationCenter.default.post(name: .halleRecordingChanged, object: nil)
        if !total.imported.isEmpty {
            Log.rec.info("imported \(total.imported.count, privacy: .public) audio file(s); waking transcription queue")
            Task { await RecordingCoordinator.resumeQueuedJobsWhenIdle() }
        }
        report = total
        WorkspaceWindowController.shared.show()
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
            .sheet(isPresented: Binding(get: { center.report != nil }, set: { if !$0 { center.report = nil } })) {
                if let report = center.report {
                    AudioImportSummaryView(report: report) { center.report = nil }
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

struct AudioImportSummaryView: View {
    let report: AudioImportReport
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
                Text(PublicUICopy.text(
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
