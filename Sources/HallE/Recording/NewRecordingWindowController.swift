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
    /// Opening a *different* window and saying nothing is what this used to do
    /// for all three refusals — the worst of them being "you are already
    /// recording", where the owner asked for a recording and got the Workspace.
    func show() {
        if let refusal = RecordingQuickStart.Refusal.current() {
            RecordingQuickStart.report(refusal)
            return
        }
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

/// Internal rather than private only so the offscreen snapshot harness can host
/// it without `show()`, which activates the app and orders a real window in.
struct NewRecordingView: View {
    @State private var title = ""
    @State private var audioSource = MeetingAudioPresentation.preferredSource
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
            VStack(alignment: .leading, spacing: 7) {
                Text(copy("Meeting name (optional)", "Nombre de la reunión (opcional)")).font(.headline)
                TextField(copy("e.g. Weekly team meeting", "Por ejemplo: Reunión semanal"), text: $title)
                    .textFieldStyle(.roundedBorder)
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
            Label(RecordingConsentCopy.tellEveryone, systemImage: "person.2")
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
    /// at the moment it starts. `RecordingQuickStart` owns the ordering —
    /// recording first, then the persisted meeting, then the name prompt — and
    /// is shared with the one-click entry points, so this window and they can
    /// never drift into two different start sequences.
    private func start() {
        guard outputCheck.phase != .running else { return }
        starting = true; error = nil
        let source = audioSource
        let name = title
        Task { @MainActor in
            let outcome = await RecordingQuickStart.start(enteredName: name, source: source)
            starting = false
            guard let id = outcome.sessionID else {
                error = outcome.failure
                return
            }
            // Only here: a source chosen by hand, in a start that succeeded.
            MeetingAudioPresentation.remember(source)
            WorkspaceWindowController.shared.showRecording(id: id)
            onClose()
        }
    }
}
