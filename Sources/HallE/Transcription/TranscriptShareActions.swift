import SwiftUI
import AppKit

// The three ways a transcript leaves Hall-e, in one row, so every place that
// shows a transcript offers the same three and renders them through the same
// `TranscriptShareFormatter`.
//
//   Copiar transcripción  — the Markdown on the pasteboard, confirmed on screen
//   Descargar .md         — NSSavePanel, prefilled `YYYY-MM-DD Título.md`
//   Compartir…            — NSSharingServicePicker with the .md file
//
// Copy is the prominent one: it is what someone pasting into a chat with an AI
// actually wants, and it is the owner's first-named action.
//
// A cloud share link belongs here later. It would be a fourth button over the
// same `document()` closure; nothing above this row has to change for it.

/// Builds the file a share hands over, and puts text on the pasteboard.
/// Separated from the view so the file naming and the temporary-file hygiene
/// can be read — and changed — without reading SwiftUI.
enum TranscriptShareService {
    static func copy(_ markdown: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
    }

    /// A private copy under the user's temporary directory, for the share sheet
    /// to hand to another app. `nil` when it cannot be written, so the caller
    /// shows nothing rather than an empty sheet.
    static func temporaryFile(markdown: String, fileName: String) -> URL? {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Hall-e Transcripts", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let file = folder.appendingPathComponent(fileName)
            try Data(markdown.utf8).write(to: file, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return file
        } catch {
            Log.rec.error("transcript share file failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
            return nil
        }
    }
}

/// Assembles the document for a local recording. Kept out of the view so the
/// cost is paid once, on a click, rather than on every render — and out of
/// `TranscriptShareFormatter`, which stays pure.
@MainActor
enum TranscriptShareBuilder {
    /// `recordingsRoot` mirrors `TranscriptReadCache.load(_:in:)`, so a test
    /// reads a temporary library rather than the installed one.
    /// `photos` are the account copy's, when this recording has one: the same
    /// "Fotos adjuntas (N)" section the account transcript exports, so the two
    /// `.md` files for one meeting do not disagree (ADR 0012 P1).
    static func document(for session: RecordingSession,
                         in recordingsRoot: URL = AppPaths.recordingsDir,
                         notes: MeetingNotesStore = MeetingNotesStore(),
                         photos: [AccountMeetingPhoto] = [],
                         allowWithoutTranscript: Bool = false) -> TranscriptShareDocument? {
        let loaded = TranscriptReadCache.load(session, in: recordingsRoot)
        let clips = ScreenRecordingArtifacts.clips(for: session, in: recordingsRoot)
        let notice = ScreenRecordingNotice.block(for: clips)
        let savedNotes = try? notes.load(sessionID: session.id)
        let insights = MeetingInsightsStore.load(session, in: recordingsRoot)
        // Same rule as `ScreenRecordingArtifacts.canShare`: a meeting whose
        // transcription completed with no segments but which has video still
        // has the notice to hand over, and that is the point of ADR 0011 D6.
        let hasNotes = savedNotes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        guard allowWithoutTranscript || loaded?.text.isEmpty == false || notice != nil || (hasNotes && insights != nil) else {
            return nil
        }
        return TranscriptShareDocument(
            title: session.eventTitle,
            date: session.startedAt,
            duration: duration(session, loaded: loaded),
            project: project(session),
            participants: participants(session),
            notes: savedNotes,
            summary: insights?.summary,
            decisions: insights?.decisions ?? [],
            actionItems: (insights?.actionItems ?? []).map(MeetingInsightsStore.formattedActionItem),
            followUps: insights?.followUps ?? [],
            screenRecordingNotice: notice,
            segments: loaded?.segments ?? [],
            photoFileNames: photos.enumerated().map { AccountMeetingPhoto.fileName(index: $0.offset, photo: $0.element) })
    }

    /// The wall-clock span when the recording finished, and the end of the last
    /// segment otherwise, so a transcript imported as text still states one.
    private static func duration(_ session: RecordingSession, loaded: LoadedTranscript?) -> TimeInterval? {
        if let ended = session.endedAt {
            let span = ended.timeIntervalSince(session.startedAt)
            if span > 0 { return span }
        }
        let end = (loaded?.segments ?? []).compactMap { segment -> TimeInterval? in
            let end = segment.start + segment.duration
            return end.isFinite ? end : nil
        }.max()
        return end.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The folder the recording is actually filed under, falling back to an
    /// explicit project assignment when a text-only cloud transcript was
    /// reassigned without moving its folder. `Unclassified` drops the field.
    private static func project(_ session: RecordingSession) -> String? {
        if let first = session.folderPath?.split(separator: "/").first.map(String.init),
           first != RecordingFolderName.unclassifiedProject {
            return first
        }
        if let assigned = session.eventSnapshot?.projectId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !assigned.isEmpty,
           assigned.caseInsensitiveCompare(RecordingFolderName.unclassifiedProject) != .orderedSame {
            return AliasStore.shared.projectName(for: assigned) ?? assigned
        }
        return nil
    }

    /// Names where the calendar gave one, addresses otherwise. Nothing is
    /// invented for an attendee the snapshot knows nothing about.
    private static func participants(_ session: RecordingSession) -> [String] {
        (session.eventSnapshot?.attendees ?? []).compactMap { attendee in
            let name = attendee.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let name, !name.isEmpty { return name }
            let email = attendee.email?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (email?.isEmpty == false) ? email : nil
        }
    }
}

/// An invisible AppKit view, so `NSSharingServicePicker` has something real to
/// anchor to. SwiftUI has `ShareLink`, but it wants its payload while the body
/// renders — and building the Markdown costs a transcript decode, which must
/// not happen on every render of a view that also hosts a search field.
/// Held in `@State`, not in the representable's `Coordinator`: `TranscriptShareBar`
/// is re-initialized on every render of the view above it — every keystroke in
/// the transcript search field — and a plain stored property would hand back a
/// fresh, empty box each time while SwiftUI kept using the original coordinator.
@MainActor private final class ShareAnchorBox {
    weak var view: NSView?
}

private struct ShareAnchor: NSViewRepresentable {
    let box: ShareAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        box.view = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { box.view = nsView }
}

/// Which account recording a share link would publish. `nil` for a transcript
/// with no copy on the service — a purely local recording — which is why the
/// fourth button is absent there rather than disabled.
struct AccountShareTarget: Equatable {
    let meetingId: String
    let recordingId: String
}

/// The actions. `document` is called on click and never during a render.
struct TranscriptShareBar: View {
    /// Built when a button is pressed. `nil` means there is nothing to share.
    let document: () -> TranscriptShareDocument?
    /// Cheap enough to ask for on every render, unlike `document`.
    var isEnabled: Bool = true
    /// Present when this transcript also exists on the account service, so a
    /// public link can be made for it (ADR 0012, S6a).
    var shareTarget: AccountShareTarget? = nil
    /// Resolves (or materializes on demand) the ready-to-open `YYYY-MM-DD Title.md`
    /// file on this Mac, powering 1-click "Open .md" and "Reveal .md".
    var openMarkdown: (() -> URL?)? = nil

    @State private var confirmedCopy = false
    @State private var failure: String?
    @State private var anchor = ShareAnchorBox()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            row
            // Under the buttons, not in them: what a public link does has to be
            // readable before the click, and a row of buttons is no place for
            // a sentence.
            if shareTarget != nil { AccountShareLinkNotice() }
        }
        .accessibilityElement(children: .contain)
    }

    private var row: some View {
        HStack(spacing: 8) {
            Button {
                copy()
            } label: {
                Label(confirmedCopy ? PublicUICopy.text("Copied", "Copiada")
                                    : PublicUICopy.text("Copy transcript", "Copiar transcripción"),
                      systemImage: confirmedCopy ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.borderedProminent).controlSize(.small).disabled(!isEnabled)
            // The label follows the state, so VoiceOver hears the confirmation
            // too rather than always hearing the idle title.
            .accessibilityLabel(confirmedCopy
                ? PublicUICopy.text("Transcript copied", "Transcripción copiada")
                : PublicUICopy.text("Copy transcript as Markdown", "Copiar la transcripción como Markdown"))
            .help(PublicUICopy.text("Copy the transcript as Markdown, ready to paste",
                                    "Copia la transcripción como Markdown, lista para pegar"))

            if openMarkdown != nil {
                Button { openMaterializedMarkdown() } label: {
                    Label(PublicUICopy.text("Open .md", "Abrir .md"), systemImage: "doc.text")
                }
                .buttonStyle(.bordered).controlSize(.small).disabled(!isEnabled)
                .accessibilityLabel(PublicUICopy.text("Open Markdown file", "Abrir archivo .md"))
                .help(PublicUICopy.text("Open the ready .md file on this Mac",
                                        "Abrir el archivo .md listo en este Mac"))

                Button { revealMaterializedMarkdown() } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless).disabled(!isEnabled)
                .accessibilityLabel(PublicUICopy.text("Reveal .md in Finder", "Mostrar .md en Finder"))
                .help(PublicUICopy.text("Reveal .md in Finder", "Mostrar .md en Finder"))
            }

            Button { download() } label: { Image(systemName: "arrow.down.doc") }
                .buttonStyle(.borderless).disabled(!isEnabled)
                .accessibilityLabel(PublicUICopy.text("Download as Markdown", "Descargar .md"))
                .help(PublicUICopy.text("Download as a .md file", "Descargar como archivo .md"))

            Button { share() } label: { Image(systemName: "square.and.arrow.up") }
                .buttonStyle(.borderless).disabled(!isEnabled)
                .accessibilityLabel(PublicUICopy.text("Share transcript", "Compartir transcripción"))
                .help(PublicUICopy.text("Share…", "Compartir…"))

            if let shareTarget {
                AccountShareLinkControls(target: shareTarget)
            }

            ShareAnchor(box: anchor).frame(width: 1, height: 1).accessibilityHidden(true)

            if let failure {
                Text(failure).font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
        }
    }

    private func copy() {
        guard let markdown = markdown() else { return }
        TranscriptShareService.copy(markdown)
        failure = nil
        confirmedCopy = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            confirmedCopy = false
        }
    }

    private func download() {
        guard let document = document() else { return }
        let markdown = TranscriptShareFormatter.markdown(document, locale: AppLanguageStore.shared.locale)
        guard !markdown.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = TranscriptShareFormatter.fileName(title: document.title, date: document.date)
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(markdown.utf8).write(to: url, options: [.atomic])
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func share() {
        guard let document = document() else { return }
        let markdown = TranscriptShareFormatter.markdown(document, locale: AppLanguageStore.shared.locale)
        guard !markdown.isEmpty else { return }
        let name = TranscriptShareFormatter.fileName(title: document.title, date: document.date)
        // The file when one can be written — a .md travels better through Mail
        // and AirDrop than a wall of text — and the text itself when it cannot,
        // so the sheet always opens with something in it.
        let items: [Any] = TranscriptShareService.temporaryFile(markdown: markdown, fileName: name)
            .map { [$0] } ?? [markdown]
        guard let view = anchor.view ?? NSApp.keyWindow?.contentView else { return }
        failure = nil
        NSSharingServicePicker(items: items)
            .show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    private func openMaterializedMarkdown() {
        guard let url = openMarkdown?() else {
            failure = PublicUICopy.text("Could not open the Markdown file.", "No se pudo abrir el archivo .md.")
            return
        }
        failure = nil
        NSWorkspace.shared.open(url)
    }

    private func revealMaterializedMarkdown() {
        guard let url = openMarkdown?() else {
            failure = PublicUICopy.text("Could not locate the Markdown file.", "No se pudo encontrar el archivo .md.")
            return
        }
        failure = nil
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func markdown() -> String? {
        guard let document = document() else { return nil }
        let markdown = TranscriptShareFormatter.markdown(document, locale: AppLanguageStore.shared.locale)
        return markdown.isEmpty ? nil : markdown
    }
}
