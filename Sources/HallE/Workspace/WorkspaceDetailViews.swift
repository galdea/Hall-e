import SwiftUI
import AppKit
import GRDB

struct SyncHealthButton: View {
    @State private var appState = AppState.shared
    var body: some View {
        Button { Task { await SyncCoordinator.shared.syncAll() } } label: {
            if appState.isSyncing { ProgressView().controlSize(.small) }
            else { Image(systemName: appState.lastSyncError == nil ? "arrow.clockwise" : "exclamationmark.arrow.triangle.2.circlepath").foregroundStyle(appState.lastSyncError == nil ? Grafito.muted : HalleUI.warningText) }
        }
        .disabled(appState.isSyncing).help(appState.lastSyncError ?? L10n.text("common.refresh"))
        // The icon alone carries the failure, so VoiceOver gets the error as the button's value.
        .accessibilityLabel(PublicUICopy.text("Sync status", "Estado de sincronización"))
        .accessibilityValue(appState.lastSyncError
                            ?? (appState.isSyncing
                                ? PublicUICopy.text("Syncing", "Sincronizando")
                                : PublicUICopy.text("Up to date", "Al día")))
    }
}

/// The one part of the meeting inspector that follows the clock. Keeping it
/// here means a tick re-renders a badge and a caption, not the whole inspector.
private struct MeetingStateRow: View {
    let event: UnifiedEvent
    @State private var clock = SharedClock.shared

    var body: some View {
        HStack {
            Spacer()
            Text(relativeText(now: clock.now)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .readsSharedClock(clock)
    }

    /// One line instead of a state pill beside it: the verb already says
    /// whether the meeting is running, still to come, or over.
    private func relativeText(now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = AppLanguageStore.shared.locale
        formatter.unitsStyle = .abbreviated
        func relative(_ target: Date) -> String { formatter.localizedString(for: target, relativeTo: now) }
        if event.startTs <= now && now < event.endTs {
            return PublicUICopy.text("Ends \(relative(event.endTs))", "Termina \(relative(event.endTs))")
        }
        if event.startTs > now {
            return PublicUICopy.text("Starts \(relative(event.startTs))", "Comienza \(relative(event.startTs))")
        }
        return PublicUICopy.text("Ended \(relative(event.endTs))", "Terminada \(relative(event.endTs))")
    }
}

struct MeetingInspectorView: View {
    let event: UnifiedEvent
    let model: WorkspaceViewModel
    @State private var showProjectChooser = false
    @State private var dismissedRecommendation = false
    @State private var appState = AppState.shared
    @State private var accountModel = AccountAgendaModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HalleUI.sectionSpacing) {
                VStack(alignment: .leading, spacing: 7) {
                    MeetingStateRow(event: event)
                    Text(event.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                    Text(CalendarFormat.dateTimeRange(event.startTs, event.endTs, locale: AppLanguageStore.shared.locale))
                        .foregroundStyle(.secondary)
                    MeetingActionButtons(event: event)
                }

                inspectorSection(PublicUICopy.text("Project", "Proyecto")) {
                    Button { showProjectChooser = true } label: {
                        Label(AliasStore.shared.projectName(for: event.projectId) ?? event.projectId ?? PublicUICopy.text("Choose project…", "Elegir proyecto…"), systemImage: "folder.badge.gearshape")
                    }
                    if accountModel.sharedProjectsUIEnabled,
                       let assignedProject = AliasStore.shared.project(resolving: event.projectId) {
                        SharedMeetingVisibilityControls(event: event, project: assignedProject)
                    }
                    if let suggestion = model.projectSuggestion(for: event) {
                        MeetingProjectSuggestionRow(event: event, suggestion: suggestion)
                            .id(event.dedupKey + "|" + suggestion.projectID)
                    } else if appState.projectDecisions.decision(for: event) == .assigned(nil) {
                        Text(PublicUICopy.text("You chose to keep this meeting without a project.", "Elegiste dejar esta reunión sin proyecto."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if event.projectId == nil && model.projectSuggestion(for: event) == nil && !dismissedRecommendation {
                        let rec = ProjectContextEngineClient.recommendPreMeetingLocal(
                            event: event,
                            projects: AliasStore.shared.projects,
                            people: PeopleStore.shared.people
                        )
                        PreMeetingRecommendationBanner(
                            recommendation: rec,
                            projects: AliasStore.shared.projects,
                            onAcceptExisting: { projectId in
                                Task {
                                    try? await ProjectAssignmentStore.shared.assign(projectID: projectId, to: event, rememberFuture: true)
                                    model.refreshDirectory()
                                }
                            },
                            onCreateNew: { suggestedName in
                                Task {
                                    if let created = try? AliasStore.shared.createProject(named: suggestedName) {
                                        try? await ProjectAssignmentStore.shared.assign(projectID: created.id, to: event, rememberFuture: true)
                                        model.refreshDirectory()
                                    }
                                }
                            },
                            onDismiss: { dismissedRecommendation = true }
                        )
                    }
                }

                if !event.attendees.isEmpty {
                    inspectorSection(PublicUICopy.text("Attendees", "Asistentes")) {
                        ForEach(event.attendees, id: \.email) { attendee in
                            HStack { Image(systemName: "person.crop.circle").foregroundStyle(.secondary); Text(attendee.name ?? attendee.email ?? PublicUICopy.text("Guest", "Invitado")) }
                        }
                    }
                }

                if let session = appState.recordingsByEvent[event.dedupKey] {
                    inspectorSection(
                        session.isTextOnly
                            ? PublicUICopy.text("Transcript", "Transcripción")
                            : PublicUICopy.text("Recording", "Grabación")
                    ) {
                        HStack {
                            if session.transcriptStatus != .completed {
                                HalleStatusBadge(text: session.transcriptStatus.displayLabel, tone: transcriptTone(session.transcriptStatus))
                            }
                            if session.sourceKind == .whatsAppCall || session.callIdentityKey?.hasPrefix("whatsapp:") == true {
                                Label("WhatsApp", systemImage: "phone.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if session.mergedFromLocalEventID != nil {
                                Button(PublicUICopy.text("Unlink", "Desvincular")) {
                                    Task { await SessionEventLinkingService.unlink(sessionID: session.id) }
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                            Text(session.startedAt, style: .time).foregroundStyle(.secondary)
                        }
                        if let pendingLink = session.pendingScheduledMeetingLink {
                            PendingScheduledMeetingLinkBanner(session: session, pending: pendingLink)
                        }
                        if session.transcriptStatus == .failed {
                            TranscriptionRecoveryControls(session: session)
                        }
                        RecordingTransportView(session: session)
                        // Same section, same list: a meeting reached from the
                        // agenda must not hide a video the Recordings route
                        // shows (ADR 0011 D5).
                        ScreenClipsSection(session: session,
                                           isLive: RecordingService.shared.currentSession?.id == session.id
                                               && RecordingService.shared.isRecording)
                            .id(session.id)
                        DurablePipelineReviewCard(session: session)
                        MeetingFindingsReviewCard(session: session)
                        if session.transcriptStatus == .completed { TranscriptReaderView(session: session) }
                    }
                }

                let related = model.actions(for: event).filter { !$0.isCompleted }
                inspectorSection(PublicUICopy.text("Open commitments", "Compromisos abiertos")) {
                    if related.isEmpty { Text(PublicUICopy.text("No open commitments", "Sin compromisos abiertos")).foregroundStyle(.secondary) }
                    ForEach(related.prefix(8)) { Text($0.task).font(.callout) }
                }

                if let description = event.descriptionText, !description.isEmpty {
                    inspectorSection(PublicUICopy.text("Description", "Descripción")) {
                        Text(description).font(.callout).textSelection(.enabled).lineLimit(12)
                    }
                }
            }.padding(20)
        }.navigationTitle(PublicUICopy.text("Meeting", "Reunión"))
        .sheet(isPresented: $showProjectChooser) {
            MeetingProjectChooser(event: event) { model.refreshDirectory() }
        }
    }

    private func inspectorSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func transcriptTone(_ status: TranscriptStatus) -> HalleStatusTone { switch status { case .completed: .success; case .failed: .error; case .inProgress, .pending: .warning } }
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
            HStack { VStack(alignment: .leading) { Text(L10n.text("chatgpt.preview")).font(.title2.weight(.semibold)); Text(project.name).foregroundStyle(.secondary) }; Spacer() }
            VStack(alignment: .leading, spacing: 8) {
                Label(PublicUICopy.text("\(preview.documentCount) cited notes", preview.documentCount == 1 ? "1 nota citada" : "\(preview.documentCount) notas citadas"), systemImage: "doc.text")
                Label(PublicUICopy.text("\(preview.actionCount) open actions", preview.actionCount == 1 ? "1 tarea abierta" : "\(preview.actionCount) tareas abiertas"), systemImage: "checklist")
                Label(PublicUICopy.text("Approximately \(preview.characterCount.formatted()) characters", "Aproximadamente \(preview.characterCount.formatted()) caracteres"), systemImage: "textformat.abc")
            }
            Toggle(PublicUICopy.text("Include project notes", "Incluir las notas del proyecto"), isOn: $options.includeNotes)
            Toggle(PublicUICopy.text("Include open actions", "Incluir las tareas abiertas"), isOn: $options.includeActions)
            // "completas" is the one Spanish word for these: the toggle and its
            // warning must not invent a second one.
            Toggle(PublicUICopy.text("Include raw transcript sections", "Incluir fragmentos de las transcripciones completas"), isOn: $options.includeTranscripts).tint(.red)
            if options.includeTranscripts { Label(PublicUICopy.text("Raw transcripts can contain sensitive conversation details.", "Las transcripciones completas pueden contener detalles sensibles de la conversación."), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption) }
            if AccountAgendaModel.shared.sharedProjectsUIEnabled {
                Label(SharedProjectUICopy.nonRevocableMarkdownWarning, systemImage: "doc.badge.ellipsis")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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
    private func copyPrompt() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("Analyze this project using only the cited Imba-Context context below. Distinguish facts from inferences.\n\n" + text(), forType: .string) }
    private func revealPack() { do { let url = try service.writePack(project: project, documents: documents, actions: actions, options: options); NSWorkspace.shared.activateFileViewerSelecting([url]); exportError = nil } catch { exportError = error.localizedDescription } }
}

struct RecordingDetailView: View {
    let session: RecordingSession
    let onDelete: () -> Void
    @State private var confirmsDeletion = false
    @State private var libraryDeleteAccount: AccountConnection?
    @State private var deletionError: String?
    @State private var recorder = RecordingService.shared
    @State private var renaming = false
    @State private var draftTitle = ""
    @State private var renameError: String?
    /// Not read in the body: the count comes from the session folder, and a
    /// `body` that hits the file system re-reads it on every SwiftUI pass.
    /// Refreshed instead at the three moments it can go stale — the meeting
    /// changes, a clip is recorded or deleted, and the moment the owner opens
    /// the confirmation that quotes it (ADR 0011 D7: a destructive dialog must
    /// not promise to delete a video that is no longer there, or stay silent
    /// about one that is).
    @State private var screenClipCount = 0
    @State private var durableCheckpoint: DurablePipelineCheckpoint?
    private var canOpenMaterializedMarkdown: Bool {
        guard session.transcriptStatus == .completed else { return false }
        if !ImbaDurablePipelineFlag.isEnabled() { return true }
        guard let checkpoint = durableCheckpoint else { return true }
        return checkpoint.stage == .indexed || checkpoint.finalMarkdownPath != nil
    }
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
                // A finished transcript is the normal end state and says so by
                // being readable below; only the other three need a pill.
                if session.transcriptStatus != .completed {
                    HalleStatusBadge(text: session.transcriptStatus.displayLabel,
                                     tone: session.transcriptStatus == .failed ? .error : .warning)
                }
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
                LabeledContent(PublicUICopy.text("Started", "Inicio"), value: CalendarFormat.dateTime(session.startedAt, locale: AppLanguageStore.shared.locale))
                // `micFileName` stays non-optional for compatibility, so on a
                // text-only or audio-pruned session it names a file that is not
                // there. Saying so honestly beats showing a dead filename.
                LabeledContent(PublicUICopy.text("Audio", "Audio"),
                               value: Self.audioStatusText(for: session))
                if let note = session.notePath {
                    LabeledContent(PublicUICopy.text("Note", "Nota"), value: note)
                }
                if session.sourceKind == .whatsAppCall || session.callIdentityKey?.hasPrefix("whatsapp:") == true {
                    HStack(spacing: 8) {
                        Label("WhatsApp", systemImage: "phone.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if session.mergedFromLocalEventID != nil {
                            Button(PublicUICopy.text("Unlink from scheduled meeting", "Desvincular de la reunión agendada")) {
                                Task { await SessionEventLinkingService.unlink(sessionID: session.id) }
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                }
                if let pendingLink = session.pendingScheduledMeetingLink {
                    PendingScheduledMeetingLinkBanner(session: session, pending: pendingLink)
                }
                if recorder.currentSession?.id == session.id && recorder.isRecording {
                    VStack(alignment: .leading, spacing: 6) {
                        // Stop and the elapsed time live once, in the window
                        // toolbar (the global action, ADR 0011 D3). Here the
                        // meeting only says it is the one being recorded.
                        HalleStatusBadge(text: PublicUICopy.text("Recording", "Grabando"), tone: .recording)
                        // ADR 0011 D3/D4/D7: the quality choice and the one-time
                        // confirmation have to be reachable from the meeting the
                        // owner is actually looking at, not only from the
                        // menu-bar popover — this window is where someone who
                        // opened the meeting to watch it is already standing,
                        // and the control is live exactly while the audio is.
                        ScreenRecordingControl()
                    }
                } else {
                    RecordingTransportView(session: session)
                }
                // ADR 0011 D5/D7. Renders nothing when the meeting has no clip,
                // so a meeting without video looks exactly as it does today.
                ScreenClipsSection(session: session,
                                   isLive: recorder.currentSession?.id == session.id && recorder.isRecording)
                    .id(session.id)
                MeetingNotesView(session: session).id(session.id)
                Divider()
                DurablePipelineReviewCard(session: session)
                MeetingFindingsReviewCard(session: session)
                if session.isFinished { TranscriptReaderView(session: session) }
                HStack {
                    if canOpenMaterializedMarkdown {
                        Button {
                            if let url = TranscriptMarkdownMaterializer.ensureMaterialized(for: session) {
                                NSWorkspace.shared.open(url)
                            }
                        } label: {
                            Label(PublicUICopy.text("Open transcript", "Abrir transcripción"), systemImage: "doc.text")
                        }
                        .buttonStyle(.borderedProminent)
                        Button(PublicUICopy.text("Show transcript in Finder", "Mostrar transcripción en Finder")) {
                            if let url = TranscriptMarkdownMaterializer.ensureMaterialized(for: session) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }
                    }
                    Button(PublicUICopy.text("Show recording folder", "Mostrar la carpeta de la grabación")) {
                        NSWorkspace.shared.activateFileViewerSelecting([session.folderURL])
                    }
                    Spacer()
                    Button(deleteButtonTitle, role: .destructive) {
                        // Recomputed here, not merely observed: this is the last
                        // instant before the sentence is shown, so it is the one
                        // moment the count cannot be stale.
                        screenClipCount = ScreenClipsSection.clipCount(for: session)
                        libraryDeleteAccount = AccountAgendaModel.shared.linkedRecording(for: session) == nil ? nil : AccountAgendaModel.shared.account
                        confirmsDeletion = true
                    }
                    .disabled((recorder.currentSession?.id == session.id && !session.isFinished) || pendingAccountRemoval != nil)
                }
                if let pending = pendingAccountRemoval, let account = AccountAgendaModel.shared.account {
                    AccountRecordingDeletionStatus(model: .shared, request: pending, account: account) { deletionError = $0 }
                }
                if let deletionError { Text(deletionError).font(.caption).foregroundStyle(.red) }
            }.padding(20)
        }
        .task(id: "\(session.id.uuidString)|\(session.transcriptStatus.rawValue)") {
            durableCheckpoint = await RecordingCoordinator.durableCheckpoint(for: session.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .halleRecordingChanged)) { _ in
            Task { @MainActor in
                durableCheckpoint = await RecordingCoordinator.durableCheckpoint(for: session.id)
            }
        }
        .confirmationDialog(session.isTextOnly
                            ? PublicUICopy.text("Delete this transcript?", "¿Eliminar esta transcripción?")
                            : PublicUICopy.text("Delete this recording?", "¿Eliminar esta grabación?"),
                            isPresented: $confirmsDeletion) {
            if let libraryDeleteAccount, let source = session.accountImport {
                Button(PublicUICopy.text("Delete from all devices", "Eliminar en todos los dispositivos"), role: .destructive) {
                    do {
                        try AccountAgendaModel.shared.stageRecordingDelete(meetingId: source.meetingID, recordingId: source.recordingID,
                                                                         from: libraryDeleteAccount, localSession: session)
                    } catch { deletionError = error.localizedDescription }
                }
                Button(PublicUICopy.text("Remove only from this Mac", "Quitar solo de esta Mac"), role: .destructive) { deleteRecording() }
            } else {
                Button(session.isTextOnly
                       ? PublicUICopy.text("Delete Transcript", "Eliminar transcripción")
                       : PublicUICopy.text("Delete Audio", "Eliminar audio"),
                       role: .destructive) { deleteRecording() }
            }
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) {}
        } message: {
            // The wording has to match what is actually on disk: a text-only
            // session has no audio to promise the deletion of, and a meeting
            // with screen clips loses those too — the whole folder goes
            // (ADR 0011 D7).
            if libraryDeleteAccount != nil {
                let warning = AccountAgendaModel.shared.linkedRecording(for: session).map { $0.hasTranscript && $0.deliveredAt == nil } == true
                    ? PublicUICopy.text(" This transcript may not be saved on this Mac yet.", " Puede que esta transcripción todavía no esté guardada en este Mac.") : ""
                Text(deletionMessage + " " + PublicUICopy.text(
                    "Deleting from all devices also removes the account audio and transcript and the linked copy on the phone. You can undo it for ten seconds.",
                    "Eliminar en todos los dispositivos también borra el audio y la transcripción de la cuenta y la copia vinculada en el teléfono. Puedes deshacerlo durante diez segundos.") + warning)
            } else { Text(deletionMessage) }
        }
        .task(id: session.id) {
            screenClipCount = ScreenClipsSection.clipCount(for: session)
        }
        // A clip recorded or deleted while this detail is open changes what the
        // confirmation has to promise. Only the screen notification is observed:
        // `.halleRecordingChanged` fires for every library change, and each one
        // would cost a main-thread directory read for a number the Delete button
        // recomputes anyway.
        .onReceive(NotificationCenter.default.publisher(for: .halleScreenRecordingChanged)) { _ in
            screenClipCount = ScreenClipsSection.clipCount(for: session)
        }
    }

    private var pendingAccountRemoval: AccountRecordingRemovalRequest? {
        let model = AccountAgendaModel.shared
        guard let source = session.accountImport, source.accountPartition == model.partition else { return nil }
        return model.cache.recordingDeletes?.first { $0.key.meetingId == source.meetingID && $0.key.recordingId == source.recordingID }
    }

    private var deletionMessage: String {
        let base = session.isTextOnly
            ? PublicUICopy.text("This permanently deletes the transcript files from this Mac. The meeting note is kept.",
                                "Esto elimina permanentemente los archivos de transcripción de este Mac. La nota de la reunión se conserva.")
            : PublicUICopy.text("This permanently deletes the audio and transcript files from this Mac. The meeting note is kept.",
                                "Esto elimina permanentemente los archivos de audio y transcripción de este Mac. La nota de la reunión se conserva.")
        guard let clips = ScreenRecordingCopy.sessionDeleteClipsSentence(count: screenClipCount) else { return base }
        return base + " " + clips
    }

    private var deleteButtonTitle: String {
        session.isTextOnly
            ? PublicUICopy.text("Delete Transcript…", "Eliminar transcripción…")
            : PublicUICopy.text("Delete Audio…", "Eliminar audio…")
    }

    static func audioStatusText(for session: RecordingSession) -> String {
        if session.wasAudioPruned {
            return PublicUICopy.text(
                "Removed automatically after transcription · transcript kept",
                "Eliminado automáticamente tras la transcripción · transcripción conservada")
        }
        if session.isTextOnly {
            return PublicUICopy.text("None — transcript only", "Ninguno — solo transcripción")
        }
        return session.micFileName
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
    var body: some View {
        Form {
            // "Tarea", not "Acción": this is one `action.task`, and the notes
            // these are indexed from already call them tareas.
            Section(PublicUICopy.text("Action", "Tarea")) {
                Text(action.task).font(.title3)
                LabeledContent(PublicUICopy.text("Status", "Estado"),
                               value: action.isCompleted ? PublicUICopy.text("Completed", "Completada")
                                                         : PublicUICopy.text("Open", "Abierta"))
                if let project = action.project { LabeledContent(PublicUICopy.text("Project", "Proyecto"), value: project) }
                if let owner = action.owner { LabeledContent(PublicUICopy.text("Owner", "Responsable"), value: owner) }
                if let due = action.dueDate { LabeledContent(PublicUICopy.text("Due", "Vence"), value: due) }
            }
            Section(PublicUICopy.text("Source", "Origen")) {
                Text(action.notePath).font(.caption).textSelection(.enabled)
                Button(PublicUICopy.text("Reveal source note", "Mostrar la nota de origen")) { revealVaultPath(action.notePath) }
            }
        }.formStyle(.grouped)
    }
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
    var body: some View { VStack(alignment: .leading, spacing: 12) { HStack { VStack(alignment: .leading) { Text(document.title).font(.title2.weight(.semibold)); Text(document.path).font(.caption).foregroundStyle(.secondary) }; Spacer(); Button(PublicUICopy.text("Open", "Abrir")) { revealVaultPath(document.path) } }; Divider(); ScrollView { Text(document.body).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) } }.padding(20) }
}

@MainActor private func revealVaultPath(_ relative: String) {
    guard let root = VaultAccess.currentVaultURL() else { return }
    NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(ObsidianVaultConfig.load()?.subfolderName ?? "Imba-Context").appendingPathComponent(relative)])
}

private struct PendingScheduledMeetingLinkBanner: View {
    let session: RecordingSession
    let pending: PendingScheduledMeetingLink
    @State private var appState = AppState.shared
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(PublicUICopy.text(
                "Link this call to “\(pending.targetTitle)”?",
                "¿Vincular esta llamada con «\(pending.targetTitle)»?"
            ))
            .font(.callout.weight(.medium))
            if !pending.evidence.isEmpty {
                Text(pending.evidence)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button(PublicUICopy.text("Link to meeting", "Vincular con «\(pending.targetTitle)»")) {
                    working = true
                    Task {
                        let target = appState.scheduledAgenda.first(where: { $0.dedupKey == pending.targetDedupKey })
                            ?? UnifiedEvent(
                                dedupKey: pending.targetDedupKey,
                                title: pending.targetTitle,
                                startTs: session.startedAt,
                                endTs: session.endedAt ?? session.startedAt.addingTimeInterval(3600),
                                isAllDay: false,
                                status: "confirmed",
                                meetingURL: nil,
                                winnerAccountEmail: "",
                                projectId: session.eventSnapshot?.projectId,
                                sourcesJSON: "[]"
                            )
                        await SessionEventLinkingService.link(sessionID: session.id, to: target)
                        working = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(working)

                Button(PublicUICopy.text("Dismiss", "Ignorar")) {
                    SessionEventLinkingService.savePendingLink(sessionID: session.id, pending: nil)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(working)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Grafito.card, in: RoundedRectangle(cornerRadius: 8))
    }
}
