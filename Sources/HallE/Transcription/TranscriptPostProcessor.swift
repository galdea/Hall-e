import Foundation

/// Persists structured AI insights (summary, decisions, action items, follow-ups)
/// beside the recording so Markdown export/share includes them even when no
/// Obsidian vault is configured.
enum MeetingInsightsStore {
    static let fileName = "insights.json"

    static func fileURL(for session: RecordingSession,
                        in recordingsRoot: URL = AppPaths.recordingsDir) -> URL {
        session.folderURL(in: recordingsRoot).appendingPathComponent(fileName)
    }

    static func save(_ insights: MeetingInsights, to session: RecordingSession,
                     in recordingsRoot: URL = AppPaths.recordingsDir) {
        let file = fileURL(for: session, in: recordingsRoot)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(insights)
            try data.write(to: file, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            Log.ai.error("insights save failed for \(session.id.uuidString, privacy: .public): \(error, privacy: .public)")
        }
    }

    static func load(_ session: RecordingSession,
                     in recordingsRoot: URL = AppPaths.recordingsDir) -> MeetingInsights? {
        let file = fileURL(for: session, in: recordingsRoot)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(MeetingInsights.self, from: data)
    }

    static func formattedActionItem(_ item: ActionItem) -> String {
        var line = item.task.trimmingCharacters(in: .whitespacesAndNewlines)
        if let owner = item.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
            line += " (@\(owner))"
        }
        if let due = item.due_date?.trimmingCharacters(in: .whitespacesAndNewlines), !due.isEmpty {
            line += " — due \(due)"
        }
        return line
    }
}

/// Optional LLM enrichment of a transcript → summary / decisions / action items,
/// persisted locally for Markdown export and merged into the meeting note when
/// a notes vault is connected. Strictly gated on the cloud-processing toggle.
struct TranscriptPostProcessor {
    let service: MeetingNoteService?
    let notePath: String?
    let context: MeetingContext
    var session: RecordingSession? = nil
    var recordingsRoot: URL = AppPaths.recordingsDir

    init(service: MeetingNoteService?, notePath: String?, context: MeetingContext,
         session: RecordingSession? = nil, recordingsRoot: URL = AppPaths.recordingsDir) {
        self.service = service
        self.notePath = notePath
        self.context = context
        self.session = session
        self.recordingsRoot = recordingsRoot
    }

    /// Runs enrichment if AI + cloud transcript processing are enabled. Each step
    /// is independent — a failure in one never blocks the others or the transcript
    /// that's already safely merged.
    @discardableResult
    func enrich(transcript: String) async -> MeetingInsights? {
        guard let insights = try? await extractAndSaveInsights(transcript: transcript) else {
            return nil
        }
        if let service, let notePath {
            mergeInsights(insights, service: service, notePath: notePath)
        }
        return insights
    }

    /// Runs AI enrichment and propagates failures so `DurablePipelineCoordinator`
    /// can preserve the transcript and mark `md_pending` without writing empty MD.
    @discardableResult
    func extractAndSaveInsights(transcript: String,
                                config: LLMProviderConfig = .load()) async throws -> MeetingInsights? {
        guard config.useAI, config.allowsSensitiveTranscriptContent else {
            Log.ai.info("transcript enrichment skipped (AI transcript processing off)")
            return nil
        }
        let provider = await LLMProviderFactory.makeAsync(config: config)
        if provider is DisabledLLMProvider { return nil }

        do {
            let insights = try await provider.extractMeetingInsights(transcript, context: context)
            if let session {
                MeetingInsightsStore.save(insights, to: session, in: recordingsRoot)
            }
            return insights
        } catch {
            Log.ai.error("structured meeting insights failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    func mergeInsights(_ insights: MeetingInsights, service: MeetingNoteService, notePath: String) {
        let pb = VaultPathBuilder(config: service.config)
        let writer = VaultWriter(vaultURL: service.vaultURL)
        merge(writer, notePath: notePath, section: "summary",
              content: nonEmpty(insights.summary, fallback: "_(No se generó un resumen.)_"),
              anchor: "Summary", pathBuilder: pb)

        let decisions = insights.decisions.isEmpty
            ? "_(No se registraron decisiones.)_"
            : insights.decisions.map { "- \($0)" }.joined(separator: "\n")
        merge(writer, notePath: notePath, section: "decisions", content: decisions,
              anchor: "Decisions", pathBuilder: pb)

        let actions: String
        if insights.actionItems.isEmpty {
            actions = "_(No se registraron acciones.)_"
        } else {
            actions = insights.actionItems.map { item -> String in
                "- [ ] \(MeetingInsightsStore.formattedActionItem(item))"
            }.joined(separator: "\n")
        }
        merge(writer, notePath: notePath, section: "actions", content: actions,
              anchor: "Action items", pathBuilder: pb)

        let followUps = insights.followUps.isEmpty
            ? "_(No se registraron seguimientos.)_"
            : insights.followUps.map { "- \($0)" }.joined(separator: "\n")
        merge(writer, notePath: notePath, section: "followups", content: followUps,
              anchor: "Follow-ups", pathBuilder: pb)
    }

    /// Enrichment sections are best-effort, but a failed merge must show up in
    /// the log — the user otherwise sees a "completed" note missing sections.
    private func merge(_ writer: VaultWriter, notePath: String, section: String, content: String,
                       anchor: String, pathBuilder: VaultPathBuilder) {
        do {
            try writer.mergeSection(relativePath: notePath, section: section, newContent: content,
                                    headingAnchor: anchor, mode: .replace, pathBuilder: pathBuilder)
        } catch {
            Log.ai.error("merging \(section, privacy: .public) into note failed: \(error, privacy: .public)")
        }
    }

    private func nonEmpty(_ value: String, fallback: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : value
    }
}
