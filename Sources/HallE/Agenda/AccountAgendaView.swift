import SwiftUI

@MainActor
struct AccountAgendaView: View {
    @State private var model = AccountAgendaModel.shared
    let localEvents: [UnifiedEvent]
    let localDecisions: LocalProjectDecisions
    let localProjects: [Project]
    let localRecordings: [String: RecordingSession]
    var focusedID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var editing: AccountMeeting?
    @State private var deleting: AccountMeeting?
    @State private var choosingOccurrence = false
    @State private var feedback = ""
    @State private var discarding: RecordingDiscard?

    private struct RecordingDiscard {
        var meetingId: String
        var meetingTitle: String
        var recording: AccountRecording
        var account: AccountConnection
    }

    private func label(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(label("Private account calendar", "Calendario privado de la cuenta")).font(.title2.bold())
                Spacer()
                Button(label("Close", "Cerrar")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if model.account != nil {
                HStack {
                    Text(model.ownerLabel).font(.headline).textSelection(.enabled)
                    Spacer()
                    Button(label("Account settings", "Ajustes de la cuenta")) {
                        dismiss()
                        SettingsWindowController.shared.show(section: .account)
                    }
                }
                HStack {
                    Button(label("New meeting", "Nueva reunión"), systemImage: "plus") { editing = .draft() }
                    Button(label("Copy a local meeting…", "Copiar una reunión local…")) { choosingOccurrence = true }
                    Spacer()
                    Button(label("Sync", "Sincronizar"), systemImage: "arrow.clockwise") {
                        Task { await model.run { try await model.synchronize() } }
                    }.disabled(model.busy)
                }.disabled(!model.canEdit)
                if !model.cache.pending.isEmpty {
                    Text(label("Changes on this Mac", "Cambios en este Mac") + ": \(model.cache.pending.count)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(model.cache.pending.filter(\.conflict)) { change in
                                conflictBanner(change, model.conflict(for: change))
                            }
                            if model.cache.visible.isEmpty {
                                Text(label("No meetings in this account calendar.", "No hay reuniones en el calendario de esta cuenta."))
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(model.cache.visible) { meeting in
                                meetingRow(meeting).id(meeting.id)
                                Divider()
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onAppear { if let focusedID { reader.scrollTo(focusedID, anchor: .top) } }
                }
            }
            if model.busy { ProgressView().controlSize(.small) }
            if !model.message.isEmpty { Text(model.message).font(.callout).textSelection(.enabled) }
            if !feedback.isEmpty { Text(feedback).font(.callout).foregroundStyle(.red) }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 500)
        .task { await model.run { try await model.synchronize() } }
        .onChange(of: model.account) { _, new in
            editing = nil
            deleting = nil
            discarding = nil
            choosingOccurrence = false
            feedback = ""
            if new == nil { dismiss() }
        }
        .sheet(item: $editing) { meeting in
            AccountMeetingEditor(meeting: meeting, projects: model.cache.visible.compactMap(\.project)) { updated in
                try model.enqueue(updated)
                refresh()
            }
        }
        .sheet(isPresented: $choosingOccurrence) { localCalendarPicker }
        .alert(label("Delete this account meeting?", "¿Eliminar esta reunión de la cuenta?"),
               isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { meeting in
            Button(label("Delete from account", "Eliminar de la cuenta"), role: .destructive) {
                var copy = meeting
                copy.deleted = true
                local { try model.enqueue(copy); refresh() }
            }
            Button(label("Cancel", "Cancelar"), role: .cancel) { }
        } message: { meeting in Text(meeting.title) }
        .confirmationDialog(label("Delete this account recording?", "¿Eliminar esta grabación de la cuenta?"),
                            isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } }),
                            titleVisibility: .visible, presenting: discarding) { proposed in
            Button(label("Delete recording", "Eliminar grabación"), role: .destructive) {
                if model.features.recordingDelete {
                    local { try model.stageRecordingDelete(meetingId: proposed.meetingId, recordingId: proposed.recording.id, from: proposed.account) }
                } else {
                    Task {
                        await model.run {
                            try await model.discardRecording(meetingId: proposed.meetingId, recording: proposed.recording,
                                                             from: proposed.account)
                        }
                    }
                }
            }
            Button(label("Cancel", "Cancelar"), role: .cancel) { }
        } message: { proposed in
            let warning = proposed.recording.hasTranscript && proposed.recording.deliveredAt == nil
                ? label(" This transcript may not be saved on this Mac yet.", " Puede que esta transcripción todavía no esté guardada en este Mac.") : ""
            let undo = model.features.recordingDelete ? label(" You can undo for 10 seconds.", " Puedes deshacer durante 10 segundos.") : ""
            Text(label("This deletes the account audio and transcript for this recording of “\(proposed.meetingTitle)”.",
                       "Se eliminarán el audio y la transcripción de esta grabación de «\(proposed.meetingTitle)» en la cuenta.") + warning + undo)
        }
    }

    private var localCalendarPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(label("Copy a timed occurrence", "Copiar una reunión con hora")).font(.headline)
            Text(label("Copy a meeting’s title and times. If you confirmed a local project, you can also choose to share its name with this account.",
                       "Copia el título y el horario de una reunión. Si confirmaste un proyecto local, también puedes elegir compartir su nombre con esta cuenta."))
            let existing = model.cache.visible.compactMap(\.project)
            let historical = AccountMeeting.recordedOccurrences(outside: localEvents, recordings: localRecordings)
            List {
                Section(label("Local calendar", "Agenda local")) {
                    ForEach(localEvents.filter { !$0.isAllDay && $0.status != "cancelled" }) { event in
                        localMeetingRow(event, existing: existing)
                    }
                }
                if !historical.isEmpty {
                    Section(label("Previously recorded meetings", "Reuniones grabadas anteriormente")) {
                        ForEach(historical) { event in localMeetingRow(event, existing: existing) }
                    }
                }
            }
            if !feedback.isEmpty { Text(feedback).foregroundStyle(.red) }
            Button(label("Close", "Cerrar")) { choosingOccurrence = false }
        }.padding().frame(minWidth: 520, minHeight: 330)
    }

    private func localMeetingRow(_ event: UnifiedEvent, existing: [AccountProject]) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(event.title)
                Text(CalendarFormat.dateTimeRange(event.startTs, event.endTs, locale: AppLanguageStore.shared.locale)).font(.caption)
            }
            Spacer()
            if let account = model.account {
                if let project = AccountProject.confirmedCopy(for: event, decisions: localDecisions, projects: localProjects,
                                                             account: account, existing: existing,
                                                             map: model.projectSyncState.pairs) {
                    Menu(label("Copy to my account", "Copiar a mi cuenta")) {
                        Button(label("Copy title and times only", "Copiar solo título y horario")) {
                            copyOccurrence(event, project: nil, into: account)
                        }
                        Button(label("Include project “\(project.name)”", "Incluir el proyecto «\(project.name)»")) {
                            copyOccurrence(event, project: project, into: account)
                        }
                    }.fixedSize()
                } else {
                    Button(label("Copy to my account", "Copiar a mi cuenta")) {
                        copyOccurrence(event, project: nil, into: account)
                    }
                }
            }
        }
    }

    private func conflictBanner(_ change: AgendaMutation, _ conflict: AgendaConflict) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if change.problemCode == "schedule_conflict" {
                Text(label("Another meeting occupies this time. Review it before booking.", "Otra reunión ocupa ese horario. Revísalo antes de reservar.")).bold()
            } else {
            switch conflict.server {
            case .live:
                Text(label("This meeting changed on another device.", "Esta reunión cambió en otro dispositivo.")).bold()
            case .deleted:
                Text(label("Another device deleted this meeting.", "Otro dispositivo eliminó esta reunión.")).bold()
            case .missing:
                Text(label("Your account did not accept this change.", "Tu cuenta no aceptó este cambio.")).bold()
            }
            }
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label("In your account", "En tu cuenta")).font(.caption.bold()).foregroundStyle(.secondary)
                    switch conflict.server {
                    case .live(let server): conflictDetails(server)
                    case .deleted: Text(label("Deleted", "Eliminada")).italic()
                    case .missing: Text(label("Not saved in your account", "No está guardada en tu cuenta")).italic()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label("Your change on this Mac", "Tu cambio en este Mac")).font(.caption.bold()).foregroundStyle(.secondary)
                    if conflict.localDeletes {
                        Text(label("Delete this meeting", "Eliminar esta reunión")).italic()
                        Text(conflict.local.title).font(.caption).foregroundStyle(.secondary)
                    } else {
                        conflictDetails(conflict.local)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if change.problemCode == "schedule_conflict" {
                    Button(label("Book anyway", "Reservar de todos modos")) {
                        local { try model.acceptScheduleConflict(change); refresh() }
                    }
                }
                if conflict.canReapply {
                    Button(label("Apply my change to the current version", "Aplicar mi cambio a la versión actual")) {
                        local { try model.reapply(change); refresh() }
                    }
                }
                if conflict.canSaveAsNew {
                    Button(label("Save my version as a new meeting", "Guardar mi versión como una reunión nueva")) {
                        local { try model.saveAsNewMeeting(change); refresh() }
                    }
                }
                Button(conflict.server == .missing ? label("Discard my change", "Descartar mi cambio")
                                                   : label("Keep the version in my account", "Conservar la versión de mi cuenta")) {
                    local { try model.keepServerVersion(change) }
                }
            }
        }
        .padding(8)
        .background(Grafito.card, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(HalleUI.warningText.opacity(0.5)))
    }

    @ViewBuilder private func conflictDetails(_ meeting: AccountMeeting) -> some View {
        Text(meeting.title).textSelection(.enabled)
        if let start = AccountMeeting.date(meeting.startAt), let end = AccountMeeting.date(meeting.endAt) {
            Text(CalendarFormat.dateTimeRange(start, end, locale: AppLanguageStore.shared.locale)).font(.caption)
        } else {
            Text(meeting.startAt + " — " + meeting.endAt).font(.caption)
        }
        Text(meeting.project?.name ?? label("No project", "Sin proyecto")).font(.caption).foregroundStyle(.secondary)
    }

    private func meetingRow(_ meeting: AccountMeeting) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(meeting.title).font(.headline)
                if let url = meeting.safeMeetingURL {
                    Link(label("Open meeting link", "Abrir enlace de la reunión"), destination: url)
                }
                Spacer()
                HStack {
                    if meeting.googleBooking == nil {
                        Button(label("Edit", "Editar")) { editing = meeting }
                    }
                    if meeting.googleBooking == nil || meeting.googleBooking?.status == "cancelled" {
                        Button(label("Delete", "Eliminar")) { deleting = meeting }
                    }
                }.disabled(model.cache.pending.contains { $0.meeting.id == meeting.id })
            }
            if let start = AccountMeeting.date(meeting.startAt), let end = AccountMeeting.date(meeting.endAt) {
                Text(CalendarFormat.dateTimeRange(start, end, locale: AppLanguageStore.shared.locale)).font(.caption).foregroundStyle(.secondary)
            }
            if let project = meeting.project { Label(project.name, systemImage: "folder").font(.callout) }
            if meeting.revision > 0 && !model.cache.pending.contains(where: { $0.meeting.id == meeting.id }) {
                AccountTranscriptImportControls(meeting: meeting, model: model)
            }
            // Same gate as the import controls: the service has no row to
            // attach a photo to until the meeting has been accepted, and a
            // pending edit means the copy on screen is not the server's.
            if meeting.revision > 0 && !model.cache.pending.contains(where: { $0.meeting.id == meeting.id }) {
                AccountMeetingPhotoStrip(meeting: meeting)
            }
            ForEach(meeting.recordings.filter { !$0.isMacTranscriptCopy }) { recording in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label(label("Recording", "Grabación") + " · " + recording.status, systemImage: "waveform")
                            .font(.callout)
                        if let account = model.account {
                            let key = TranscriptDeliveryKey(meetingId: meeting.id, recordingId: recording.id)
                            if let pending = model.cache.recordingDeletes?.first(where: { $0.key == key }) {
                                AccountRecordingDeletionStatus(model: model, request: pending, account: account) { feedback = $0 }
                            } else {
                                if model.features.recordingRequeue, recording.canDiscard, recording.audioAvailable == true {
                                    Button(label("Retry transcription", "Reintentar transcripción")) {
                                        Task {
                                            await model.run {
                                                try await model.requeueRecording(meetingId: meeting.id, recording: recording, from: account)
                                            }
                                        }
                                    }
                                    .disabled(model.busy || model.cache.pending.contains { $0.meeting.id == meeting.id })
                                }
                                if model.features.recordingDelete || recording.canDiscard {
                                    Button(label("Delete recording…", "Eliminar grabación…"), role: .destructive) {
                                        discarding = RecordingDiscard(meetingId: meeting.id, meetingTitle: meeting.title,
                                                                      recording: recording, account: account)
                                    }
                                    .disabled(model.busy || model.cache.pending.contains { $0.meeting.id == meeting.id })
                                }
                            }
                        }
                    }
                    if recording.audioAvailable == true, let account = model.account,
                       model.cache.recordingDeletes?.contains(where: { $0.key.meetingId == meeting.id && $0.key.recordingId == recording.id }) != true {
                        AccountAudioControl(model: model, account: account, meetingId: meeting.id, recording: recording)
                            .id(AccountCalendarCache.partition(account.origin, account.credentials.userId) + recording.id)
                    }
                    if recording.canImportReview, let account = model.account, model.transcriptLibrary != nil,
                       model.cache.recordingDeletes?.contains(where: { $0.key.meetingId == meeting.id && $0.key.recordingId == recording.id }) != true {
                        Text(label("This transcript is marked for review.", "Esta transcripción está marcada para revisión.")).font(.caption)
                        if let detail = recording.detail, !detail.isEmpty { Text(detail).font(.caption).textSelection(.enabled) }
                        Button(label("Import anyway", "Importar de todos modos")) {
                            Task {
                                await model.run {
                                    try await model.importReviewedTranscript(meetingId: meeting.id, recordingId: recording.id, from: account)
                                }
                            }
                        }.disabled(model.busy)
                    }
                    if recording.hasTranscript {
                        AccountTranscriptDisclosure(title: label("Transcript", "Transcripción"), meetingId: meeting.id,
                                                    recording: recording, model: model)
                    }
                }
            }
        }
    }

    private func local(_ operation: () throws -> Void) {
        do { try operation(); feedback = "" } catch { feedback = error.localizedDescription }
    }

    private func copyOccurrence(_ event: UnifiedEvent, project: AccountProject?, into account: AccountConnection) {
        local {
            try model.importOccurrence(event, project: project, into: account)
            choosingOccurrence = false
            refresh()
        }
    }

    private func refresh() { Task { await model.run { try await model.synchronize() } } }
}

private struct AccountMeetingEditor: View {
    @Environment(\.dismiss) private var dismiss
    let meeting: AccountMeeting
    let projects: [AccountProject]
    let save: (AccountMeeting) throws -> Void
    @State private var title: String
    @State private var start: Date
    @State private var end: Date
    @State private var error = ""
    @State private var projectID: String
    @State private var newName = ""

    init(meeting: AccountMeeting, projects: [AccountProject], save: @escaping (AccountMeeting) throws -> Void) {
        self.meeting = meeting
        self.save = save
        self.projects = Dictionary(grouping: projects, by: \.id).compactMap { $0.value.first }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        _projectID = .init(initialValue: meeting.project?.id ?? "")
        _title = .init(initialValue: meeting.title)
        _start = .init(initialValue: AccountMeeting.date(meeting.startAt) ?? .now)
        _end = .init(initialValue: AccountMeeting.date(meeting.endAt) ?? .now)
    }

    var body: some View {
        Form {
            TextField(PublicUICopy.text("Meeting title", "Título de la reunión"), text: $title)
            DatePicker(PublicUICopy.text("Starts", "Inicio"), selection: $start)
            DatePicker(PublicUICopy.text("Ends", "Fin"), selection: $end)
            Picker(PublicUICopy.text("Private account project", "Proyecto privado de la cuenta"), selection: $projectID) {
                Text(PublicUICopy.text("Unassigned", "Sin proyecto")).tag("")
                ForEach(projects) { Text($0.name).tag($0.id) }
                Text(PublicUICopy.text("New project…", "Nuevo proyecto…")).tag("new")
            }
            if projectID == "new" {
                TextField(PublicUICopy.text("Project name shared with this account", "Nombre que se compartirá con esta cuenta"), text: $newName)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Button(PublicUICopy.text("Cancel", "Cancelar")) { dismiss() }
                Button(PublicUICopy.text("Save in my account", "Guardar en mi cuenta")) {
                    var next = meeting
                    next.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    next.startAt = AccountMeeting.timestamp(start)
                    next.endAt = AccountMeeting.timestamp(end)
                    if projectID == "new" {
                        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty, name.utf16.count <= 120, name.rangeOfCharacter(from: .controlCharacters) == nil else {
                            error = PublicUICopy.text("Enter a project name of up to 120 characters.", "Escribe un nombre de proyecto de hasta 120 caracteres.")
                            return
                        }
                        next.project = projects.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                            ?? AccountProject(id: UUID().uuidString.lowercased(), name: name)
                    } else { next.project = projects.first { $0.id == projectID } }
                    do { try save(next); dismiss() } catch { self.error = error.localizedDescription }
                }
            }
        }.padding(20).frame(minWidth: 380)
    }
}

/// A transcript row whose text may arrive with the agenda or be fetched when it is opened.
struct AccountTranscriptDisclosure<Extra: View>: View {
    let title: String
    let meetingId: String
    let recording: AccountRecording
    let model: AccountAgendaModel
    @ViewBuilder var extra: () -> Extra
    @State private var expanded = false

    init(title: String, meetingId: String, recording: AccountRecording, model: AccountAgendaModel,
         @ViewBuilder extra: @escaping () -> Extra) {
        self.title = title
        self.meetingId = meetingId
        self.recording = recording
        self.model = model
        self.extra = extra
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").accessibilityHidden(true)
                    Text(title)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("accountTranscript.\(recording.id)")
            .accessibilityValue(expanded ? PublicUICopy.text("Expanded", "Expandida") : PublicUICopy.text("Collapsed", "Contraída"))
            if expanded {
                switch model.transcriptState(meetingId: meetingId, recording: recording) {
                case .loaded(let text):
                    // The same three exits as a local recording, over the same
                    // formatter. An account copy arrives as text, with no
                    // segments, so it exports as its body under `## Transcripción`.
                    TranscriptShareBar(document: { shareDocument(text) }, isEnabled: !text.isEmpty,
                                       shareTarget: AccountShareTarget(meetingId: meetingId, recordingId: recording.id),
                                       openMarkdown: {
                                           if let partition = model.partition,
                                              let session = RecordingStore.allSessions().first(where: {
                                                  $0.accountImport?.accountPartition == partition
                                                      && $0.accountImport?.meetingID == meetingId
                                                      && $0.accountImport?.recordingID == recording.id
                                              }) {
                                               let photos = model.cache.visible.first(where: { $0.id == meetingId })?.attachedPhotos ?? []
                                               return TranscriptMarkdownMaterializer.ensureMaterialized(for: session, photos: photos)
                                           }
                                           guard let doc = shareDocument(text) else { return nil }
                                           return TranscriptMarkdownMaterializer.materialize(
                                               document: doc,
                                               stableKey: "account-\(meetingId)-\(recording.id)",
                                               vaultTranscriptsRoot: TranscriptMarkdownMaterializer.connectedVaultTranscriptsRoot(),
                                               locale: AppLanguageStore.shared.locale
                                           )
                                       })
                    Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("accountTranscriptText.\(recording.id)")
                case .loading:
                    loading
                case .idle:
                    if recording.transcriptIsRemote { loading }
                case .failed(let message):
                    Text(message).foregroundStyle(.secondary)
                    Button(PublicUICopy.text("Try again", "Reintentar")) {
                        Task { await model.loadTranscript(meetingId: meetingId, recording: recording, force: true) }
                    }
                }
                extra()
            }
        }
        .task(id: expanded ? recording.transcriptCacheID() : nil) {
            if expanded { await model.loadTranscript(meetingId: meetingId, recording: recording) }
        }
    }

    private var loading: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(PublicUICopy.text("Loading transcript…", "Cargando transcripción…")).foregroundStyle(.secondary)
        }
    }

    /// Built on a click, from the meeting this transcript belongs to. The
    /// account copy carries no screen-recording clips of its own — those live
    /// with the Mac's folder — so no notice is invented for it here.
    private func shareDocument(_ text: String) -> TranscriptShareDocument? {
        guard !text.isEmpty else { return nil }
        let meeting = model.cache.visible.first { $0.id == meetingId }
        let start = meeting.flatMap { AccountMeeting.date($0.startAt) }
        let end = meeting.flatMap { AccountMeeting.date($0.endAt) }
        let photos = meeting?.attachedPhotos ?? []
        return TranscriptShareDocument(
            title: meeting?.title ?? title,
            date: start,
            duration: (start.flatMap { s in end.map { $0.timeIntervalSince(s) } }).flatMap { $0 > 0 ? $0 : nil },
            project: meeting?.project?.name,
            body: text,
            photoFileNames: photos.enumerated().map { AccountMeetingPhoto.fileName(index: $0.offset, photo: $0.element) })
    }
}

extension AccountTranscriptDisclosure where Extra == EmptyView {
    init(title: String, meetingId: String, recording: AccountRecording, model: AccountAgendaModel) {
        self.init(title: title, meetingId: meetingId, recording: recording, model: model) { EmptyView() }
    }
}

extension AccountConnection: Identifiable {
    var id: String { origin.absoluteString + "\u{0}" + credentials.userId }
}

/// Typed confirmation before the account and everything it holds on the service is deleted.
struct AccountDeletionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let account: AccountConnection
    let model: AccountAgendaModel
    @State private var typed = ""
    @State private var error = ""

    private func text(_ english: String, _ spanish: String) -> String { PublicUICopy.text(english, spanish) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text("Delete this Imba-Context account?", "¿Eliminar esta cuenta de Imba-Context?")).font(.headline)
            Text(account.credentials.email ?? text("Imba-Context account", "Cuenta de Imba-Context")).font(.subheadline).foregroundStyle(.secondary)
            Text(text("This permanently removes the meetings, transcripts and audio in your Imba-Context account and signs out every device that uses it. It cannot be undone.",
                      "Esto elimina para siempre las reuniones, transcripciones y audio de tu cuenta de Imba-Context, y cierra la sesión en todos los dispositivos que la usan. No se puede deshacer."))
            Text(text("Recordings and transcripts in this Mac’s library stay on this Mac. Copies already processed by a transcription provider follow that provider’s retention.",
                      "Las grabaciones y transcripciones de la biblioteca de este Mac se conservan en este Mac. Las copias ya procesadas por un proveedor de transcripción siguen la retención de ese proveedor."))
                .foregroundStyle(.secondary)
            Text(text("Type DELETE to confirm.", "Escribe DELETE para confirmar."))
            TextField("DELETE", text: $typed)
                .textFieldStyle(.roundedBorder)
                .disabled(model.busy)
            if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button(text("Cancel", "Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button(text("Delete account", "Eliminar cuenta"), role: .destructive, action: submit)
                    .disabled(typed != "DELETE" || model.busy || model.account != account)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onChange(of: model.account) { _, current in if current != account { dismiss() } }
    }

    private func submit() {
        error = ""
        let confirmation = typed
        Task {
            await model.run {
                guard model.account == account else { throw AccountAgendaError.session }
                do { try await model.deleteAccount(confirmation: confirmation) }
                catch {
                    self.error = error.localizedDescription
                    throw error
                }
            }
        }
    }
}
