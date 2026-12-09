import SwiftUI

/// Compact 1-tap pre-meeting recommendation banner shown when calendar metadata
/// points to an existing project or suggests creating a new one.
struct PreMeetingRecommendationBanner: View {
    let recommendation: PreMeetingRecommendation
    let projects: [Project]
    let onAcceptExisting: (String) -> Void
    let onCreateNew: (String) -> Void
    let onDismiss: () -> Void

    private var matchedProjectName: String? {
        guard let id = recommendation.recommendedProjectId else { return nil }
        return projects.first(where: { $0.id == id })?.name ?? id
    }

    var body: some View {
        if let projectId = recommendation.recommendedProjectId, let name = matchedProjectName {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(PublicUICopy.text("Suggested project: \(name)", "Proyecto sugerido: \(name)"))
                        .font(.subheadline.weight(.medium))
                    if let reason = recommendation.reasons.first {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(PublicUICopy.text("Confirm", "Confirmar")) {
                    onAcceptExisting(projectId)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(10)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        } else if let suggested = recommendation.suggestNewProjectName, !suggested.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.plus")
                    .foregroundStyle(.secondary)
                Text(PublicUICopy.text("New project detected: \(suggested)", "Posible proyecto nuevo: \(suggested)"))
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button(PublicUICopy.text("Create", "Crear")) {
                    onCreateNew(suggested)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(10)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// Compact post-meeting 1-tap confirmation & reassignment card for segments
/// in `needs_review` (ambiguous confidence, multi-project, or new project proposal).
struct PostMeetingContextReviewCard: View {
    let segments: [MeetingTopicSegmentRecord]
    let projects: [Project]
    let onConfirmSegment: (MeetingTopicSegmentRecord, String, String?) -> Void
    let onCreateProjectForSegment: (MeetingTopicSegmentRecord, String) -> Void

    @State private var selectedProjectBySegment: [String: String] = [:]

    private var pendingSegments: [MeetingTopicSegmentRecord] {
        segments.filter { $0.routingStatus == .needsReview && $0.segmentKind != .banter }
    }

    var body: some View {
        if !pendingSegments.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "tray.and.arrow.down")
                    Text(PublicUICopy.text("Confirm project context", "Confirmar contexto del proyecto"))
                        .font(.headline)
                    Spacer()
                }
                ForEach(pendingSegments) { segment in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(segment.title)
                                .font(.subheadline.weight(.semibold))
                            if let tag = segment.initiativeTag, !tag.isEmpty {
                                Text("#\(tag)")
                                    .font(.caption.monospaced())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.secondary.opacity(0.15), in: Capsule())
                            }
                            Spacer()
                            Text("\(Int(round(segment.confidence * 100)))%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !segment.summary.isEmpty {
                            Text(segment.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        HStack(spacing: 8) {
                            Picker(PublicUICopy.text("Project", "Proyecto"), selection: Binding(
                                get: { selectedProjectBySegment[segment.id] ?? segment.projectId ?? projects.first?.id ?? "" },
                                set: { selectedProjectBySegment[segment.id] = $0 }
                            )) {
                                ForEach(projects.filter { !$0.isArchived }) { project in
                                    Text(project.name).tag(project.id)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 200)

                            Button(PublicUICopy.text("Assign & Learn", "Asignar y aprender")) {
                                let target = selectedProjectBySegment[segment.id] ?? segment.projectId ?? projects.first?.id ?? ""
                                guard !target.isEmpty else { return }
                                onConfirmSegment(segment, target, segment.initiativeTag)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            if let suggested = segment.suggestedNewProjectName, !suggested.isEmpty {
                                Button(PublicUICopy.text("Create \"\(suggested)\"", "Crear \"\(suggested)\"")) {
                                    onCreateProjectForSegment(segment, suggested)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(10)
                    .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

/// Review and recovery gate for the HAL-13 durable capture pipeline.
/// Keeps transcripts safe on AI failure (`md_pending`) and requires explicit user
/// confirmation before finalizing `.md` output.
struct DurablePipelineReviewCard: View {
    let session: RecordingSession
    @State private var checkpoint: DurablePipelineCheckpoint?
    @State private var draftText = ""
    @State private var editingDraft = false
    @State private var busy = false
    @State private var errorMessage: String?

    private var refreshKey: String {
        "\(session.id.uuidString)|\(session.transcriptStatus.rawValue)|\(session.folderPath ?? "")"
    }

    var body: some View {
        Group {
            if ImbaDurablePipelineFlag.isEnabled(), let checkpoint {
                switch checkpoint.stage {
                case .mdPending:
                    mdPendingCard(checkpoint)
                case .draft:
                    draftReviewCard(checkpoint)
                case .reviewed, .indexed:
                    finalizedBadge
                case .captured, .transcribed, .synthesizing:
                    EmptyView()
                }
            }
        }
        .task(id: refreshKey) { await reloadCheckpoint() }
        .onReceive(NotificationCenter.default.publisher(for: .halleRecordingChanged)) { _ in
            Task { @MainActor in await reloadCheckpoint() }
        }
    }

    private func mdPendingCard(_ checkpoint: DurablePipelineCheckpoint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    PublicUICopy.text("Markdown pending · transcript preserved",
                                      "Markdown pendiente · transcripción conservada"),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
                Spacer()
                HalleStatusBadge(text: "MD_PENDING", tone: .warning)
            }
            Text(PublicUICopy.text(
                "AI synthesis did not complete. Your transcript is safely saved on disk; retry AI or review and finalize the transcript-only Markdown.",
                "La síntesis con IA no se completó. Tu transcripción está a salvo en disco; reintenta con IA o revisa y finaliza el Markdown solo con la transcripción."
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
            if let error = checkpoint.lastError, !error.isEmpty {
                Text(error).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
            HStack(spacing: 8) {
                Button(PublicUICopy.text("Retry AI summary", "Reintentar resumen con IA")) {
                    retrySynthesis()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(busy)

                Button(PublicUICopy.text("Approve & finalize without AI", "Aprobar y finalizar sin IA")) {
                    approveAndFinalize(editedMarkdown: nil)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(busy)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func draftReviewCard(_ checkpoint: DurablePipelineCheckpoint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    PublicUICopy.text("Review before finalizing .md",
                                      "Revisar antes de finalizar .md"),
                    systemImage: "doc.text.magnifyingglass"
                )
                .font(.subheadline.weight(.semibold))
                Spacer()
                Button(editingDraft
                       ? PublicUICopy.text("Hide draft", "Ocultar borrador")
                       : PublicUICopy.text("Inspect / edit draft", "Ver / editar borrador")) {
                    editingDraft.toggle()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            Text(PublicUICopy.text(
                "The transcript is saved. Confirm this draft to write and index the final Markdown file.",
                "La transcripción está guardada. Confirma este borrador para escribir e indexar el archivo Markdown final."
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
            if editingDraft {
                TextEditor(text: $draftText)
                    .font(.caption.monospaced())
                    .frame(minHeight: 140, maxHeight: 240)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button(PublicUICopy.text("Approve & finalize .md", "Aprobar y finalizar .md")) {
                    approveAndFinalize(editedMarkdown: draftText)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(busy || draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if busy { ProgressView().controlSize(.small) }
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private var finalizedBadge: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
            Text(PublicUICopy.text("Markdown reviewed and finalized", "Markdown revisado y finalizado"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @MainActor
    private func reloadCheckpoint() async {
        let loaded = await RecordingCoordinator.durableCheckpoint(for: session.id)
        checkpoint = loaded
        if let draft = loaded?.draftMarkdown {
            draftText = draft
        }
    }

    private func retrySynthesis() {
        busy = true
        errorMessage = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                _ = try await RecordingCoordinator.retryDurablePipelineSynthesis(sessionID: session.id)
                await reloadCheckpoint()
            } catch {
                errorMessage = error.localizedDescription
                await reloadCheckpoint()
            }
        }
    }

    private func approveAndFinalize(editedMarkdown: String?) {
        busy = true
        errorMessage = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                _ = try await RecordingCoordinator.approveAndFinalizeDurablePipeline(
                    sessionID: session.id,
                    editedMarkdown: editedMarkdown
                )
                editingDraft = false
                await reloadCheckpoint()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
