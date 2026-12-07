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
