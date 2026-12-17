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
                Text(PublicUICopy.text("Possible new project: \(suggested)", "Posible proyecto nuevo: \(suggested)"))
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

    private var activeProjects: [Project] {
        projects.filter { !$0.isArchived }
    }

    private var pendingSegments: [MeetingTopicSegmentRecord] {
        segments.filter { $0.routingStatus == .needsReview && $0.segmentKind != .banter }
    }

    var body: some View {
        if !pendingSegments.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(PublicUICopy.text("Confirm the project", "Confirmar el proyecto"))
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
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        if !segment.summary.isEmpty {
                            Text(segment.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        HStack(spacing: 8) {
                            // Only a project the engine actually proposed is
                            // preselected; otherwise the person chooses one, so a
                            // segment never lands in the first project by accident.
                            let defaultProjectId = segment.projectId.flatMap { pid in
                                activeProjects.contains(where: { $0.id == pid }) ? pid : nil
                            } ?? ""
                            let chosenProjectId = selectedProjectBySegment[segment.id] ?? defaultProjectId
                            Picker(PublicUICopy.text("Project", "Proyecto"), selection: Binding(
                                get: { chosenProjectId },
                                set: { selectedProjectBySegment[segment.id] = $0 }
                            )) {
                                if defaultProjectId.isEmpty {
                                    Text(PublicUICopy.text("Choose…", "Elegir…")).tag("")
                                }
                                ForEach(activeProjects) { project in
                                    Text(project.name).tag(project.id)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 200)

                            Button(PublicUICopy.text("Assign", "Asignar")) {
                                guard !chosenProjectId.isEmpty else { return }
                                onConfirmSegment(segment, chosenProjectId, segment.initiativeTag)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(activeProjects.isEmpty || chosenProjectId.isEmpty)

                            if let suggested = segment.suggestedNewProjectName, !suggested.isEmpty {
                                Button(PublicUICopy.text("Create \"\(suggested)\"", "Crear \"\(suggested)\"")) {
                                    onCreateProjectForSegment(segment, suggested)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(.vertical, 4)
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
    /// The draft text last loaded from the checkpoint. While `draftText` differs
    /// from it the person has local edits, and a reload must not overwrite them.
    @State private var loadedDraftBaseline: String?
    /// The session whose checkpoint this card currently holds. The card is not
    /// re-identified per session, so a new session has to clear the old state.
    @State private var loadedSessionID: UUID?

    private var refreshKey: String {
        "\(session.id.uuidString)|\(session.transcriptStatus.rawValue)|\(session.folderPath ?? "")"
    }

    /// `.halleRecordingChanged` is posted for every recording. Ignore one that
    /// names another session; one that names none may concern this card.
    private func concernsThisSession(_ notification: Notification) -> Bool {
        if let id = notification.userInfo?["sessionID"] as? UUID { return id == session.id }
        if let other = notification.object as? RecordingSession { return other.id == session.id }
        if let id = notification.object as? UUID { return id == session.id }
        return true
    }

    /// One message for the card: the live failure from the last action wins over
    /// the failure persisted in the checkpoint, so the two never stack up.
    private func failureMessage(_ checkpoint: DurablePipelineCheckpoint?) -> String? {
        if let errorMessage, !errorMessage.isEmpty { return errorMessage }
        if let persisted = checkpoint?.lastError?.trimmingCharacters(in: .whitespacesAndNewlines),
           !persisted.isEmpty {
            return persisted
        }
        return nil
    }

    private func failureText(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .foregroundStyle(HalleUI.warningText)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        Group {
            if ImbaDurablePipelineFlag.isEnabled(), let checkpoint {
                switch checkpoint.stage {
                case .mdPending:
                    mdPendingCard(checkpoint)
                case .draft:
                    draftReviewCard(checkpoint)
                case .reviewed where checkpoint.needsFinalizationRetry:
                    finalizeRetryCard()
                case .reviewed, .indexed, .captured, .transcribed, .synthesizing:
                    EmptyView()
                }
            }
        }
        .task(id: refreshKey) {
            if loadedSessionID != session.id {
                // Another session: nothing from the previous one may leak in.
                loadedSessionID = session.id
                checkpoint = nil
                draftText = ""
                loadedDraftBaseline = nil
                editingDraft = false
                errorMessage = nil
            }
            await reloadCheckpoint()
        }
        .onReceive(NotificationCenter.default.publisher(for: .halleRecordingChanged)) { notification in
            guard concernsThisSession(notification) else { return }
            Task { @MainActor in await reloadCheckpoint() }
        }
    }

    private func mdPendingCard(_ checkpoint: DurablePipelineCheckpoint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    PublicUICopy.text("Summary failed — transcript saved.",
                                      "El resumen falló — transcripción guardada."),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HalleUI.warningText)
                Spacer()
            }
            if let message = failureMessage(checkpoint) {
                failureText(message)
            }
            HStack(spacing: 8) {
                Button(PublicUICopy.text("Retry summary", "Reintentar resumen")) {
                    retrySynthesis()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(busy)

                Button(PublicUICopy.text("Save without summary", "Guardar sin resumen")) {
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

    /// The review was approved but writing the `.md` failed afterwards. Nothing
    /// re-queues a `.reviewed` checkpoint, so without this card the note would
    /// never reach disk and the owner would have no way to ask again.
    private func finalizeRetryCard() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    PublicUICopy.text("The note wasn’t saved — your transcript is safe.",
                                      "La nota no se guardó — tu transcripción está a salvo."),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HalleUI.warningText)
                Spacer()
            }
            // `checkpoint.lastError` only ever holds a synthesis failure from the
            // md_pending path, so it would be stale here. The live failure from
            // the retry below is what this card shows.
            if let errorMessage, !errorMessage.isEmpty {
                failureText(errorMessage)
            }
            HStack(spacing: 8) {
                Button(PublicUICopy.text("Save note", "Guardar la nota")) {
                    approveAndFinalize(editedMarkdown: nil)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(busy)
                if busy { ProgressView().controlSize(.small) }
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func draftReviewCard(_ checkpoint: DurablePipelineCheckpoint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(PublicUICopy.text("Review the note", "Revisa la nota"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button(editingDraft
                       ? PublicUICopy.text("Hide draft", "Ocultar borrador")
                       : PublicUICopy.text("Edit draft", "Editar borrador")) {
                    editingDraft.toggle()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            if editingDraft {
                TextEditor(text: $draftText)
                    .font(.caption.monospaced())
                    .frame(minHeight: 140, maxHeight: 240)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
            }
            if let errorMessage, !errorMessage.isEmpty {
                failureText(errorMessage)
            }
            HStack {
                Button(PublicUICopy.text("Save note", "Guardar la nota")) {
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

    @MainActor
    private func reloadCheckpoint() async {
        let requestedSessionID = session.id
        let loaded = await RecordingCoordinator.durableCheckpoint(for: requestedSessionID)
        // The card may have moved to another session while this was loading.
        guard session.id == requestedSessionID else { return }
        checkpoint = loaded
        guard let draft = loaded?.draftMarkdown else { return }
        let hasLocalEdits = draftText != (loadedDraftBaseline ?? "")
        if !hasLocalEdits {
            draftText = draft
        }
        if !hasLocalEdits || draftText == draft {
            loadedDraftBaseline = draft
        }
    }

    private func retrySynthesis() {
        let requestedSessionID = session.id
        busy = true
        errorMessage = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                _ = try await RecordingCoordinator.retryDurablePipelineSynthesis(sessionID: requestedSessionID)
                await reloadCheckpoint()
            } catch {
                guard session.id == requestedSessionID else { return }
                errorMessage = error.localizedDescription
                await reloadCheckpoint()
            }
        }
    }

    private func approveAndFinalize(editedMarkdown: String?) {
        let requestedSessionID = session.id
        busy = true
        errorMessage = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                _ = try await RecordingCoordinator.approveAndFinalizeDurablePipeline(
                    sessionID: requestedSessionID,
                    editedMarkdown: editedMarkdown
                )
                guard session.id == requestedSessionID else { return }
                editingDraft = false
                // The approved text is now the checkpoint's: it is no longer a local edit.
                loadedDraftBaseline = draftText
                await reloadCheckpoint()
            } catch {
                guard session.id == requestedSessionID else { return }
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Post-meeting ImbaBrain review surface mounted in meeting and recording detail views.
/// Shows ambiguous project segments (`PostMeetingContextReviewCard`), held/conditional
/// findings with verbatim quotes and 1-click Confirm/Dismiss, and a manual trigger for
/// already-transcribed meetings.
struct MeetingFindingsReviewCard: View {
    let session: RecordingSession

    @State private var findings: [MeetingFindingRecord] = []
    @State private var segmentsNeedingReview: [MeetingTopicSegmentRecord] = []
    @State private var isLoading = false
    /// The destination a manual analysis is running for. Analysis only shows as
    /// running on that destination, never on a meeting opened meanwhile.
    @State private var analyzingIdentity: String?
    @State private var analysisState: ImbaBrainAnalysisTracker.State?
    @State private var isQueuedInBackfill = false
    @State private var hasLoadedOnce = false
    @State private var resolvingIDs: Set<String> = []
    @State private var selectedProjectByFinding: [String: String] = [:]
    @State private var errorMessage: String?
    /// Failure of a manual "Re-analyze" run. Kept apart from `errorMessage`, which
    /// every findings load clears, so the reload right after a failed analysis
    /// cannot erase the message before it is seen.
    @State private var analysisErrorMessage: String?
    /// The account/origin/meeting the shown findings belong to.
    @State private var loadedIdentity: String?
    @State private var accountModel = AccountAgendaModel.shared
    @State private var aliasStore = AliasStore.shared

    private struct ProjectPickerOption: Identifiable, Hashable {
        let id: String
        let name: String
        let localProject: Project?
    }

    private struct ResolvedAccountTarget {
        let origin: URL
        let bearerToken: String
        let accountUserId: String
        let meetingId: String
        let transport: URLSession

        /// Who and where the findings come from. The bearer token is left out on
        /// purpose: a refreshed token for the same account is the same target.
        func identity(sessionID: UUID) -> String {
            [
                sessionID.uuidString,
                accountUserId,
                origin.absoluteString,
                ProjectContextEngineClient.normalizeMeetingId(meetingId),
            ].joined(separator: "|")
        }
    }

    /// Identity of the destination currently on screen; nil without an account.
    private var currentIdentity: String? {
        authTarget?.identity(sessionID: session.id)
    }

    private var isAnalyzing: Bool {
        analyzingIdentity != nil && analyzingIdentity == currentIdentity
    }

    private var refreshKey: String {
        "\(session.transcriptStatus.rawValue)|\(currentIdentity ?? "\(session.id.uuidString)|signed-out")"
    }

    private var pendingFindings: [MeetingFindingRecord] {
        findings.filter(\.isPendingReview)
    }

    private var pendingSegments: [MeetingTopicSegmentRecord] {
        segmentsNeedingReview.filter { $0.routingStatus == .needsReview && $0.segmentKind != .banter }
    }

    private var authTarget: ResolvedAccountTarget? {
        guard let account = accountModel.account, !account.expired else { return nil }
        let token = account.credentials.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        let meetingId = RecordingCoordinator.linkedAccountMeetingID(for: session, account: account)
            ?? session.id.uuidString.lowercased()
        return ResolvedAccountTarget(
            origin: account.origin,
            bearerToken: token,
            accountUserId: account.credentials.userId,
            meetingId: meetingId,
            transport: accountModel.contextTransportSession
        )
    }

    private var pendingSegmentsForCard: [MeetingTopicSegmentRecord] {
        pendingSegments.map { segment in
            guard let rawProjectId = segment.projectId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawProjectId.isEmpty else {
                return segment
            }
            var copy = segment
            copy.projectId = localProjectID(forCloudProjectID: rawProjectId) ?? rawProjectId
            return copy
        }
    }

    private var availableProjectOptions: [ProjectPickerOption] {
        var options: [ProjectPickerOption] = []
        var seenIDs = Set<String>()
        for project in aliasStore.projects where !project.isArchived {
            let cloudId = cloudProjectID(for: project)
            if seenIDs.insert(cloudId).inserted {
                options.append(ProjectPickerOption(id: cloudId, name: project.name, localProject: project))
            }
        }
        for record in accountModel.projectSyncState.records where record.isUsable && !record.archived {
            guard let name = record.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
            if seenIDs.insert(record.id).inserted {
                options.append(ProjectPickerOption(id: record.id, name: name, localProject: nil))
            }
        }
        return options
    }

    private var defaultSessionCloudProjectID: String? {
        guard let rawRef = session.eventSnapshot?.projectId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRef.isEmpty,
              rawRef.caseInsensitiveCompare("Unclassified") != .orderedSame else {
            return nil
        }
        if let local = AliasStore.project(resolving: rawRef, in: aliasStore.projects), !local.isArchived {
            return cloudProjectID(for: local)
        }
        if let synced = accountModel.projectSyncState.records.first(where: {
            $0.isUsable && !$0.archived &&
                ($0.id == rawRef || $0.name?.caseInsensitiveCompare(rawRef) == .orderedSame)
        }) {
            return synced.id
        }
        return nil
    }

    private func cloudProjectID(for project: Project) -> String {
        if let paired = accountModel.projectSyncState.pair(forSlug: project.id)?.accountId {
            return paired
        }
        if let record = accountModel.projectSyncState.records.first(where: {
            $0.isUsable && ($0.id == project.id || $0.name?.caseInsensitiveCompare(project.name) == .orderedSame)
        }) {
            return record.id
        }
        return accountModel.sharedProjectAccountID(for: project)
    }

    private func localProjectID(forCloudProjectID cloudID: String) -> String? {
        if let pair = accountModel.projectSyncState.pairs.first(where: { $0.accountId == cloudID }) {
            return pair.localSlug
        }
        if let exact = aliasStore.projects.first(where: { !$0.isArchived && $0.id == cloudID }) {
            return exact.id
        }
        if let record = accountModel.projectSyncState.records.first(where: { $0.id == cloudID }),
           let name = record.name,
           let matched = AliasStore.project(resolving: name, in: aliasStore.projects),
           !matched.isArchived {
            return matched.id
        }
        return nil
    }

    var body: some View {
        Group {
            if session.transcriptStatus == .completed, let target = authTarget {
                VStack(alignment: .leading, spacing: 10) {
                    if isAnalyzing || isQueuedInBackfill {
                        analyzingIndicatorRow
                    } else {
                        if analysisState == .failed {
                            Text(PublicUICopy.text("ImbaBrain analysis failed", "Falló el análisis de ImbaBrain"))
                                .foregroundStyle(HalleUI.warningText)
                        } else if !pendingSegments.isEmpty || !pendingFindings.isEmpty {
                            Text(PublicUICopy.text("ImbaBrain review needed", "ImbaBrain en revisión"))
                        } else if analysisState == .ready && hasLoadedOnce {
                            Text(PublicUICopy.text("ImbaBrain analysis ready", "Análisis de ImbaBrain listo"))
                        }
                    }
                    if !pendingSegments.isEmpty {
                        PostMeetingContextReviewCard(
                            segments: pendingSegmentsForCard,
                            projects: aliasStore.projects,
                            onConfirmSegment: { segment, projectId, initiativeTag in
                                confirmSegment(segment, projectId: projectId, initiativeTag: initiativeTag, target: target)
                            },
                            onCreateProjectForSegment: { segment, suggestedName in
                                createProjectAndConfirmSegment(segment, suggestedName: suggestedName, target: target)
                            }
                        )
                    }

                    if !pendingFindings.isEmpty {
                        pendingFindingsSection(target: target)
                    } else if !isAnalyzing && !isQueuedInBackfill && pendingSegments.isEmpty && findings.isEmpty && hasLoadedOnce && !isLoading {
                        analyzePromptRow
                    }

                    if let analysisErrorMessage, !analysisErrorMessage.isEmpty, !isAnalyzing {
                        Text(analysisErrorMessage)
                            .font(.caption)
                            .foregroundStyle(HalleUI.warningText)
                    }
                    if let errorMessage, !errorMessage.isEmpty {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(HalleUI.warningText)
                    }
                }
            }
        }
        .task(id: refreshKey) {
            resetIfDestinationChanged()
            refreshBackgroundAnalysisState()
            await loadFindings()
        }
        .onReceive(NotificationCenter.default.publisher(for: .imbaContextReviewPending)) { notification in
            if let notifiedSessionID = notification.userInfo?["sessionID"] as? UUID,
               notifiedSessionID != session.id {
                return
            }
            Task { @MainActor in
                refreshBackgroundAnalysisState()
                await loadFindings()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .imbaBrainAnalysisStateChanged)) { notification in
            guard let target = authTarget else {
                isQueuedInBackfill = false
                return
            }
            if let changedId = notification.userInfo?["meetingId"] as? String,
               changedId != ProjectContextEngineClient.normalizeMeetingId(target.meetingId) {
                return
            }
            let wasQueued = isQueuedInBackfill
            refreshBackgroundAnalysisState()
            let status = notification.userInfo?["status"] as? String
            if Self.shouldReloadFindings(
                onStateChangeStatus: status,
                wasQueued: wasQueued,
                isQueued: isQueuedInBackfill
            ) {
                Task { @MainActor in
                    await loadFindings()
                }
            }
        }
    }

    private func pendingFindingsSection(target: ResolvedAccountTarget) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(
                    PublicUICopy.text("Pending review", "Revisión pendiente"),
                    systemImage: "sparkles"
                )
                .font(.subheadline.weight(.semibold))
                HalleStatusBadge(text: "\(pendingFindings.count)", tone: .info)
                Spacer()
            }

            ForEach(pendingFindings) { finding in
                findingRow(finding, target: target)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private func findingRow(_ finding: MeetingFindingRecord, target: ResolvedAccountTarget) -> some View {
        let isResolving = resolvingIDs.contains(finding.id)
        let badge = reasonBadge(for: finding.claimStatus)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(finding.title.isEmpty ? finding.detailText : finding.title)
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                HalleStatusBadge(text: badge.label, tone: badge.tone)
            }

            if !finding.detailText.isEmpty && finding.detailText != finding.title {
                Text(finding.detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            let quote = finding.sourceQuote.trimmingCharacters(in: .whitespacesAndNewlines)
            if !quote.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(PublicUICopy.text("Transcript quote", "Cita textual"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("“\(quote)”")
                        .font(.caption)
                        .italic()
                        .foregroundStyle(.primary.opacity(0.85))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(badge.tone.color.opacity(0.6))
                        .frame(width: 3)
                        .padding(.vertical, 3)
                }
            }

            let existingProjectId = finding.projectId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let needsProjectChoice = existingProjectId.isEmpty
            let projectSelection = Binding<String>(
                get: {
                    if let chosen = selectedProjectByFinding[finding.id] { return chosen }
                    if let sessionDefault = defaultSessionCloudProjectID,
                       availableProjectOptions.contains(where: { $0.id == sessionDefault }) {
                        return sessionDefault
                    }
                    return ""
                },
                set: { selectedProjectByFinding[finding.id] = $0 }
            )

            if needsProjectChoice {
                HStack(spacing: 8) {
                    Text(PublicUICopy.text("Project:", "Proyecto:"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker(PublicUICopy.text("Project", "Proyecto"), selection: projectSelection) {
                        Text(PublicUICopy.text("Choose project…", "Elegir proyecto…")).tag("")
                        ForEach(availableProjectOptions) { option in
                            Text(option.name).tag(option.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 220)
                    .disabled(isResolving || availableProjectOptions.isEmpty)
                }
            }

            let missingProject = needsProjectChoice
                && projectSelection.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            HStack(spacing: 8) {
                Button(PublicUICopy.text("Confirm", "Confirmar")) {
                    let chosenProjectId = needsProjectChoice ? projectSelection.wrappedValue : existingProjectId
                    resolveFinding(finding, action: "confirm", chosenProjectId: chosenProjectId, target: target)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isResolving || missingProject)
                .help(missingProject
                      ? PublicUICopy.text("Choose a project first.", "Elige un proyecto primero.")
                      : "")

                Button(PublicUICopy.text("Dismiss", "Descartar")) {
                    resolveFinding(finding, action: "dismiss", chosenProjectId: nil, target: target)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isResolving)

                if isResolving {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    private var analyzingIndicatorRow: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(PublicUICopy.text("Analyzing with ImbaBrain…", "Analizando con ImbaBrain…"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    private var analyzePromptRow: some View {
        HStack(spacing: 8) {
            Button {
                runManualAnalysis()
            } label: {
                Label(
                    PublicUICopy.text("Re-analyze with ImbaBrain", "Re-analizar con ImbaBrain"),
                    systemImage: "arrow.clockwise"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(isAnalyzing || isQueuedInBackfill)
            Spacer()
        }
    }

    @MainActor
    private func refreshBackgroundAnalysisState() {
        guard let target = authTarget else {
            isQueuedInBackfill = false
            return
        }
        analysisState = ImbaBrainAnalysisTracker.shared.state(for: target.meetingId)
        isQueuedInBackfill = analysisState == .pending
    }

    private func reasonBadge(for claimStatus: String) -> (label: String, tone: HalleStatusTone) {
        switch claimStatus {
        case "conditional":
            return (PublicUICopy.text("Conditional", "Condicional"), .warning)
        case "held_unverified":
            return (PublicUICopy.text("Unverified quote", "Sin cita verificada"), .error)
        case "supersedes_candidate":
            return (PublicUICopy.text("Possible replacement", "Posible reemplazo"), .info)
        default:
            return (PublicUICopy.text("Needs review", "Requiere revisión"), .neutral)
        }
    }

    /// A different account, origin or remote meeting is a different destination:
    /// clear everything shown for the previous one before loading.
    @MainActor
    private func resetIfDestinationChanged() {
        let identity = currentIdentity
        guard identity != loadedIdentity else { return }
        loadedIdentity = identity
        findings = []
        segmentsNeedingReview = []
        selectedProjectByFinding = [:]
        resolvingIDs = []
        errorMessage = nil
        analysisErrorMessage = nil
        hasLoadedOnce = false
        isLoading = false
    }

    /// Whether `identity` is still the destination on screen. Every write after
    /// an await checks this, so a late reply for an earlier destination is dropped.
    @MainActor
    private func isCurrent(_ identity: String) -> Bool {
        currentIdentity == identity && loadedIdentity == identity
    }

    @MainActor
    private func loadFindings() async {
        guard session.transcriptStatus == .completed, let target = authTarget else {
            findings = []
            segmentsNeedingReview = []
            hasLoadedOnce = false
            return
        }
        let identity = target.identity(sessionID: session.id)
        if loadedIdentity != identity { resetIfDestinationChanged() }
        isLoading = true
        do {
            let response = try await ProjectContextEngineClient.fetchMeetingFindings(
                origin: target.origin,
                bearerToken: target.bearerToken,
                meetingId: target.meetingId,
                session: target.transport
            )
            guard isCurrent(identity) else { return }
            findings = response.findings
            segmentsNeedingReview = response.segmentsNeedingReview
            let hasServerResults = !response.findings.isEmpty || !response.segmentsNeedingReview.isEmpty
            reconcileTracker(meetingId: target.meetingId, hasServerResults: hasServerResults)
            if hasServerResults {
                analysisErrorMessage = nil
            }
            errorMessage = nil
        } catch ProjectContextClientError.apiError(let status, _) where status == 404 {
            guard isCurrent(identity) else { return }
            findings = []
            segmentsNeedingReview = []
            analysisState = ImbaBrainAnalysisTracker.shared.state(for: target.meetingId)
            errorMessage = nil
        } catch {
            // Non-blocking: keep the meeting detail usable even if offline or backend not ready.
            Log.rec.debug("fetchMeetingFindings skipped for \(target.meetingId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            guard isCurrent(identity) else { return }
        }
        isLoading = false
        hasLoadedOnce = true
    }

    private func ensureCloudProjectExists(
        localProject: Project?,
        candidateCloudId: String,
        target: ResolvedAccountTarget
    ) async throws -> String {
        let alreadyKnown = accountModel.projectSyncState.records.contains(where: { $0.isUsable && $0.id == candidateCloudId })
            || accountModel.projectSyncState.pairs.contains(where: { $0.accountId == candidateCloudId })
        if alreadyKnown {
            return candidateCloudId
        }
        guard let localProject else {
            return candidateCloudId
        }
        let api = AccountAPI(origin: target.origin, session: target.transport)
        struct ProjectPutReply: Decodable {
            let project: AccountProjectRecord?
            let error: String?
        }
        let (status, data) = try await api.result(
            "PUT",
            "projects/\(candidateCloudId)",
            token: target.bearerToken,
            body: ["baseRevision": 0, "name": localProject.name, "archived": false]
        )
        let reply = try? JSONDecoder().decode(ProjectPutReply.self, from: data)
        // A 409 `name_taken` names whichever project already holds the name; only
        // a reply for this very project id may be assigned to.
        return try ProjectContextEngineClient.acceptedCloudProjectID(
            status: status,
            errorCode: reply?.error,
            record: reply?.project,
            candidateCloudId: candidateCloudId
        )
    }

    private func resolveFinding(
        _ finding: MeetingFindingRecord,
        action: String,
        chosenProjectId: String?,
        target: ResolvedAccountTarget
    ) {
        let trimmedChosen = chosenProjectId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if action == "confirm" && trimmedChosen.isEmpty {
            errorMessage = ProjectContextClientError.apiError(status: 400, code: "project_required").errorDescription
            return
        }
        guard resolvingIDs.insert(finding.id).inserted else { return }
        errorMessage = nil
        let identity = target.identity(sessionID: session.id)
        Task { @MainActor in
            defer { if isCurrent(identity) { resolvingIDs.remove(finding.id) } }
            do {
                let effectiveProjectId: String?
                if action == "confirm" {
                    let matchingOption = availableProjectOptions.first(where: { $0.id == trimmedChosen })
                    effectiveProjectId = try await ensureCloudProjectExists(
                        localProject: matchingOption?.localProject,
                        candidateCloudId: trimmedChosen,
                        target: target
                    )
                } else {
                    effectiveProjectId = nil
                }
                let result = try await ProjectContextEngineClient.resolveMeetingFinding(
                    origin: target.origin,
                    bearerToken: target.bearerToken,
                    meetingId: target.meetingId,
                    findingId: finding.id,
                    action: action,
                    projectId: effectiveProjectId,
                    session: target.transport
                )
                guard isCurrent(identity) else { return }
                if result.ok {
                    findings.removeAll { $0.id == finding.id }
                    selectedProjectByFinding.removeValue(forKey: finding.id)
                    reconcileTracker(meetingId: target.meetingId, hasServerResults: true)
                }
            } catch {
                guard isCurrent(identity) else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func confirmSegment(
        _ segment: MeetingTopicSegmentRecord,
        projectId: String,
        initiativeTag: String?,
        target: ResolvedAccountTarget
    ) {
        errorMessage = nil
        let identity = target.identity(sessionID: session.id)
        Task { @MainActor in
            do {
                let localProject = aliasStore.projects.first(where: { $0.id == projectId })
                let candidateCloudId = localProject.map { cloudProjectID(for: $0) } ?? projectId
                let resolvedCloudId = try await ensureCloudProjectExists(
                    localProject: localProject,
                    candidateCloudId: candidateCloudId,
                    target: target
                )
                try await ProjectContextEngineClient.applyCorrection(
                    origin: target.origin,
                    bearerToken: target.bearerToken,
                    meetingId: target.meetingId,
                    segmentIds: [segment.id],
                    targetProjectId: resolvedCloudId,
                    initiativeTag: initiativeTag,
                    matchPhrases: [],
                    session: target.transport
                )
                guard isCurrent(identity) else { return }
                segmentsNeedingReview.removeAll { $0.id == segment.id }
                reconcileTracker(meetingId: target.meetingId, hasServerResults: true)
                await loadFindings()
            } catch {
                guard isCurrent(identity) else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func createProjectAndConfirmSegment(
        _ segment: MeetingTopicSegmentRecord,
        suggestedName: String,
        target: ResolvedAccountTarget
    ) {
        errorMessage = nil
        let identity = target.identity(sessionID: session.id)
        Task { @MainActor in
            do {
                let created = try AliasStore.shared.createProject(named: suggestedName)
                let candidateCloudId = cloudProjectID(for: created)
                let resolvedCloudId = try await ensureCloudProjectExists(
                    localProject: created,
                    candidateCloudId: candidateCloudId,
                    target: target
                )
                try await ProjectContextEngineClient.applyCorrection(
                    origin: target.origin,
                    bearerToken: target.bearerToken,
                    meetingId: target.meetingId,
                    segmentIds: [segment.id],
                    targetProjectId: resolvedCloudId,
                    initiativeTag: segment.initiativeTag,
                    matchPhrases: [],
                    session: target.transport
                )
                guard isCurrent(identity) else { return }
                segmentsNeedingReview.removeAll { $0.id == segment.id }
                reconcileTracker(meetingId: target.meetingId, hasServerResults: true)
                await loadFindings()
            } catch {
                guard isCurrent(identity) else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func runManualAnalysis() {
        guard !isAnalyzing, let identity = currentIdentity else { return }
        let analyzedSession = session
        analyzingIdentity = identity
        analysisErrorMessage = nil
        Task { @MainActor in
            let result = await RecordingCoordinator.analyzeCompletedSessionWithImbaBrain(session: analyzedSession)
            if analyzingIdentity == identity { analyzingIdentity = nil }
            // A reply for a meeting no longer on screen must not show up here.
            guard isCurrent(identity) else { return }
            if result == nil {
                analysisErrorMessage = PublicUICopy.text(
                    "Could not analyze this meeting right now.",
                    "No se pudo analizar esta reunión en este momento."
                )
            }
            await loadFindings()
        }
    }

    nonisolated static func shouldReloadFindings(
        onStateChangeStatus status: String?,
        wasQueued: Bool,
        isQueued: Bool
    ) -> Bool {
        if status == "reconciled" {
            return false
        }
        return status == "analyzed" || (wasQueued && !isQueued)
    }

    @MainActor
    private func reconcileTracker(meetingId: String, hasServerResults: Bool) {
        let remainingPending = pendingFindings.count + pendingSegments.count
        ImbaBrainAnalysisTracker.shared.reconcile(
            meetingId: meetingId,
            hasServerResults: hasServerResults,
            pendingCount: remainingPending,
            needsUserConfirmation: !pendingSegments.isEmpty || !pendingFindings.isEmpty
        )
        analysisState = ImbaBrainAnalysisTracker.shared.state(for: meetingId)
    }
}
