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
        window?.contentView = NSHostingView(rootView: view)
        window?.center()
        // Order front without taking focus: the user may be mid-conversation.
        window?.orderFrontRegardless()
    }

    /// Stop hands the recording to the transcription pipeline, which takes
    /// ownership of the session and re-saves it; a name answered after that
    /// would be overwritten. The panel therefore retires at Stop, and the
    /// placeholder stays editable from the recording's own view.
    func dismissIfAsking(dedupKey: String) {
        guard askingDedupKey == dedupKey else { return }
        close()
    }

    override func close() {
        askingDedupKey = nil
        super.close()
    }
}

private struct AdHocNameView: View {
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
            Text(copy("Give it a name now, or leave it and rename it later.",
                      "Ponle nombre ahora o déjalo y renómbralo después."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField(placeholder, text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { onAnswer(name) }
            HStack {
                Spacer()
                Button(copy("Skip", "Omitir")) { onAnswer(nil) }.keyboardShortcut(.cancelAction)
                Button(copy("Save name", "Guardar nombre")) { onAnswer(name) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width: 420)
    }
}
