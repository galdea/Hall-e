import SwiftUI
import Combine

#if os(iOS)
@main struct Imba: App {
    var body: some Scene {
        // No forced locale or color scheme: language, dates and Light/Dark follow the system.
        WindowGroup {
            Home()
                .tint(Color.accent)
                .font(.custom("ImbaContextSans-Regular", size: 17, relativeTo: .body))
        }
    }
}
#endif

struct Home: View {
    @StateObject private var audio = Recorder()
    @StateObject private var account = PhoneAccount()
    @StateObject private var localProtection = LocalCalendarProtection()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingAccount = false
    @State private var project = ""
    @State private var editing = false
    @State private var selected: Meeting?
    @State private var draft = ""
    @State private var renaming: Meeting?
    @State private var deleting: Meeting?
    /// Recording error shown as a Home alert. Only set when no sheet is open; errors raised while a
    /// sheet is up are shown inside that sheet and consumed when it closes.
    @State private var alertError: String?
    @ScaledMetric(relativeTo: .largeTitle) private var headlineHeight: CGFloat = 52
    @ScaledMetric(relativeTo: .subheadline) private var statusHeight: CGFloat = 60

    private var recording: Bool { audio.started != nil }
    private var paused: Bool { audio.pausedByInterruption && !recording }
    private var busy: Bool { recording || audio.requesting || paused }

    private var mainTitle: String {
        if recording { return tr("Detener y guardar", "Stop and save") }
        if paused { return tr("Reanudar grabación", "Resume recording") }
        return tr("Grabar reunión", "Record meeting")
    }

    private var mainIcon: String {
        if recording { return "stop.fill" }
        if paused { return "arrow.clockwise.circle.fill" }
        return "circle.fill"
    }

    private func mainAction() {
        if recording { audio.finish() }
        else if paused { Task { await audio.resumeAfterInterruption() } }
        else { Task { await audio.start(project.isEmpty ? Library.defaultProject : project) } }
    }

    /// Fixed-height line under the controls: route changes replace it briefly instead of adding a row.
    @ViewBuilder private var statusLine: some View {
        if recording, let notice = audio.routeNotice {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "headphones").foregroundStyle(Color.accent)
                Text(notice).foregroundStyle(Color.ink)
                Spacer(minLength: 0)
                Button { audio.dismissRouteNotice() } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.inkSecondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(tr("Cerrar aviso", "Dismiss notice"))
                    .padding(.top, -12)
            }
        } else if recording {
            Label(tr("Grabando con \(audio.activeInputName ?? tr("micrófono del iPhone", "iPhone microphone"))",
                     "Recording with \(audio.activeInputName ?? tr("micrófono del iPhone", "iPhone microphone"))"),
                  systemImage: "mic.fill")
                .foregroundStyle(Color.inkSecondary)
        } else if paused {
            if let notice = audio.pauseNotice {
                Text(notice + " " + tr("Lo grabado está guardado.",
                                       "What was recorded is saved."))
                    .foregroundStyle(Color.inkSecondary)
            } else {
                Text(tr("En pausa por una llamada u otra app. Lo grabado está guardado.",
                        "Paused by a call or another app. What was recorded is saved."))
                    .foregroundStyle(Color.inkSecondary)
            }
        } else {
            Text(tr("El audio queda en este iPhone. Avisa a los demás antes de grabar.",
                    "The audio stays on this iPhone. Let everyone know before recording."))
                .foregroundStyle(Color.inkSecondary)
        }
    }

    private var homeContent: some View {
        ScrollView {
            VStack(spacing: 18) {
                Mark(recording: recording).frame(maxWidth: 190).padding(.top, 4)
                // Same height in every state, so the main button never moves.
                Group {
                    if let date = audio.started {
                        Text(date, style: .timer).font(.largeTitle.monospacedDigit())
                            .accessibilityLabel(tr("Tiempo de grabación", "Recording time"))
                    } else if paused {
                        VStack(spacing: 2) {
                            Text(Recorder.formatElapsed(audio.pausedElapsed ?? 0)).font(.title.monospacedDigit())
                            Text(tr("En pausa", "Paused")).font(.subheadline.bold()).foregroundStyle(Color.inkSecondary)
                        }.accessibilityElement(children: .combine)
                    } else {
                        Text(tr("¿Nos reunimos?", "Meeting time?")).font(.title2.bold())
                    }
                }
                .frame(height: headlineHeight)
                Button(action: mainAction) {
                    HStack(spacing: 10) {
                        if audio.requesting { ProgressView().tint(Color.onPrimary) }
                        else { Image(systemName: mainIcon).foregroundStyle(recording ? Color.onPrimary : Color.record) }
                        Text(mainTitle).bold()
                    }
                    .foregroundStyle(Color.onPrimary)
                    .padding(.vertical, 18)
                    .frame(maxWidth: .infinity)
                    .background(recording ? Color.record : Color.primaryFill, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(audio.requesting)
                .opacity(audio.requesting ? 0.6 : 1)
                .accessibilityLabel(recording ? tr("Detener y guardar grabación", "Stop and save recording") : mainTitle)
                // Secondary row: folder before recording, "end" while paused. Always one chip tall.
                Group {
                    if paused {
                        Button { audio.endPausedSession() } label: {
                            Label(tr("Terminar sin reanudar", "End without resuming"), systemImage: "checkmark")
                                .padding(.horizontal, 18).frame(minHeight: 44)
                                .background(Color.surface, in: Capsule())
                        }
                    } else if recording {
                        Label(folderLabel(audio.activeProject), systemImage: "folder")
                            .lineLimit(1).frame(minHeight: 44)
                            .foregroundStyle(Color.inkSecondary)
                            .accessibilityHint(tr("Carpeta donde se guarda el audio", "Folder where the audio is saved"))
                    } else {
                        Button {
                            draft = project
                            editing = true
                        } label: {
                            Label(folderLabel(project), systemImage: "folder")
                                .lineLimit(1)
                                .padding(.horizontal, 18).frame(minHeight: 44)
                                .background(Color.surface, in: Capsule())
                        }
                        .disabled(busy)
                        .opacity(busy ? 0.6 : 1)
                        .accessibilityHint(tr("Carpeta donde se guarda el audio", "Folder where the audio is saved"))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.ink)
                statusLine
                    .font(.subheadline)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: statusHeight, maxHeight: statusHeight, alignment: .top)
                if !audio.records.isEmpty {
                    Text(tr("Reuniones recientes", "Recent meetings")).font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    LazyVStack(spacing: 10) {
                        ForEach(audio.records) { meeting in
                            row(meeting)
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 24)
        }
        .foregroundStyle(Color.ink)
        .background(Color.canvas.ignoresSafeArea())
        .navigationTitle("Imba Context")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingAccount = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel(tr("Ajustes y cuenta", "Settings and account"))
            }
        }
        .meetingActions(audio: audio, renaming: $renaming, deleting: $deleting)
    }

    private func row(_ meeting: Meeting) -> some View {
        Button { selected = meeting } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(meeting.displayTitle).bold().lineLimit(2)
                    HStack(spacing: 6) {
                        Text(folderLabel(meeting.project))
                        if meeting.title != nil {
                            Text(verbatim: "·")
                            Text(meeting.date.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                    .font(.subheadline).foregroundStyle(Color.inkSecondary).lineLimit(1)
                }
                Spacer()
                if meeting.hasTranscript {
                    Image(systemName: "text.alignleft").foregroundStyle(Color.inkSecondary)
                        .accessibilityLabel(tr("Transcrita", "Transcribed"))
                }
                Image(systemName: "chevron.right").foregroundStyle(Color.inkSecondary)
            }
            .padding()
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .opacity(busy ? 0.6 : 1)
        .contextMenu {
            if !busy {
                Button { renaming = meeting } label: { Label(tr("Cambiar nombre", "Rename"), systemImage: "pencil") }
                Button(role: .destructive) { deleting = meeting } label: { Label(tr("Eliminar", "Delete"), systemImage: "trash") }
            }
        }
        .accessibilityHint(tr("Mantén presionado para cambiar el nombre o eliminar", "Touch and hold to rename or delete"))
    }

    private struct CalendarState: Equatable {
        let owner: String?
        let active: Bool
        let mode: String?
    }

    private var calendarState: CalendarState {
        CalendarState(owner: account.credentials?.userId, active: scenePhase == .active,
                      mode: account.calendarSyncStatus?.mode)
    }

    private func updateCalendars() async {
        let state = calendarState
        if state.active, state.owner != nil {
            do { try await account.refreshCalendarSync() }
            catch { return }
        }
        guard !Task.isCancelled, state.owner == account.credentials?.userId else { return }
        let mode = account.calendarSyncStatus?.mode ?? "off"
        await localProtection.configure(ownerID: state.owner, isActive: state.active,
                                        cloudProtectionActive: mode != "off")
    }

    private var calendarContent: some View {
        NavigationStack { homeContent }
        .onAppear { audio.refresh(); account.expireIfNeeded() }
        .task(id: calendarState) { await updateCalendars() }
        .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { _ in account.expireIfNeeded() }
    }

    private var folderSheet: some View {
        NavigationStack {
            List {
                Section {
                    TextField(tr("Nombre del proyecto, por ejemplo: Ventas", "Project name, for example: Sales"), text: $draft)
                        .submitLabel(.done)
                    Button(tr("Usar este proyecto", "Use this project")) {
                        project = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        editing = false
                    }.disabled(draft.contains("/") || draft.trimmingCharacters(in: .whitespaces).hasPrefix("."))
                }
                Section(tr("Carpetas en este iPhone", "Folders on this iPhone")) {
                    ForEach(Set(audio.records.map(\.project)).union([Library.defaultProject]).sorted(), id: \.self) { name in
                        Button {
                            project = name == Library.defaultProject ? "" : name
                            editing = false
                        } label: {
                            HStack {
                                Text(folderLabel(name)).foregroundStyle(Color.ink)
                                Spacer()
                                // Compare stored folder names, not translated labels: an English
                                // "My meetings" folder is not the default "Mis reuniones" folder.
                                if name == folderID(project) {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accent)
                                }
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }
                    }
                }
            }
            .navigationTitle(tr("¿Dónde guardamos el audio?", "Where should the audio go?"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(tr("Cancelar", "Cancel")) { editing = false } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    var body: some View {
        calendarContent
        // Settings and the recording detail show recording errors inline, so closing them consumes
        // the error instead of raising a second alert on Home.
        .sheet(isPresented: $showingAccount, onDismiss: { audio.consumeError() }) {
            AccountView(audio: audio, account: account, localProtection: localProtection)
        }
        .sheet(isPresented: $editing, onDismiss: { if let error = audio.error { alertError = error } }) { folderSheet }
        .sheet(item: $selected, onDismiss: { audio.listen(nil); audio.consumeError() }) { meeting in
            Review(meeting: meeting, audio: audio, account: account)
        }
        .onChange(of: audio.error) { _, error in
            guard let error, selected == nil, !showingAccount, !editing else { return }
            alertError = error
        }
        .alert(tr("¿Sigues en la reunión?", "Still in the meeting?"), isPresented: $audio.silencePrompt) {
            Button(tr("Seguir grabando", "Keep recording")) { audio.keepRecordingAfterSilence() }
            Button(tr("Detener y guardar", "Stop and save")) { audio.finish() }
        } message: { Text(tr("No detectamos sonido en el micrófono durante 20 segundos.",
                             "We haven't heard anything on the microphone for 20 seconds.")) }
        .alert(tr("Revisa la grabación", "Check the recording"), isPresented: Binding(get: { alertError != nil }, set: { if !$0 { alertError = nil; audio.consumeError() } })) {
            if audio.permissionDenied {
                Button(tr("Abrir Ajustes", "Open Settings")) {
                    #if os(iOS)
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                    #endif
                    alertError = nil
                    audio.consumeError()
                }
            }
            Button(tr("Entendido", "OK"), role: .cancel) {
                alertError = nil
                audio.consumeError()
            }
        } message: { Text(alertError ?? "") }
        #if IMBA_SYNTHETIC_QA
        .task { await SyntheticQA.runIfRequested(recorder: audio) }
        #endif
    }
}

// MARK: - Rename / delete

private struct MeetingActions: ViewModifier {
    @ObservedObject var audio: Recorder
    @Binding var renaming: Meeting?
    @Binding var deleting: Meeting?
    var onDeleted: () -> Void
    @State private var draft = ""

    func body(content: Content) -> some View {
        content
            .onChange(of: renaming) { _, meeting in draft = meeting?.title ?? "" }
            .alert(tr("Cambiar nombre", "Rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField(tr("Nombre de la grabación", "Recording name"), text: $draft)
                Button(tr("Cancelar", "Cancel"), role: .cancel) { renaming = nil }
                Button(tr("Guardar", "Save")) {
                    if let meeting = renaming { audio.rename(meeting, to: draft) }
                    renaming = nil
                }
            } message: {
                Text(tr("Déjalo vacío para usar la fecha. El archivo de audio no cambia.",
                        "Leave it empty to use the date. The audio file doesn't change."))
            }
            .confirmationDialog(tr("¿Eliminar esta grabación?", "Delete this recording?"),
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { meeting in
                Button(tr("Eliminar grabación", "Delete recording"), role: .destructive) {
                    if audio.delete(meeting) { onDeleted() }
                    deleting = nil
                }
                Button(tr("Cancelar", "Cancel"), role: .cancel) { deleting = nil }
            } message: { _ in
                Text(tr("Se borrarán de este iPhone el audio, la transcripción y los participantes. No se puede deshacer. Lo que ya guardaste en tu cuenta no cambia.",
                        "The audio, transcript and participants will be deleted from this iPhone. This can't be undone. Anything already saved to your account stays."))
            }
    }
}

extension View {
    func meetingActions(audio: Recorder, renaming: Binding<Meeting?>, deleting: Binding<Meeting?>,
                        onDeleted: @escaping () -> Void = {}) -> some View {
        modifier(MeetingActions(audio: audio, renaming: renaming, deleting: deleting, onDeleted: onDeleted))
    }
}

// MARK: - Playback

private struct PlaybackControls: View {
    let file: URL
    @ObservedObject var audio: Recorder

    private var current: Bool { audio.playing == file }

    var body: some View {
        HStack(spacing: 12) {
            Button { audio.togglePlayback(file) } label: {
                Image(systemName: current && audio.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(Color.accent)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(audio.started != nil)
            .accessibilityLabel(current && audio.isPlaying ? tr("Pausar", "Pause") : tr("Reproducir", "Play"))
            VStack(spacing: 2) {
                Slider(value: Binding(get: { current ? audio.playbackTime : 0 },
                                      set: { audio.seek(to: $0) }),
                       in: 0...max(current ? audio.playbackDuration : 0, 0.1))
                    .disabled(!current)
                    .accessibilityLabel(tr("Posición", "Position"))
                    .accessibilityValue(Recorder.formatElapsed(current ? audio.playbackTime : 0))
                HStack {
                    Text(Recorder.formatElapsed(current ? audio.playbackTime : 0))
                    Spacer()
                    Text(current ? Recorder.formatElapsed(audio.playbackDuration) : "--:--")
                }
                .font(.caption.monospacedDigit()).foregroundStyle(Color.inkSecondary)
                .accessibilityHidden(true)
            }
        }
    }
}

// MARK: - Recording detail

struct Review: View {
    let meeting: Meeting
    @ObservedObject var audio: Recorder
    @ObservedObject var account: PhoneAccount
    @State private var publishProject = ""
    @State private var confirmPublish = false
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var text = ""
    @State private var sending = false
    @State private var message = ""
    @State private var messageIsError = false
    @State private var renaming: Meeting?
    @State private var deleting: Meeting?
    @AppStorage(TranscriptionSettings.regionKey) private var regionRaw = ""
    @AppStorage(TranscriptionSettings.consentKey) private var trainingDisabled = false

    /// Latest copy from the library, so a rename shows up immediately.
    private var current: Meeting { audio.records.first { $0.id == meeting.id } ?? meeting }
    private var region: Transcription.Region? { Transcription.Region(rawValue: regionRaw) }
    private var transcriptionReady: Bool {
        region != nil && trainingDisabled && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(current.date.formatted(date: .complete, time: .shortened) + " · " + folderLabel(current.project))
                        .font(.subheadline).foregroundStyle(Color.inkSecondary)
                    PlaybackControls(file: current.id, audio: audio)
                    if let error = audio.playbackError { StatusMessage(error, kind: .error) }
                    if let error = audio.error { StatusMessage(error, kind: .error) }
                    ShareLink(item: current.id) { Label(tr("Compartir audio", "Share audio"), systemImage: "square.and.arrow.up") }
                    Divider()
                    if text.isEmpty { transcribeSection } else { transcriptSection }
                    if !message.isEmpty { StatusMessage(message, kind: messageIsError ? .error : .info) }
                    Divider()
                    Participants(meeting: current)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(Color.ink)
            .background(Color.canvas.ignoresSafeArea())
            .navigationTitle(current.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(tr("Listo", "Done")) { dismiss() }.disabled(sending) }
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { renaming = current } label: { Label(tr("Cambiar nombre", "Rename"), systemImage: "pencil") }
                        Button(role: .destructive) { deleting = current } label: { Label(tr("Eliminar", "Delete"), systemImage: "trash") }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .disabled(sending || audio.started != nil)
                        .accessibilityLabel(tr("Más opciones", "More options"))
                }
            }
            .meetingActions(audio: audio, renaming: $renaming, deleting: $deleting, onDeleted: { dismiss() })
        }
        .interactiveDismissDisabled(sending)
        .onAppear {
            text = (try? String(contentsOf: meeting.notes, encoding: .utf8)) ?? ""
            key = Transcription.loadKey()
        }
    }

    @ViewBuilder private var transcribeSection: some View {
        Text(tr("Transcribir la reunión", "Transcribe the meeting")).font(.title3.bold())
        // Provider credentials and region live only in Settings; the detail just asks before sending.
        if transcriptionReady, let region {
            Text(tr("Para transcribir, el audio sale de este iPhone y se envía a Speechmatics (\(region.label)). Puede conservarlo hasta siete días y cobrar por la transcripción.",
                    "To transcribe, the audio leaves this iPhone and is sent to Speechmatics (\(region.label)). It may keep it for up to seven days and charge for the transcript."))
                .font(.subheadline).foregroundStyle(Color.inkSecondary)
            if sending { ProgressView(tr("Transcribiendo…", "Transcribing…")) }
            else {
                Button(tr("Enviar audio y transcribir", "Send audio and transcribe")) { transcribe(region: region) }
                    .buttonStyle(.borderedProminent).frame(minHeight: 44)
            }
        } else {
            Text(tr("La transcripción aún no está activada. Puedes activarla en Ajustes (botón del engranaje en la pantalla principal). Nada se envía hasta que lo pidas aquí.",
                    "Transcription isn't set up yet. You can turn it on in Settings (the gear button on the main screen). Nothing is sent until you ask for it here."))
                .font(.subheadline).foregroundStyle(Color.inkSecondary)
        }
    }

    @ViewBuilder private var transcriptSection: some View {
        if account.credentials != nil {
            Picker(tr("Proyecto en tu cuenta", "Project in your account"), selection: $publishProject) {
                Text(tr("Sin proyecto", "No project")).tag("")
                ForEach(account.projects) { Text($0.name ?? "").tag($0.id) }
            }
            Button(tr("Guardar transcripción en mi cuenta", "Save transcript to my account")) { confirmPublish = true }
                .disabled(account.busy)
                .confirmationDialog(tr("La transcripción se guardará en tu cuenta de Imba Context y estará disponible en tus dispositivos. El audio permanecerá en este iPhone.",
                                       "The transcript will be saved to your Imba Context account and be available on your devices. The audio stays on this iPhone."),
                                    isPresented: $confirmPublish, titleVisibility: .visible) {
                    Button(tr("Confirmar y guardar", "Confirm and save")) {
                        Task {
                            await account.perform { try await account.publish(current, text: text, project: account.projects.first { $0.id == publishProject }) }
                            if account.message.isEmpty {
                                account.report(tr("Transcripción guardada en tu cuenta.", "Transcript saved to your account."))
                            }
                        }
                    }
                }
            if !account.message.isEmpty { StatusMessage(account.message, kind: account.messageIsError ? .error : .success) }
        }
        ShareLink(item: text) { Label(tr("Compartir texto", "Share text"), systemImage: "square.and.arrow.up") }
        Text(text).textSelection(.enabled)
    }

    private func transcribe(region: Transcription.Region) {
        guard trainingDisabled else { return }
        sending = true
        message = ""
        messageIsError = false
        Task {
            defer { sending = false }
            do {
                let result = try await Transcription.run(file: meeting.id, key: key, region: region, trainingDisabled: trainingDisabled)
                guard !result.isEmpty else {
                    message = tr("No se detectó voz.", "No speech was detected.")
                    return
                }
                text = result
                try result.write(to: meeting.notes, atomically: true, encoding: .utf8)
                audio.refresh()
            } catch {
                messageIsError = true
                message = text.isEmpty
                    ? error.localizedDescription + " " + tr("Tu audio sigue aquí.", "Your audio is still here.")
                    : tr("No se pudo guardar. Copia el texto antes de salir.", "It couldn't be saved. Copy the text before leaving.")
            }
        }
    }
}

// MARK: - Transcription settings (only in Settings; the recording detail reads them)

enum TranscriptionSettings {
    static let regionKey = "transcription.speechmatics.region"
    static let consentKey = "transcription.speechmatics.trainingDisabledConfirmed"
}

extension Transcription.Region {
    var label: String {
        switch self {
        case .us1: return tr("Estados Unidos", "United States")
        case .eu1: return tr("Europa", "Europe")
        }
    }
}

/// Speechmatics key, region and training confirmation, saved once for every recording.
struct TranscriptionSettingsSection: View {
    @AppStorage(TranscriptionSettings.regionKey) private var regionRaw = ""
    @AppStorage(TranscriptionSettings.consentKey) private var trainingDisabled = false
    @State private var key = ""
    @State private var savedKey = ""
    @State private var message = ""
    @State private var messageIsError = false

    var body: some View {
        Section {
            SecureField(tr("Clave de Speechmatics", "Speechmatics key"), text: $key)
                .textContentType(.password)
                .autocorrectionDisabled()
            if key != savedKey {
                Button(tr("Guardar clave", "Save key")) {
                    do {
                        try Transcription.saveKey(key)
                        savedKey = Transcription.loadKey()
                        key = savedKey
                        messageIsError = false
                        message = tr("Clave guardada en el llavero.", "Key saved in the keychain.")
                    } catch {
                        messageIsError = true
                        message = tr("No pudimos guardar la clave en el llavero.", "We couldn't save the key in the keychain.")
                    }
                }.disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Picker(tr("Procesar el audio en", "Process audio in"), selection: $regionRaw) {
                Text(tr("Elegir región", "Choose region")).tag("")
                Text(Transcription.Region.us1.label).tag(Transcription.Region.us1.rawValue)
                Text(Transcription.Region.eu1.label).tag(Transcription.Region.eu1.rawValue)
            }
            Toggle(tr("Confirmo que desactivé el entrenamiento con mis audios en Speechmatics",
                      "I confirm I turned off training on my audio in Speechmatics"), isOn: $trainingDisabled)
            if !savedKey.isEmpty {
                Button(tr("Olvidar clave", "Forget key"), role: .destructive) {
                    do {
                        try Transcription.saveKey("")
                        key = ""; savedKey = ""
                        trainingDisabled = false
                        messageIsError = false
                        message = tr("Clave eliminada de este iPhone.", "Key removed from this iPhone.")
                    } catch {
                        messageIsError = true
                        message = tr("No pudimos borrar la clave del llavero.", "We couldn't remove the key from the keychain.")
                    }
                }
            }
            if !message.isEmpty { StatusMessage(message, kind: messageIsError ? .error : .success) }
        } header: {
            Text(tr("Transcripción", "Transcription"))
        } footer: {
            Text(tr("Speechmatics reconoce español e inglés en la misma reunión. Puede conservar el audio hasta siete días y cobrar por la transcripción. Solo se envía audio cuando lo pides en una grabación.",
                    "Speechmatics recognizes Spanish and English in the same meeting. It may keep the audio for up to seven days and charge for the transcript. Audio is only sent when you ask for it on a recording."))
        }
        .onAppear {
            savedKey = Transcription.loadKey()
            key = savedKey
        }
    }
}
