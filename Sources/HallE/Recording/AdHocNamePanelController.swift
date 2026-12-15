import AppKit
import SwiftUI

/// The name prompt that follows Record when there was no calendar event
/// (ADR 0009 §9). It is a floating panel rather than a sheet or an `NSAlert`
/// deliberately: the recording is already running, and a modal run loop would
/// stall the capture timer and hide the Stop button behind it.
///
/// Answering is optional. *Omitir*, closing the panel and simply ignoring it
/// all leave the generated placeholder, which stays editable afterwards from
/// the recording's own view.
@MainActor
final class AdHocNamePanelController: NSWindowController, NSWindowDelegate {
    static let shared = AdHocNamePanelController()

    private init() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 170),
                            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = PublicUICopy.text("Name this recording", "Ponle nombre a esta grabación")
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The meeting this panel is currently asking about, so a Stop can retire it.
    private(set) var askingDedupKey: String?

    func ask(placeholder: String, eventID: String, dedupKey: String) {
        askingDedupKey = dedupKey
        let view = AdHocNameView(placeholder: placeholder) { [weak self] answer in
            Task { @MainActor in
                await AdHocMeetingRenameService.applyPanelAnswer(answer, placeholder: placeholder,
                                                                 eventID: eventID, dedupKey: dedupKey)
                self?.close()
            }
        }
        // Sized from the content, not from the panel's 170-point content rect:
        // the consent notice adds a row, Spanish wraps where English does not,
        // and a clipped notice is the same as no notice at all.
        let hosting = NSHostingView(rootView: view)
        window?.setContentSize(hosting.fittingSize)
        window?.contentView = hosting
        window?.center()
        // Order front without taking focus: the user may be mid-conversation.
        window?.orderFrontRegardless()
    }

    /// Stop hands the recording to the transcription pipeline, which takes
    /// ownership of the session and re-saves it, so the panel retires there and
    /// the placeholder stays editable from the recording's own view. A name
    /// submitted in the instant before this is queued by
    /// `AdHocMeetingRenameService` and applied once processing ends.
    func dismissIfAsking(dedupKey: String) {
        guard askingDedupKey == dedupKey else { return }
        close()
    }

    override func close() {
        askingDedupKey = nil
        super.close()
    }
}

/// The *Guardar* / *Descartar* question a very short recording asks at Stop
/// (ADR 0009 §9, *Mistaken Record*). It is deliberately modal and deliberately
/// first: nothing is transcribed, filed or uploaded until it is answered, and
/// *Guardar* is the default, so dismissing it keeps the recording.
@MainActor
enum AdHocDiscardPrompt {
    static func askToDiscard() -> Bool {
        let alert = NSAlert()
        alert.messageText = PublicUICopy.text("Keep this recording?", "¿Guardar esta grabación?")
        alert.informativeText = PublicUICopy.text(
            "It lasted less than \(Int(AdHocMeeting.shortRecordingThreshold)) seconds. Discarding deletes the audio and removes the meeting from the agenda; nothing is transcribed.",
            "Duró menos de \(Int(AdHocMeeting.shortRecordingThreshold)) segundos. Al descartarla se borra el audio y la reunión desaparece de la agenda; no se transcribe nada.")
        alert.addButton(withTitle: PublicUICopy.text("Save", "Guardar"))
        alert.addButton(withTitle: PublicUICopy.text("Discard", "Descartar"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// A discard that could not be carried out keeps the recording, and says
    /// so: a failure must never look like a deletion.
    static func reportFailure(_ error: Error) {
        Log.rec.error("short recording discard failed: \(error, privacy: .public)")
        let alert = NSAlert()
        alert.messageText = PublicUICopy.text("The recording was kept", "La grabación se conservó")
        alert.informativeText = PublicUICopy.text(
            "It could not be discarded: \(error.localizedDescription) You can delete it from the recording's own view.",
            "No se pudo descartar: \(error.localizedDescription) Puedes eliminarla desde la vista de la grabación.")
        alert.addButton(withTitle: PublicUICopy.text("OK", "Entendido"))
        alert.runModal()
    }
}

/// Internal, not private, only so `UISnapshotRenderTests` can render it: this
/// is the surface that carries the recording consent notice on the one-click
/// path, so it has to be lookable-at in both languages.
struct AdHocNameView: View {
    let placeholder: String
    /// Nil means skip.
    let onAnswer: (String?) -> Void
    @State private var name: String

    init(placeholder: String, onAnswer: @escaping (String?) -> Void) {
        self.placeholder = placeholder
        self.onAnswer = onAnswer
        _name = State(initialValue: placeholder)
    }

    private func copy(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(copy("Recording has started.", "La grabación ya empezó."), systemImage: "record.circle.fill")
                .foregroundStyle(.red).font(.callout)
            // The same sentence the New Recording window shows before Start.
            // The popover, the status menu, the Workspace toolbar and
            // onboarding now start the capture directly, and this panel is the
            // surface they all open the instant it begins — so the notice has
            // to be here, or routing past the window would have dropped it.
            Label(RecordingConsentCopy.tellEveryoneNow, systemImage: "person.2")
                .font(.callout)
            Text(copy("Give it a name now, or leave it and rename it later.",
                      "Ponle nombre ahora o déjalo y renómbralo después."))
                .font(.caption).foregroundStyle(Grafito.muted).fixedSize(horizontal: false, vertical: true)
            TextField(placeholder, text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { onAnswer(name) }
            HStack {
                Spacer()
                Button(copy("Skip", "Omitir")) { onAnswer(nil) }.keyboardShortcut(.cancelAction)
                Button(copy("Save name", "Guardar nombre")) { onAnswer(name) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 420)
        .background(Grafito.background)
        .foregroundStyle(Grafito.text)
        .tint(Grafito.prominentBlue)
    }
}
