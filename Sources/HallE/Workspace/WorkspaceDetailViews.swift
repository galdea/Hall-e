import SwiftUI
import AppKit
import GRDB

struct SyncHealthButton: View {
    @State private var appState = AppState.shared
    var body: some View {
        Button { Task { await SyncCoordinator.shared.syncAll() } } label: {
            if appState.isSyncing { ProgressView().controlSize(.small) }
            else { Image(systemName: appState.lastSyncError == nil ? "arrow.clockwise" : "exclamationmark.arrow.triangle.2.circlepath").foregroundStyle(appState.lastSyncError == nil ? Color.secondary : Color.orange) }
        }
        .disabled(appState.isSyncing).help(appState.lastSyncError ?? L10n.text("common.refresh"))
    }
}

/// The one part of the meeting inspector that follows the clock. Keeping it
/// here means a tick re-renders a badge and a caption, not the whole inspector.
private struct MeetingStateRow: View {
    let event: UnifiedEvent
    @State private var clock = SharedClock.shared

    var body: some View {
        HStack {
            HalleStatusBadge(text: stateLabel(now: clock.now), tone: stateTone(now: clock.now))
            Spacer()
            Text(relativeText(now: clock.now)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .readsSharedClock(clock)
    }

    private func stateLabel(now: Date) -> String { event.startTs <= now && now < event.endTs ? L10n.text("agenda.now") : event.startTs > now ? L10n.text("agenda.next") : "Ended" }
    private func stateTone(now: Date) -> HalleStatusTone { event.startTs <= now && now < event.endTs ? .recording : event.startTs > now ? .info : .neutral }
    private func relativeText(now: Date) -> String {
        let active = event.startTs <= now && now < event.endTs
        let target = active ? event.endTs : event.startTs
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = AppLanguageStore.shared.locale
        formatter.unitsStyle = .abbreviated
        let relative = formatter.localizedString(for: target, relativeTo: now)
        return active
            ? PublicUICopy.text("Ends \(relative)", "Termina \(relative)")
            : PublicUICopy.text("Starts \(relative)", "Comienza \(relative)")
    }
}

struct MeetingInspectorView: View {
    let event: UnifiedEvent
    let model: WorkspaceViewModel
    @State private var showProjectChooser = false
    @State private var appState = AppState.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HalleUI.sectionSpacing) {
                VStack(alignment: .leading, spacing: 7) {
                    MeetingStateRow(event: event)
                    Text(event.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                    Text(event.startTs.formatted(date: .abbreviated, time: .shortened) + " – " + event.endTs.formatted(date: .omitted, time: .shortened))
                        .foregroundStyle(.secondary)
                    MeetingActionButtons(event: event)
                }

                inspectorSection("Project", symbol: "folder") {
                    Button { showProjectChooser = true } label: {
                        Label(AliasStore.shared.projectName(for: event.projectId) ?? event.projectId ?? "Choose project…", systemImage: "folder.badge.gearshape")
                    }
                    if let suggestion = model.projectSuggestion(for: event) {
                        MeetingProjectSuggestionRow(event: event, suggestion: suggestion)
                            .id(event.dedupKey + "|" + suggestion.projectID)
                    } else if appState.projectDecisions.decision(for: event) == .assigned(nil) {
                        Text(PublicUICopy.text("You chose to keep this meeting without a project.", "Elegiste dejar esta reunión sin proyecto."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else if let confidence = event.projectConfidence { Text("Classification confidence: \(confidence.formatted(.percent.precision(.fractionLength(0))))").font(.caption).foregroundStyle(.secondary) }
                }

                if !event.attendees.isEmpty {
                    inspectorSection("Attendees", symbol: "person.2") {
                        ForEach(event.attendees, id: \.email) { attendee in
                            HStack { Image(systemName: "person.crop.circle").foregroundStyle(.secondary); Text(attendee.name ?? attendee.email ?? "Guest") }
                        }
                    }
                }

                if let session = appState.recordingsByEvent[event.dedupKey] {
                    inspectorSection("Recording", symbol: "waveform") {
                        HStack { HalleStatusBadge(text: session.transcriptStatus.displayLabel, tone: transcriptTone(session.transcriptStatus)); Spacer(); Text(session.startedAt, style: .time).foregroundStyle(.secondary) }
                        if session.transcriptStatus == .failed {
                            TranscriptionRecoveryControls(session: session)
                        }
                        RecordingTransportView(session: session)
                        if session.transcriptStatus == .completed { TranscriptReaderView(session: session) }
                    }
                }

                let related = model.actions(for: event).filter { !$0.isCompleted }
                inspectorSection("Open commitments", symbol: "checklist") {
                    if related.isEmpty { Text("No indexed commitments").foregroundStyle(.secondary) }
                    ForEach(related.prefix(8)) { Text($0.task).font(.callout) }
                }

                if let description = event.descriptionText, !description.isEmpty {
                    inspectorSection("Calendar context", symbol: "text.alignleft") {
                        Text(description).font(.callout).textSelection(.enabled).lineLimit(12)
                    }
                }
            }.padding(20)
        }.navigationTitle("Meeting")
        .sheet(isPresented: $showProjectChooser) {
            MeetingProjectChooser(event: event) { model.refreshDirectory() }
        }
    }

    private func inspectorSection<Content: View>(_ title: String, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.headline)
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func transcriptTone(_ status: TranscriptStatus) -> HalleStatusTone { switch status { case .completed: .success; case .failed: .error; case .inProgress, .pending: .warning } }
}

struct ProjectDetailView: View {
    enum Tab: String, CaseIterable {
        case overview = "Overview", assistant = "Assistant", activity = "Activity"
        case meetings = "Meetings", actions = "Actions", notes = "Notes"
        case sources = "Sources", rules = "Rules"
    }
    let project: Project
    let model: WorkspaceViewModel
    @State private var tab: Tab = .overview
    @State private var showPreview = false
    private var documents: [VaultDocument] { model.appState.vaultDocuments.filter { AliasStore.shared.references($0.project, project: project) } }
    private var actions: [IndexedActionItem] { model.actions(for: project) }
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(project.name).font(.largeTitle.weight(.semibold))
                        if let snapshot = model.snapshot(for: project) {
                            Text(snapshot.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                    Button { showPreview = true } label: {
                        Label("Export context", systemImage: "square.and.arrow.up")
                    }.buttonStyle(.bordered)
                    if LLMProviderConfig.load().useAI {
                        Button { tab = .assistant } label: {
                            Label("Ask Hall-e", systemImage: "sparkles")
                        }.buttonStyle(.borderedProminent)
                    }
                }
                HStack {
                    Picker("Project section", selection: $tab) {
                        ForEach([Tab.overview, .meetings, .notes, .actions], id: \.self) {
                            Text($0 == .actions ? PublicUICopy.text("Follow-ups", "Seguimientos") : $0.rawValue).tag($0)
                        }
                        if [.assistant, .activity, .sources, .rules].contains(tab) { Text(tab.rawValue).tag(tab) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Menu("More") {
                        Button("Activity") { tab = .activity }
                        Button("Connected sources") { tab = .sources }
                        Button("Project matching rules") { tab = .rules }
                    }
                    .fixedSize()
                }
            }.padding(20)
            Divider(); projectContent
        }
        .sheet(isPresented: $showPreview) { ChatGPTPrivacyPreview(project: project, documents: model.appState.vaultDocuments, actions: model.actionItems) }
    }
    @ViewBuilder private var projectContent: some View {
        switch tab {
        case .overview:
            ProjectOverviewDashboard(project: project, model: model)
        case .assistant:
            ProjectAssistantView(project: project, model: model)
        case .activity:
            ProjectActivityView(project: project, model: model)
        case .meetings:
            let index = model.projectMeetings
            List {
                ForEach((index.events[project.id] ?? []).sorted { $0.startTs > $1.startTs }) { event in
                    EventRowView(event: event) { model.selection = .meeting($0.dedupKey) }
                }
                let archived = index.archived[project.id] ?? []
                if !archived.isEmpty {
                    Section(PublicUICopy.text("Archived recordings", "Grabaciones archivadas")) {
                        ForEach(archived.sorted { $0.startedAt > $1.startedAt }) { session in
                            Button { model.selection = .recording(session.id) } label: {
                                HStack {
                                    Label(session.eventTitle, systemImage: "waveform")
                                    Spacer()
                                    Text(session.startedAt, style: .date).foregroundStyle(.secondary)
                                }
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        case .actions:
            followUpsView
        case .notes:
            List(documents) { document in
                Button { model.selection = .document(document.path) } label: {
                    VStack(alignment: .leading) {
                        Text(document.title); Text(document.path).font(.caption).foregroundStyle(.secondary)
                    }
                }.buttonStyle(.plain)
            }
        case .sources:
            ProjectSourcesView(project: project, model: model)
        case .rules: List(project.aliases, id: \.self) { alias in HStack { VStack(alignment: .leading) { Text(alias.text); Text(alias.kind.displayLabel).font(.caption).foregroundStyle(.secondary) }; Spacer(); HalleStatusBadge(text: alias.strength.rawValue.capitalized) } }
        }
    }

    private var followUpsView: some View {
        let open = actions.filter { !$0.isCompleted }
        let completed = actions.filter(\.isCompleted)
        return List {
            if let error = model.followUpPersistenceError {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(PublicUICopy.text("Follow-up status needs attention", "El estado de los seguimientos requiere atención"))
                            .font(.callout.weight(.semibold))
                        Text(error).font(.caption)
                        Text(PublicUICopy.text("The saved file was left untouched. Review it before trying again.", "El archivo guardado no se modificó. Revísalo antes de volver a intentarlo."))
                            .font(.caption2)
                    }
                } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(.orange)
                    .listRowBackground(Color.orange.opacity(0.08))
            }
            if actions.isEmpty {
                ContentUnavailableView(PublicUICopy.text("No note commitments yet", "Aún no hay compromisos en notas"), systemImage: "checklist",
                                       description: Text(PublicUICopy.text("Follow-ups appear here when a project note contains a Hall-e action block.", "Los seguimientos aparecerán aquí cuando una nota del proyecto incluya acciones de Hall-e.")))
            }
            if !open.isEmpty {
                Section(PublicUICopy.text("Open", "Pendientes")) { ForEach(open) { followUpRow($0) } }
            }
            if !completed.isEmpty {
                Section(PublicUICopy.text("Completed", "Completados")) { ForEach(completed) { followUpRow($0) } }
            }
        }
    }

    private func followUpRow(_ item: IndexedActionItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button { setCompleted(!item.isCompleted, for: item.id) } label: {
                Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(item.isCompleted ? Color.green : Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(PublicUICopy.text(item.isCompleted ? "Reopen follow-up" : "Complete follow-up",
                                                   item.isCompleted ? "Reabrir seguimiento" : "Completar seguimiento"))
            VStack(alignment: .leading, spacing: 5) {
                Button { model.selection = .action(item.id) } label: {
                    Text(item.task).strikethrough(item.isCompleted).foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain)
                HStack(spacing: 8) {
                    if let owner = item.owner { Label(owner, systemImage: "person") }
                    if let due = item.dueDate { Label(due, systemImage: "calendar") }
                    Button { model.selection = .document(item.notePath) } label: { Label(PublicUICopy.text("Source note", "Nota de origen"), systemImage: "doc.text") }
                        .buttonStyle(.link)
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }.padding(.vertical, 3)
    }

    private func setCompleted(_ value: Bool, for id: String) {
        do { try model.setFollowUpCompleted(value, for: id) }
        catch { /* The model exposes the persistence error in this view. */ }
    }
}

struct ChatGPTPrivacyPreview: View {
    let project: Project
    let documents: [VaultDocument]
    let actions: [IndexedActionItem]
    @Environment(\.dismiss) private var dismiss
    @State private var options = ProjectContextExportOptions()
    @State private var exportError: String?
    private let service = ProjectContextService()
    private var preview: ProjectContextPreview { service.preview(project: project, documents: documents, actions: actions, options: options) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Image(systemName: "hand.raised.fill").font(.title).foregroundStyle(Color.accentColor); VStack(alignment: .leading) { Text(L10n.text("chatgpt.preview")).font(.title2.weight(.semibold)); Text(project.name).foregroundStyle(.secondary) }; Spacer() }
            HalleCard { VStack(alignment: .leading, spacing: 8) {
                Label("\(preview.documentCount) cited notes", systemImage: "doc.text")
                Label("\(preview.actionCount) open actions", systemImage: "checklist")
                Label("Approximately \(preview.characterCount.formatted()) characters", systemImage: "textformat.abc")
                Label(L10n.text("chatgpt.rawOff"), systemImage: "lock.fill").foregroundStyle(.green)
            } }
            Toggle("Include project notes", isOn: $options.includeNotes)
            Toggle("Include open actions", isOn: $options.includeActions)
            Toggle("Include raw transcript sections", isOn: $options.includeTranscripts).tint(.red)
            if options.includeTranscripts { Label("Raw transcripts can contain sensitive conversation details.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption) }
            if let exportError { Text(exportError).foregroundStyle(.red).font(.caption) }
            Spacer()
            HStack {
                Button(L10n.text("common.cancel")) { dismiss() }
                Spacer()
                Button(L10n.text("chatgpt.reveal")) { revealPack() }
                Button(L10n.text("chatgpt.copyPrompt")) { copyPrompt() }
                Button(L10n.text("chatgpt.open")) { copyPrompt(); NSWorkspace.shared.open(URL(string: "https://chatgpt.com")!) }.buttonStyle(.borderedProminent)
            }
        }.padding(22).frame(width: 560, height: 470)
    }
    private func text() -> String { service.markdown(project: project, documents: documents, actions: actions, options: options) }
    private func copyPrompt() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("Analyze this project using only the cited Hall-e context below. Distinguish facts from inferences.\n\n" + text(), forType: .string) }
    private func revealPack() { do { let url = try service.writePack(project: project, documents: documents, actions: actions, options: options); NSWorkspace.shared.activateFileViewerSelecting([url]); exportError = nil } catch { exportError = error.localizedDescription } }
}

struct RecordingDetailView: View {
    let session: RecordingSession
    let onDelete: () -> Void
    @State private var confirmsDeletion = false
    @State private var deletionError: String?
    @State private var recorder = RecordingService.shared
    @State private var renaming = false
    @State private var draftTitle = ""
    @State private var renameError: String?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    Text(session.eventTitle).font(.title2.weight(.semibold))
                    // An ad hoc meeting keeps its generated placeholder until
                    // it is named, here or in the prompt that follows Record.
                    if AdHocMeetingRenameService.canRename(session) {
                        Button(PublicUICopy.text("Rename", "Renombrar")) {
                            draftTitle = session.eventTitle; renameError = nil; renaming = true
                        }.buttonStyle(.link)
                    }
                }
                HalleStatusBadge(text: session.transcriptStatus.displayLabel, tone: session.transcriptStatus == .failed ? .error : session.transcriptStatus == .completed ? .success : .warning)
                if renaming {
                    HStack {
                        TextField(session.eventTitle, text: $draftTitle)
                            .textFieldStyle(.roundedBorder).onSubmit { applyRename() }
                        Button(PublicUICopy.text("Cancel", "Cancelar")) { renaming = false }
                        Button(PublicUICopy.text("Save", "Guardar")) { applyRename() }
                            .buttonStyle(.borderedProminent)
                    }
                }
                if let renameError { Text(renameError).font(.caption).foregroundStyle(.red) }
                LabeledContent("Started", value: session.startedAt.formatted(date: .abbreviated, time: .shortened))
                // `micFileName` stays non-optional for compatibility, so on a
                // text-only session it names a file that is not there. Saying
                // so beats showing its name as if it could be opened.
                LabeledContent("Audio", value: session.isTextOnly
                               ? PublicUICopy.text("None — transcript only", "Ninguno — solo transcripción")
                               : session.micFileName)
                if let note = session.notePath { LabeledContent("Note", value: note) }
                if recorder.currentSession?.id == session.id && recorder.isRecording {
                    HStack {
                        Label(PublicUICopy.text("Recording · \(recorder.elapsed.formattedDuration)", "Grabando · \(recorder.elapsed.formattedDuration)"), systemImage: "record.circle.fill")
                            .foregroundStyle(.red)
                        Spacer()
                        Button(PublicUICopy.text("Stop recording", "Detener grabación")) { recorder.stop() }
                            .buttonStyle(.borderedProminent).tint(.red)
                    }
                } else {
                    RecordingTransportView(session: session)
                }
                MeetingNotesView(session: session).id(session.id)
                Divider()
                if session.isFinished { TranscriptReaderView(session: session) }
                HStack {
                    Button("Reveal recording folder") { NSWorkspace.shared.activateFileViewerSelecting([session.folderURL]) }
                    Spacer()
                    Button(deleteButtonTitle, role: .destructive) { confirmsDeletion = true }
                        .disabled(recorder.currentSession?.id == session.id && !session.isFinished)
                }
                if let deletionError { Text(deletionError).font(.caption).foregroundStyle(.red) }
            }.padding(20)
        }
        .confirmationDialog(session.isTextOnly
                            ? PublicUICopy.text("Delete this transcript?", "¿Eliminar esta transcripción?")
                            : PublicUICopy.text("Delete this recording?", "¿Eliminar esta grabación?"),
                            isPresented: $confirmsDeletion) {
            Button(session.isTextOnly
                   ? PublicUICopy.text("Delete Transcript", "Eliminar transcripción")
                   : PublicUICopy.text("Delete Audio", "Eliminar audio"),
                   role: .destructive) { deleteRecording() }
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) {}
        } message: {
            // The wording has to match what is actually on disk: a text-only
            // session has no audio to promise the deletion of.
            Text(session.isTextOnly
                 ? PublicUICopy.text("This permanently deletes the transcript files from this Mac. The meeting note is kept.",
                                     "Esto elimina permanentemente los archivos de transcripción de este Mac. La nota de la reunión se conserva.")
                 : PublicUICopy.text("This permanently deletes the audio and transcript files from this Mac. The meeting note is kept.",
                                     "Esto elimina permanentemente los archivos de audio y transcripción de este Mac. La nota de la reunión se conserva."))
        }
    }

    private var deleteButtonTitle: String {
        session.isTextOnly
            ? PublicUICopy.text("Delete Transcript…", "Eliminar transcripción…")
            : PublicUICopy.text("Delete Audio…", "Eliminar audio…")
    }

    private func applyRename() {
        let draft = draftTitle
        Task { @MainActor in
            do {
                try await AdHocMeetingRenameService.rename(session: session, to: draft)
                renaming = false; renameError = nil
            } catch {
                renameError = error.localizedDescription
            }
        }
    }

    private func deleteRecording() {
        Task { @MainActor in
            do {
                try await RecordingDeletionService.delete(session)
                onDelete()
            } catch {
                deletionError = error.localizedDescription
            }
        }
    }
}

struct ActionDetailView: View {
    let action: IndexedActionItem
    var body: some View { Form { Section("Action") { Text(action.task).font(.title3); LabeledContent("Status", value: action.isCompleted ? "Completed" : "Open"); if let project = action.project { LabeledContent("Project", value: project) }; if let owner = action.owner { LabeledContent("Owner", value: owner) }; if let due = action.dueDate { LabeledContent("Due", value: due) } }; Section("Source") { Text(action.notePath).font(.caption).textSelection(.enabled); Button("Reveal source note") { revealVaultPath(action.notePath) } } }.formStyle(.grouped) }
}

/// Reading a person: who they are, which projects they belong to and the
/// signals that classify their meetings. Editing is a separate, explicit step,
/// so the directory can be browsed without a form opening on every tap.
struct PersonDetailView: View {
    let person: Person
    let projects: [Project]
    /// Omitted where there is nowhere to present the editor.
    var onEdit: (() -> Void)?

    private var related: [Project] { projects.filter { person.projectIds.contains($0.id) } }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text(person.name).font(.title2.weight(.semibold))
                    Spacer()
                    if let onEdit {
                        Button(PublicUICopy.text("Edit…", "Editar…")) { onEdit() }
                    }
                }
                ForEach(person.emails, id: \.self) { Label($0, systemImage: "envelope") }
                ForEach(person.phones, id: \.self) { Label($0, systemImage: "phone") }
            }
            Section(PublicUICopy.text("Projects", "Proyectos")) {
                if related.isEmpty {
                    Text(PublicUICopy.text("No projects yet", "Aún sin proyectos"))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(related) { Label($0.name, systemImage: "folder") }
                }
            }
            if let notes = person.notes, !notes.isEmpty {
                Section(PublicUICopy.text("Notes", "Notas")) { Text(notes) }
            }
        }.formStyle(.grouped)
    }
}

struct VaultDocumentDetailView: View {
    let document: VaultDocument
    var body: some View { VStack(alignment: .leading, spacing: 12) { HStack { VStack(alignment: .leading) { Text(document.title).font(.title2.weight(.semibold)); Text(document.path).font(.caption).foregroundStyle(.secondary) }; Spacer(); Button("Open") { revealVaultPath(document.path) } }; Divider(); ScrollView { Text(document.body).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) } }.padding(20) }
}

@MainActor private func revealVaultPath(_ relative: String) {
    guard let root = VaultAccess.currentVaultURL() else { return }
    NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(ObsidianVaultConfig.load()?.subfolderName ?? "Hall-e").appendingPathComponent(relative)])
}
