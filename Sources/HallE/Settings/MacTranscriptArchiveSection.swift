import SwiftUI

struct MacTranscriptArchiveSection: View {
    let model: AccountAgendaModel
    @State private var review: MacArchiveReview?
    @State private var message: String?

    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        if model.allowsLocalLibraryAdoption, model.transcriptLibrary != nil, let account = model.account {
            Section(t("Transcript sync", "Sincronización de transcripciones")) {
                if let state = model.cache.macTranscriptArchive, state.enabled {
                    let copied = state.visibleReceipts.values.filter { $0.status == .synced || $0.status == .previousCopy }.count
                    LabeledContent(t("Available in your account", "Disponibles en tu cuenta")) { Text("\(copied) / \(state.eligible)").monospacedDigit() }
                    if state.pending > 0 {
                        ProgressView(value: Double(state.eligible - state.pending), total: Double(max(1, state.eligible)))
                        Text(t("\(state.pending) waiting to sync", "\(state.pending) pendientes de sincronizar")).font(.callout)
                    }
                    if state.unfinished > 0 {
                        Text(t("\(state.unfinished) recordings have no completed transcript.", "\(state.unfinished) grabaciones no tienen una transcripción completada.")).font(.callout)
                    }
                    let issues = state.visibleReceipts.filter { ![.synced, .previousCopy].contains($0.value.status) }.sorted { $0.value.title < $1.value.title }
                    if !issues.isEmpty {
                        DisclosureGroup(t("Review \(issues.count) recordings", "Revisar \(issues.count) grabaciones")) {
                            ForEach(issues, id: \.key) { item in
                                VStack(alignment: .leading) {
                                    Text(item.value.title)
                                    Text(reason(item.value.status)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if let error = model.archiveLastError { Text(error).font(.callout) }
                    HStack {
                        Button(t("Sync now", "Sincronizar ahora")) { Task { await model.run { try await model.synchronize(force: true) } } }
                        .disabled(model.busy)
                        Button(t("Pause sync", "Pausar sincronización")) {
                            do { try model.pauseMacArchive(account: account) }
                            catch { message = error.localizedDescription }
                        }
                    }
                } else {
                    Text(t("Read this Mac’s completed transcripts on your phone and other Macs signed in to \(model.ownerLabel).",
                           "Lee las transcripciones completadas de este Mac en tu teléfono y otros Mac con sesión iniciada en \(model.ownerLabel)."))
                    Button(t("Review transcript sync…", "Revisar sincronización…")) {
                        Task { await model.run {
                            do { message = nil; review = try await model.reviewMacArchive() }
                            catch { if model.account == account { message = error.localizedDescription } }
                        } }
                    }.disabled(model.busy)
                }
                if let message { Text(message).font(.callout) }
            }
            .onChange(of: model.account) { _, _ in review = nil; message = nil }
            .alert(t("Sync transcripts to \(model.ownerLabel)?", "¿Sincronizar transcripciones con \(model.ownerLabel)?"),
                   isPresented: Binding(get: { review != nil && review?.account == account }, set: { if !$0 { review = nil } }),
                   presenting: review) { selected in
                Button(t("Turn on transcript sync", "Activar sincronización")) {
                    Task { await model.run {
                        do {
                            try model.confirmMacArchive(selected)
                            try await model.synchronize(force: true)
                        } catch { if model.account == account { message = error.localizedDescription } }
                    } }
                }
                Button(t("Cancel", "Cancelar"), role: .cancel) {}
            } message: { selected in
                Text(t("\(selected.eligible) completed transcripts are ready in the library linked to this account. Hall-e will copy their text, titles, times and linked projects, and sync future completed transcripts. \(selected.unfinished) recordings have no completed transcript. Your original files and audio stay on this Mac.",
                       "Hay \(selected.eligible) transcripciones completadas en la biblioteca vinculada a esta cuenta. Hall-e copiará sus textos, títulos, horarios y proyectos vinculados, y sincronizará las futuras transcripciones completadas. Hay \(selected.unfinished) grabaciones sin transcripción completada. Los archivos originales y el audio se conservan en este Mac."))
            }
        }
    }

    private func reason(_ status: MacTranscriptArchiveState.Receipt.Status) -> String {
        switch status {
        case .changed: t("The Mac and account versions differ. Both copies have been kept.", "Las versiones del Mac y de la cuenta son diferentes. Se conservaron ambas copias.")
        case .removed: t("The account copy was removed. The original remains on this Mac.", "La copia de la cuenta se eliminó. El original se conserva en este Mac.")
        case .tooLarge: t("The text or its timing data exceeds the 8 MiB limit.", "El texto o sus marcas de tiempo superan el límite de 8 MiB.")
        case .recordTooLarge: t("A single transcript segment or word exceeds the 64 KiB transfer limit. The original is available on this Mac.", "Un segmento o palabra supera el límite de transferencia de 64 KiB. El original se conserva en este Mac.")
        case .rejected: t("The account could not accept this recording’s transcript or metadata.", "La cuenta no pudo aceptar la transcripción o los datos de esta grabación.")
        case .previousCopy, .synced: ""
        }
    }
}
