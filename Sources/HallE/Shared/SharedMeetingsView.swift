import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins

/// Entry point for every "Devices & shared meetings" surface. Staging builds show
/// an explanation instead and never touch the production pairing coordinator.
struct SharedMeetingsView: View {
    private let pendingInvitation: String?

    init(pendingInvitation: String? = nil) {
        self.pendingInvitation = pendingInvitation
    }

    var body: some View {
        if DistributionCapabilities.supportsSharedMeetingCoordinator {
            SharedMeetingsPanel(pendingInvitation: pendingInvitation)
        } else {
            Form {
                Section(PublicUICopy.text("Devices & shared meetings", "Dispositivos y reuniones compartidas")) {
                    Label(DistributionCapabilities.sharedMeetingsUnavailableExplanation, systemImage: "lock.slash")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
    }
}

/// The strings this pane builds in code rather than writing straight into a
/// view: device-name fallbacks, the row labels that carry a name, and the two
/// validation messages. Named so the suite can render them in one language.
enum SharedMeetingsCopy {
    static var thisDevice: String { PublicUICopy.text("This device", "Este dispositivo") }
    static var anotherDevice: String { PublicUICopy.text("Another device", "Otro dispositivo") }
    static var unlinkedDevice: String { PublicUICopy.text("Unlinked device", "Dispositivo desvinculado") }
    static var noProject: String { PublicUICopy.text("No project", "Sin proyecto") }

    /// The project line under a shared meeting; no project reads as a label of
    /// its own rather than an empty slot.
    static func projectLabel(_ name: String?) -> String {
        guard let name else { return noProject }
        return PublicUICopy.text("Project · \(name)", "Proyecto · \(name)")
    }

    static func recordingOn(_ owner: String) -> String {
        PublicUICopy.text("Recording on \(owner)", "Grabando en \(owner)")
    }

    /// The device name is missing while the dialog closes, so the fallback is
    /// written in both languages too.
    static func unlinkDeviceQuestion(_ name: String?) -> String {
        let device = PublicUICopy.text("device", "dispositivo")
        return PublicUICopy.text("Unlink \(name ?? device)?", "¿Desvincular \(name ?? device)?")
    }

    static var projectNameUnsaveable: String {
        PublicUICopy.text("Enter a project name that can be saved.",
                          "Escribe un nombre de proyecto que se pueda guardar.")
    }

    static var invalidMeetingLink: String {
        PublicUICopy.text("Enter an http or https meeting link.",
                          "Escribe un enlace de reunión http o https.")
    }
}

/// Pair trusted devices and coordinate meeting segments. Audio remains on the
/// device that records it; this view never offers a remote start command.
private struct SharedMeetingsPanel: View {
    @State private var coordinator = SharedMeetingCoordinator.shared
    @State private var invitationText = ""
    @State private var showConnectConsent = false
    @State private var showDisconnectConfirmation = false
    @State private var deviceToRevoke: SharedDeviceRecord?
    @State private var showNewMeeting = false
    @State private var showNewProject = false
    @State private var projectName = ""
    @State private var projectError: String?
    @State private var projectTargetMeeting: SharedMeetingRecord?
    @State private var lastRefreshAt: Date?
    @Environment(\.controlActiveState) private var controlActiveState

    private var windowIsActive: Bool { controlActiveState != .inactive }

    init(pendingInvitation: String? = nil) {
        _invitationText = State(initialValue: pendingInvitation ?? "")
    }

    var body: some View {
        Form {
            Section(PublicUICopy.text("Pair devices", "Vincular dispositivos")) {
                Text(PublicUICopy.text("Pair Hall-e on trusted devices to coordinate meetings. Selected titles, projects, optional links and times are encrypted and sent to the coordinator; device and recording-segment status is visible there. Audio stays on the device that records it.",
                                       "Vincula Hall-e en dispositivos de confianza para coordinar reuniones. Los títulos, proyectos, enlaces opcionales y horarios seleccionados se cifran y se envían al coordinador; ahí se ve el estado de los dispositivos y de los segmentos de grabación. El audio permanece en el dispositivo que lo graba."))
                    .font(.callout).foregroundStyle(.secondary)
                switch coordinator.credentialsLoadState {
                case .loading:
                    ProgressView(PublicUICopy.text("Checking for a saved device link…", "Buscando un vínculo de dispositivo guardado…"))
                case .failed(let detail):
                    VStack(alignment: .leading, spacing: 8) {
                        Label(PublicUICopy.text("Could not check this Mac’s saved device link.",
                                                "No se pudo revisar el vínculo de dispositivo guardado en este Mac."), systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                        Button(PublicUICopy.text("Retry Keychain check",
                                                 "Reintentar revisión del Llavero")) { Task { await coordinator.retryCredentialLoad() } }
                    }
                case .unpaired, .paired:
                    if coordinator.isOwner, let invitationURL = coordinator.invitationURL {
                        HStack(alignment: .top, spacing: 16) {
                            if let qr = Self.qrImage(for: invitationURL) {
                                Image(nsImage: qr).interpolation(.none).resizable().frame(width: 148, height: 148)
                                    .accessibilityLabel(PublicUICopy.text("Pairing invitation QR code", "Código QR de la invitación de vinculación"))
                            }
                            VStack(alignment: .leading, spacing: 10) {
                                Text(PublicUICopy.text("Invitation ready", "Invitación lista")).font(.headline)
                                Text(PublicUICopy.text("This link is sensitive and expires. Share it only with the device you want to pair.",
                                                       "Este enlace es sensible y expira. Compártelo solo con el dispositivo que quieres vincular."))
                                    .font(.caption).foregroundStyle(.secondary)
                                Button(PublicUICopy.text("Copy invitation link", "Copiar enlace de invitación")) {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(invitationURL, forType: .string)
                                }
                                Button(PublicUICopy.text("Create a new invitation",
                                                         "Crear una invitación nueva")) { Task { await coordinator.createInvitation() } }
                            }
                        }.padding(.vertical, 4)
                    } else if !coordinator.isPaired || coordinator.isOwner {
                        Button(coordinator.isPaired ? PublicUICopy.text("Create pairing invitation", "Crear invitación de vinculación")
                                                    : PublicUICopy.text("Create workspace & invitation", "Crear espacio de trabajo e invitación")) {
                            Task { await coordinator.createInvitation() }
                        }
                        .disabled(coordinator.isBusy)
                    }
                    if !coordinator.isPaired {
                        TextField(PublicUICopy.text("Paste invitation link or code",
                                                    "Pega el enlace o código de invitación"), text: $invitationText, axis: .vertical)
                            .lineLimit(2...4)
                        Button(PublicUICopy.text("Connect device…", "Conectar dispositivo…")) { showConnectConsent = true }
                            .disabled(invitationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || coordinator.isBusy)
                    }
                }
            }

            Section(PublicUICopy.text("Linked devices", "Dispositivos vinculados")) {
                switch coordinator.credentialsLoadState {
                case .loading:
                    Text(PublicUICopy.text("Waiting for the saved-device check to finish…",
                                           "Esperando a que termine la revisión del dispositivo guardado…")).foregroundStyle(.secondary)
                case .failed:
                    Text(PublicUICopy.text("Linked-device details are unavailable until Keychain access is restored.",
                                           "Los detalles de los dispositivos vinculados no están disponibles hasta restablecer el acceso al Llavero.")).foregroundStyle(.secondary)
                case .unpaired:
                    Text(PublicUICopy.text("No devices are linked yet.", "Aún no hay dispositivos vinculados.")).foregroundStyle(.secondary)
                case .paired where coordinator.devices.isEmpty:
                    Text(PublicUICopy.text("No devices are linked yet.", "Aún no hay dispositivos vinculados.")).foregroundStyle(.secondary)
                case .paired:
                    EmptyView()
                }
                ForEach(coordinator.credentialsLoadState == .paired ? coordinator.devices : []) { device in
                    HStack {
                        Label(device.name, systemImage: "laptopcomputer.and.iphone")
                        Spacer()
                        if device.id == coordinator.deviceID { Text(SharedMeetingsCopy.thisDevice).font(.caption).foregroundStyle(.secondary) }
                        else if coordinator.isOwner {
                            Button(PublicUICopy.text("Unlink", "Desvincular")) { deviceToRevoke = device }
                                .buttonStyle(.borderless)
                        }
                    }
                }
                if coordinator.isPaired {
                    Button(PublicUICopy.text("Unlink this device…",
                                             "Desvincular este dispositivo…"), role: .destructive) { showDisconnectConfirmation = true }
                }
            }

            Section {
                HStack {
                    Text(PublicUICopy.text("Shared meetings", "Reuniones compartidas")).font(.headline)
                    Spacer()
                    Button { showNewMeeting = true } label: { Label(PublicUICopy.text("New meeting", "Nueva reunión"), systemImage: "plus") }
                        .disabled(!coordinator.isPaired || coordinator.isBusy)
                }
                switch coordinator.credentialsLoadState {
                case .loading:
                    Text(PublicUICopy.text("Waiting for the saved-device check to finish…",
                                           "Esperando a que termine la revisión del dispositivo guardado…")).foregroundStyle(.secondary)
                case .failed:
                    Text(PublicUICopy.text("Shared meetings are unavailable until Keychain access is restored.",
                                           "Las reuniones compartidas no están disponibles hasta restablecer el acceso al Llavero.")).foregroundStyle(.secondary)
                case .unpaired:
                    Text(PublicUICopy.text("No shared meetings yet. Create one here or pair another device.",
                                           "Aún no hay reuniones compartidas. Crea una aquí o vincula otro dispositivo.")).foregroundStyle(.secondary)
                case .paired where coordinator.meetings.isEmpty:
                    Text(PublicUICopy.text("No shared meetings yet.", "Aún no hay reuniones compartidas.")).foregroundStyle(.secondary)
                case .paired:
                    EmptyView()
                }
                ForEach(coordinator.credentialsLoadState == .paired ? coordinator.meetings : []) { meeting in
                    meetingRow(meeting)
                }
                Text(PublicUICopy.text("Only meeting details and recording-segment status are shared. Full audio stays on the device that captured it.",
                                       "Solo se comparten los detalles de la reunión y el estado de los segmentos de grabación. El audio completo permanece en el dispositivo que lo capturó."))
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text(PublicUICopy.text("Meetings", "Reuniones")) }

            if let status = coordinator.statusMessage {
                Section(PublicUICopy.text("Status", "Estado")) { Label(status, systemImage: "checkmark.circle").foregroundStyle(.secondary) }
            }
            if let error = coordinator.errorMessage {
                Section(PublicUICopy.text("Couldn’t complete that action",
                                          "No se pudo completar esa acción")) { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem {
                Button(PublicUICopy.text("Refresh", "Actualizar")) {
                    Task {
                        await coordinator.refresh()
                        if coordinator.isPaired { lastRefreshAt = Date() }
                    }
                }.disabled(coordinator.isBusy)
            }
        }
        // Restarting on the window's active state is what pauses the poll: when
        // the window stops being key the task is cancelled, and when it becomes
        // key again a stale pane refreshes at once. Pairing restarts it too,
        // because refresh() returns immediately while there are no credentials
        // and so must not be counted as a refresh that just happened.
        .task(id: "\(windowIsActive)|\(coordinator.isPaired)") {
            while !Task.isCancelled {
                switch SharedMeetingsPolling.next(
                    windowIsActive: windowIsActive,
                    sinceLastRefresh: lastRefreshAt.map { .seconds(Date().timeIntervalSince($0)) }) {
                case .paused:
                    return
                case .refresh:
                    // Shielded from this task's cancellation: an app switch
                    // mid-request would otherwise surface as "cancelled" in red.
                    await Task { await coordinator.refresh() }.value
                    if coordinator.isPaired { lastRefreshAt = Date() }
                    do { try await Task.sleep(for: SharedMeetingsPolling.interval) }
                    catch { return }
                case .wait(let delay):
                    do { try await Task.sleep(for: delay) }
                    catch { return }
                }
            }
        }
        .confirmationDialog(PublicUICopy.text("Connect this device?",
                                              "¿Conectar este dispositivo?"), isPresented: $showConnectConsent, titleVisibility: .visible) {
            Button(PublicUICopy.text("Connect device", "Conectar dispositivo")) {
                let invitation = invitationText.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { await coordinator.joinInvitation(invitation); invitationText = "" }
            }
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) {}
        } message: {
            Text(PublicUICopy.text("Connecting links this device to the invitation’s owner and shares meeting titles, project names, times, and recording-segment status. It does not transfer audio.",
                                   "Conectar vincula este dispositivo con el propietario de la invitación y comparte títulos de reuniones, nombres de proyectos, horarios y el estado de los segmentos de grabación. No transfiere audio."))
        }
        .confirmationDialog(PublicUICopy.text("Unlink this device?",
                                              "¿Desvincular este dispositivo?"), isPresented: $showDisconnectConfirmation, titleVisibility: .visible) {
            Button(PublicUICopy.text("Unlink device", "Desvincular dispositivo"), role: .destructive) { Task { await coordinator.disconnect() } }
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) {}
        } message: { Text(PublicUICopy.text("This device will stop receiving shared meeting updates. Local recordings remain on this device.",
                                            "Este dispositivo dejará de recibir actualizaciones de reuniones compartidas. Las grabaciones locales permanecen en este dispositivo.")) }
        .confirmationDialog(SharedMeetingsCopy.unlinkDeviceQuestion(deviceToRevoke?.name), isPresented: Binding(
            get: { deviceToRevoke != nil }, set: { if !$0 { deviceToRevoke = nil } }), titleVisibility: .visible) {
            Button(PublicUICopy.text("Unlink device", "Desvincular dispositivo"), role: .destructive) {
                guard let device = deviceToRevoke else { return }
                Task { await coordinator.revokeDevice(device.id); deviceToRevoke = nil }
            }
            Button(PublicUICopy.text("Cancel", "Cancelar"), role: .cancel) { deviceToRevoke = nil }
        } message: { Text(PublicUICopy.text("The device will lose access to shared meeting metadata. Any audio already saved on it remains there.",
                                            "El dispositivo perderá acceso a los metadatos de las reuniones compartidas. El audio ya guardado en él permanece ahí.")) }
        .sheet(isPresented: $showNewMeeting) { newMeetingSheet }
        .sheet(isPresented: $showNewProject, onDismiss: { projectTargetMeeting = nil }) { newProjectSheet }
    }

    @ViewBuilder private func meetingRow(_ meeting: SharedMeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(meeting.title).font(.headline)
                Spacer()
                Text(meeting.startAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text(SharedMeetingsCopy.projectLabel(meeting.projectName))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let rawURL = meeting.meetingURL, let url = Self.safeHTTPURL(rawURL) {
                    Menu(PublicUICopy.text("Join", "Unirse")) {
                        Button(PublicUICopy.text("Join without recording", "Unirse sin grabar")) { NSWorkspace.shared.open(url) }
                        if let lease = coordinator.activeLease, lease.sessionId == meeting.id,
                           lease.deviceId != coordinator.deviceID {
                            Button(PublicUICopy.text("Take over and record here",
                                                     "Tomar el control y grabar aquí")) { joinWithRecording(meeting, url: url, takeover: true) }
                        } else {
                            Button(PublicUICopy.text("Join and record here",
                                                     "Unirse y grabar aquí")) { joinWithRecording(meeting, url: url, takeover: false) }
                        }
                    }.menuStyle(.borderlessButton)
                }
                Menu(PublicUICopy.text("Project", "Proyecto")) {
                    Button(SharedMeetingsCopy.noProject) { Task { await coordinator.updateProject(meeting, projectName: nil) } }
                    ForEach(AliasStore.shared.projects.filter { !$0.isArchived }.sorted { $0.name < $1.name }) { project in
                        Button(project.name) { Task { await coordinator.updateProject(meeting, projectName: project.name) } }
                    }
                    Divider()
                    Button(PublicUICopy.text("Create project…", "Crear proyecto…")) {
                        projectTargetMeeting = meeting
                        projectName = ""; projectError = nil; showNewProject = true
                    }
                }.menuStyle(.borderlessButton)
            }
            if let lease = coordinator.activeLease, lease.sessionId == meeting.id {
                let owner = coordinator.devices.first(where: { $0.id == lease.deviceId })?.name
                    ?? (lease.deviceId == coordinator.deviceID ? SharedMeetingsCopy.thisDevice
                                                               : SharedMeetingsCopy.anotherDevice)
                Label(SharedMeetingsCopy.recordingOn(owner), systemImage: "record.circle.fill").font(.caption).foregroundStyle(.orange)
                ForEach(coordinator.segments.filter { $0.sessionId == meeting.id }) { segment in
                    segmentRow(segment)
                }
                if lease.deviceId != coordinator.deviceID {
                    Button(PublicUICopy.text("Take over on this Mac…",
                                             "Tomar el control en este Mac…")) { Task { await coordinator.recordHere(meeting, takeOver: true) } }
                        .disabled(coordinator.isBusy)
                } else if coordinator.isRecordingHere {
                    Button(PublicUICopy.text("Stop recording on this Mac",
                                             "Detener la grabación en este Mac"), role: .destructive) { coordinator.stopRecording() }
                }
            } else {
                ForEach(coordinator.segments.filter { $0.sessionId == meeting.id }) { segment in
                    segmentRow(segment)
                }
                Button(PublicUICopy.text("Record here on this Mac…",
                                         "Grabar aquí en este Mac…")) { Task { await coordinator.recordHere(meeting, takeOver: false) } }
                    .disabled(!coordinator.isPaired || coordinator.isBusy)
            }
        }
        .padding(.vertical, 5)
    }

    private func segmentRow(_ segment: SharedSegmentRecord) -> some View {
        let name = coordinator.devices.first(where: { $0.id == segment.deviceId })?.name
            ?? (segment.deviceId == coordinator.deviceID ? SharedMeetingsCopy.thisDevice
                                                         : SharedMeetingsCopy.unlinkedDevice)
        let start = Date(timeIntervalSince1970: segment.startedAtMs / 1_000)
        let end = segment.endedAtMs.map { Date(timeIntervalSince1970: $0 / 1_000) }
        return Label("\(name) · \(start.formatted(date: .omitted, time: .shortened))\(end.map { "–\($0.formatted(date: .omitted, time: .shortened))" } ?? " · \(segment.status)")", systemImage: "waveform")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func joinWithRecording(_ meeting: SharedMeetingRecord, url: URL, takeover: Bool) {
        Task {
            await coordinator.recordHere(meeting, takeOver: takeover)
            if coordinator.isRecordingHere, coordinator.activeLease?.sessionId == meeting.id {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private var newMeetingSheet: some View {
        SharedMeetingCreateSheet(projects: AliasStore.shared.projects.filter { !$0.isArchived }, createProject: createProject(named:)) { title, projectName, meetingURL in
            Task { await coordinator.createMeeting(title: title, projectName: projectName, meetingURL: meetingURL) }
            showNewMeeting = false
        } onCancel: { showNewMeeting = false }
        .frame(width: 460)
    }

    private func createProject(named name: String) -> Project? {
        do {
            let project = try AliasStore.shared.createProject(named: name)
            projectError = nil
            Task { await coordinator.refresh() }
            return project
        } catch {
            projectError = error.localizedDescription
            return nil
        }
    }

    private var newProjectSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(PublicUICopy.text("Create local project", "Crear proyecto local")).font(.title2.weight(.semibold))
            TextField(PublicUICopy.text("Project name", "Nombre del proyecto"), text: $projectName)
            if let projectError { Text(projectError).font(.caption).foregroundStyle(.red) }
            HStack { Spacer()
                Button(PublicUICopy.text("Cancel", "Cancelar")) { showNewProject = false }
                Button(PublicUICopy.text("Create project", "Crear proyecto")) {
                    do {
                        let project = try AliasStore.shared.createProject(named: projectName)
                        projectError = nil; showNewProject = false
                        if let meeting = projectTargetMeeting {
                            Task { await coordinator.updateProject(meeting, projectName: project.name) }
                        } else {
                            Task { await coordinator.refresh() }
                        }
                    } catch { projectError = error.localizedDescription }
                }.buttonStyle(.borderedProminent).disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 400)
    }

    private static func qrImage(for value: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 148, height: 148))
    }

    fileprivate static func safeHTTPURL(_ raw: String) -> URL? {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              components.host?.isEmpty == false else { return nil }
        return components.url
    }
}

private struct SharedMeetingCreateSheet: View {
    @State private var projects: [Project]
    let createProject: (String) -> Project?
    let onCreate: (String, String?, String?) -> Void
    let onCancel: () -> Void
    @State private var title = ""
    @State private var projectName = ""
    @State private var meetingURL = ""
    @State private var newProjectName = ""
    @State private var projectError: String?
    @State private var meetingURLError: String?

    init(projects: [Project], createProject: @escaping (String) -> Project?,
         onCreate: @escaping (String, String?, String?) -> Void, onCancel: @escaping () -> Void) {
        _projects = State(initialValue: projects)
        self.createProject = createProject
        self.onCreate = onCreate
        self.onCancel = onCancel
    }

    var body: some View {
        Form {
            TextField(PublicUICopy.text("Meeting title", "Título de la reunión"), text: $title)
            Picker(PublicUICopy.text("Project", "Proyecto"), selection: $projectName) {
                Text(SharedMeetingsCopy.noProject).tag("")
                ForEach(projects) { Text($0.name).tag($0.name) }
            }
            HStack {
                TextField(PublicUICopy.text("New local project name", "Nombre del proyecto local nuevo"), text: $newProjectName)
                Button(PublicUICopy.text("Create project", "Crear proyecto")) {
                    if let created = createProject(newProjectName) {
                        if !projects.contains(where: { $0.id == created.id }) { projects.append(created) }
                        projectName = created.name; newProjectName = ""; projectError = nil
                    } else { projectError = SharedMeetingsCopy.projectNameUnsaveable }
                }.disabled(newProjectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let projectError { Text(projectError).font(.caption).foregroundStyle(.red) }
            TextField(PublicUICopy.text("Meeting link (optional)", "Enlace de reunión (opcional)"), text: $meetingURL)
                .onChange(of: meetingURL) { _, value in
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    meetingURLError = !trimmed.isEmpty && SharedMeetingsPanel.safeHTTPURL(trimmed) == nil
                        ? SharedMeetingsCopy.invalidMeetingLink : nil
                }
            if let meetingURLError { Text(meetingURLError).font(.caption).foregroundStyle(.red) }
            Text(PublicUICopy.text("The meeting will be shared as metadata only. Start recording separately on the device that should capture its local microphone.",
                                   "La reunión se compartirá solo como metadatos. Inicia la grabación por separado en el dispositivo que debe capturar su micrófono local."))
                .font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button(PublicUICopy.text("Cancel", "Cancelar"), action: onCancel)
                Button(PublicUICopy.text("Create meeting", "Crear reunión")) {
                    onCreate(title.trimmingCharacters(in: .whitespacesAndNewlines), projectName.isEmpty ? nil : projectName,
                             meetingURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : meetingURL)
                }.buttonStyle(.borderedProminent).disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || meetingURLError != nil)
            }
        }.formStyle(.grouped).padding(12).frame(width: 440, height: 300)
    }
}
