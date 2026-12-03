import AppKit
import SwiftUI

/// Manual capture works without calendar access or a browser extension.
@MainActor
final class NewRecordingWindowController: NSWindowController {
    static let shared = NewRecordingWindowController()
    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 510),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = PublicUICopy.text("New recording", "Nueva grabación")
        window.contentMinSize = NSSize(width: 560, height: 510)
        window.isReleasedWhenClosed = false
        super.init(window: window)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    func show() {
        guard DebugFixtures.bypassSignIn || AccountAgendaModel.shared.account.map({ !$0.expired }) == true else {
            WorkspaceWindowController.shared.show()
            return
        }
        guard !RecordingService.shared.isRecording else { WorkspaceWindowController.shared.show(); return }
        if window?.isVisible != true {
            window?.contentView = NSHostingView(rootView: NewRecordingView { [weak self] in self?.close() })
            window?.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct MeetingAudioApp: Identifiable {
    let id: String
    let name: String
}

private struct NewRecordingView: View {
    @State private var title = ""
    @State private var audioSource = MeetingAudioPresentation.defaultSource
    @State private var apps: [MeetingAudioApp] = []
    @State private var outputCheck = MacOutputCheck.shared
    @State private var starting = false
    @State private var error: String?
    @State private var recorder = RecordingService.shared
    let onClose: () -> Void

    private func copy(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ScrollView {
                recordingOptions
            }
            HStack {
                Text(copy("Saved on this Mac", "Se guarda en este Mac")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(copy("Cancel", "Cancelar")) { onClose() }.keyboardShortcut(.cancelAction).disabled(starting)
                Button(starting ? copy("Starting…", "Iniciando…") : copy("Start recording", "Iniciar grabación")) { start() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(starting || outputCheck.phase == .running || selectedAppIsClosed)
            }
        }.padding(28).frame(minWidth: 560, minHeight: 510)
            .onAppear { refreshApps() }
            .onDisappear { outputCheck.cancel() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
                if let window = note.object as? NSWindow, window === NewRecordingWindowController.shared.window {
                    outputCheck.cancel()
                }
            }
    }

    private var recordingOptions: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(copy("A place for every conversation", "Un espacio para cada conversación"), systemImage: "waveform")
                .font(.title2.weight(.semibold))
            Text(copy("Choose what to record. The name can wait until afterwards.", "Elige qué grabar. El nombre puede esperar."))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 7) {
                Text(copy("Meeting name (optional)", "Nombre de la reunión (opcional)")).font(.headline)
                TextField(copy("e.g. Weekly team meeting", "Por ejemplo: Reunión semanal"), text: $title)
                    .textFieldStyle(.roundedBorder)
                Text(copy("Leave it blank and Hall-e asks once recording has started.", "Déjalo en blanco y Hall-e lo pregunta cuando la grabación ya empezó."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 9) {
                Text(copy("Audio source", "Fuente de audio")).font(.headline)
                if MeetingAudioPresentation.offersMacAudio {
                    Picker(copy("Record", "Grabar"), selection: $audioSource) {
                        Text(MeetingAudioPresentation.macAndMicrophone).tag(MeetingAudioSource.computer)
                        Text(copy("Microphone only · in person", "Solo micrófono · presencial")).tag(MeetingAudioSource.microphoneOnly)
                        ForEach(apps) { app in
                            Text(copy("\(app.name) audio + microphone", "Audio de \(app.name) + micrófono"))
                                .tag(MeetingAudioSource.application(app.id))
                        }
                        if case .application(let id) = audioSource, selectedAppIsClosed {
                            Text(copy("Selected app is closed", "La app seleccionada está cerrada"))
                                .tag(MeetingAudioSource.application(id))
                        }
                    }.labelsHidden()
                    Text(MeetingAudioPresentation.explanation(for: audioSource))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if selectedAppIsClosed {
                        Text(copy("Reopen the app and refresh, or choose another source.",
                                  "Vuelve a abrir la app y actualiza la lista, o elige otra fuente."))
                            .font(.callout).foregroundStyle(.orange)
                    }
                    if #available(macOS 14.2, *), audioSource.includesOutput {
                        Button(copy("Test Mac audio", "Probar audio del Mac")) { outputCheck.start() }
                            .disabled(starting || outputCheck.phase == .running || recorder.isRecording)
                            .accessibilityIdentifier("recording.testMacAudio")
                        Text(outputCheck.message).font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("recording.testMacAudio.result")
                        if outputCheck.phase == .failed {
                            Button(copy("Open audio recording settings", "Abrir ajustes de grabación de audio")) {
                                SystemSettingsOpener.openSystemAudioPrivacy()
                            }.buttonStyle(.link)
                        }
                    }
                    Button(copy("Refresh open apps", "Actualizar apps abiertas")) { refreshApps() }
                        .buttonStyle(.link)
                } else {
                    Text(MeetingAudioPresentation.microphoneOnlyExplanation)
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Label(copy("Tell everyone before recording.", "Avisa a todos antes de grabar."), systemImage: "person.2")
                .font(.callout)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                if recorder.micAuthorization == .denied {
                    Button(copy("Open microphone settings", "Abrir ajustes del micrófono")) { SystemSettingsOpener.openMicrophonePrivacy() }
                } else if audioSource != .microphoneOnly {
                    Button(copy("Open audio recording settings", "Abrir ajustes de grabación de audio")) {
                        SystemSettingsOpener.openSystemAudioPrivacy()
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var selectedAppIsClosed: Bool {
        guard case .application(let id) = audioSource else { return false }
        return !apps.contains { $0.id == id }
    }

    private func refreshApps() {
        guard MeetingAudioPresentation.offersMacAudio else { return }
        var seen = Set<String>()
        apps = NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier,
                  id != AppPaths.bundleID, seen.insert(id).inserted else { return nil }
            return MeetingAudioApp(id: id, name: app.localizedName ?? id)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// ADR 0009 §9: a recording with no calendar event becomes an ad hoc meeting
    /// at the moment it starts. `AdHocMeeting.start` owns the ordering —
    /// recording first, then the persisted meeting, then the name prompt.
    private func start() {
        guard outputCheck.phase != .running else { return }
        starting = true; error = nil
        let source = audioSource
        var sessionID: UUID?
        Task { @MainActor in
            let outcome = await AdHocMeeting.start(
                enteredName: title,
                startCapture: { meeting, event in
                    sessionID = await recorder.startCall(for: event, notePath: nil, sourceKind: .manual,
                                                          audioSource: source) { session in
                        // Synchronously, before the capture can be picked up by
                        // a queued-job sweep: a recording whose Stop question is
                        // still open belongs to the question, not to the queue.
                        let asking = AdHocMeeting.shouldAskToDiscard(session) && !recorder.isTerminating
                        if asking { RecordingCoordinator.holdForStopAnswer(sessionID: session.id) }
                        Task { @MainActor in
                            defer { RecordingCoordinator.releaseStopAnswerHold(sessionID: session.id) }
                            // Transcription takes the session from here, so the
                            // name panel retires; a name answered in between is
                            // queued by the rename service, never dropped.
                            AdHocNamePanelController.shared.dismissIfAsking(dedupKey: event.dedupKey)
                            await AdHocMeeting.stop(
                                meetingID: meeting.id, stoppedAt: session.endedAt ?? Date(),
                                askToDiscard: asking,
                                // Stop replaces the placeholder hour with the real end.
                                finishMeeting: { id, endedAt in
                                    await LocalCaptureEventStore.shared.finish(
                                        id: id, at: endedAt, minimumDuration: AdHocMeeting.minimumDuration)
                                },
                                confirmDiscard: { AdHocDiscardPrompt.askToDiscard() },
                                discard: { try await RecordingDeletionService.discardAtStop(session) },
                                // The snapshot carries a name typed into the
                                // prompt while this capture was running.
                                process: {
                                    await RecordingCoordinator.finishCall(session: session,
                                                                          event: session.eventSnapshot ?? event)
                                },
                                reportDiscardFailure: { AdHocDiscardPrompt.reportFailure($0) })
                        }
                    }
                    return sessionID
                },
                persist: { meeting in
                    // Before the write, not after it: `attachCall` only works
                    // while the capture is running, and a Stop during the write
                    // would otherwise leave the session without the meeting id
                    // its note update and its resumed retry are routed by.
                    if let id = sessionID {
                        recorder.attachCall(sessionID: id, identityKey: meeting.identityKey,
                                            localCaptureEventID: meeting.id)
                    }
                    var scoped = meeting
                    scoped.ownerPartition = recorder.currentSession?.captureOwnerPartition
                    try await LocalCaptureEventStore.shared.persist(adHoc: scoped)
                },
                askForName: { meeting, placeholder in
                    AdHocNamePanelController.shared.ask(placeholder: placeholder, eventID: meeting.id,
                                                        dedupKey: meeting.unifiedEvent.dedupKey)
                },
                isCapturing: { recorder.isRecording },
                // The capture is already running; a failed write only means the
                // meeting is missing from the agenda, never a lost recording.
                reportPersistFailure: { Log.rec.error("ad hoc meeting create failed: \($0, privacy: .public)") })
            starting = false
            guard let id = outcome.sessionID else {
                if case .failed(let message) = recorder.state {
                    error = message
                } else {
                    error = copy("Another recording is already starting or stopping. Try again after it finishes.", "Ya hay otra grabación iniciándose o deteniéndose. Intenta cuando termine.")
                }
                return
            }
            WorkspaceWindowController.shared.showRecording(id: id)
            onClose()
        }
    }
}
