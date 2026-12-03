import Foundation

// Public API of this file — the wiring side of ADR 0011 D6. `ScreenRecordingNotice`
// (slice CORE) decides *what the notice says*; this decides *where it lands*, so
// no exit renders its own text and every exit reads the same clip list.
//
//   enum ScreenRecordingArtifacts
//     the one clip source
//       static func clips(for:) / clips(for:in:) -> [ScreenClip]
//     text exits (Copy transcript, Export transcript, Export meeting .md)
//       static func withNotice(_ text: String, clips:) -> String
//     the session folder
//       static let sidecarFileName: String
//       static func refreshSidecar(clips:in:)
//       static func refreshFolderArtifacts(session:in:)
//     context builders
//       static func containsNotice(_:) -> Bool
//       static func noticeFirst(in:) -> String
//
// Every clip list comes from `ScreenClipStore.rebuild`, never from
// `session.screenClips` directly: a session value held by a pipeline can be
// stale, and D5 requires the clips to be reconstructible from the file names
// alone when `session.json` is lost.
//
// The notice is **advisory**, and should be described that way wherever it is
// documented. It asks an AI to check with the user before analyzing the video;
// no artifact can compel one to, and nothing here pretends otherwise.
//
// Nothing here ever renders a path. The notice names bare files and says they
// are "in the same folder as this file", which is literally true for the folder
// sidecar and `transcript.json`; for an artifact that travels — a note, an
// export, a context pack — it reads as the folder the recording lives in, and
// the bare names are what make a later refile harmless.

enum ScreenRecordingArtifacts {
    /// Beside the clips themselves, so a folder handed to an AI carries the
    /// notice with it.
    static var sidecarFileName: String { ScreenRecordingNotice.sidecarFileName }

    // MARK: - The one clip source

    static func clips(for session: RecordingSession) -> [ScreenClip] {
        clips(for: session, in: AppPaths.recordingsDir)
    }

    /// Reconciled against the files actually in the folder. A meeting with no
    /// video yields `[]`, and every renderer then leaves its artifact exactly
    /// as it was before this feature existed.
    static func clips(for session: RecordingSession, in recordingsRoot: URL) -> [ScreenClip] {
        ScreenClipStore.rebuild(recorded: session.screenClips,
                                in: session.folderURL(in: recordingsRoot))
    }

    // MARK: - Text exits

    /// The notice above a plain-text or Markdown body. Returns `text`
    /// unchanged when there is no video, so Copy and Export stay byte-identical
    /// to today for a meeting without clips.
    static func withNotice(_ text: String, clips: [ScreenClip]) -> String {
        guard let notice = ScreenRecordingNotice.block(for: clips) else { return text }
        guard !text.isEmpty else { return notice }
        return notice + "\n\n" + text
    }

    /// Whether Copy and Export have anything to hand over. It is deliberately
    /// *not* "is the transcript empty": a meeting whose transcription completed
    /// with no segments but which has video still has a notice to share, and
    /// that notice is the whole point of ADR 0011 D6. A view that gated on the
    /// raw transcript would disable the only button that could surface it.
    static func canShare(transcript: String, clips: [ScreenClip]) -> Bool {
        !withNotice(transcript, clips: clips).isEmpty
    }

    // MARK: - The session folder

    /// Writes, rewrites or removes `screen-recordings.md`. It holds nothing but
    /// the notice, so it survives `RecordingLibrary.fileByContent` renaming the
    /// folder around it.
    static func refreshSidecar(clips: [ScreenClip], in folder: URL,
                               fileManager: FileManager = .default) {
        let file = folder.appendingPathComponent(sidecarFileName)
        guard let notice = ScreenRecordingNotice.block(for: clips) else {
            // The last clip is gone: so is the file that announced it.
            try? fileManager.removeItem(at: file)
            return
        }
        guard fileManager.fileExists(atPath: folder.path) else { return }
        do {
            try Data((notice + "\n").utf8).write(to: file, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            Log.rec.error("screen recording sidecar write failed: \(error, privacy: .public)")
        }
    }

    /// Re-renders every artifact that lives in the session folder: the sidecar,
    /// and `transcript.json`'s notice key. Called whenever the clip set changes
    /// — a clip recorded, a clip deleted — and after a refile.
    static func refreshFolderArtifacts(session: RecordingSession,
                                       in recordingsRoot: URL = AppPaths.recordingsDir) {
        let folder = session.folderURL(in: recordingsRoot)
        let clips = clips(for: session, in: recordingsRoot)
        refreshSidecar(clips: clips, in: folder)
        // `TranscriptStore.save` renders the notice from the session itself, so
        // a plain reload-and-save is the whole re-render.
        if let transcript = TranscriptStore.load(session, in: recordingsRoot) {
            TranscriptStore.save(transcript, to: session, in: recordingsRoot)
        }
    }

    // MARK: - Context builders

    static func containsNotice(_ markdown: String) -> Bool {
        blockRange(in: markdown) != nil
    }

    /// Moves the notice's marker block to the top of a note body, so a builder
    /// that truncates the body at a character limit cannot cut it off. Without
    /// this the block sits under whatever the user wrote above the transcript,
    /// which is unbounded. A body with no block is returned unchanged.
    static func noticeFirst(in markdown: String) -> String {
        guard let range = blockRange(in: markdown) else { return markdown }
        let block = String(markdown[range])
        var remainder = markdown
        remainder.removeSubrange(range)
        return block + "\n\n" + remainder
    }

    /// Whether a vault note belongs to a meeting that has video. Two signals,
    /// because either one alone can be missing: the block itself, and the
    /// front-matter count, which survives the case in ADR 0011 *Migration*
    /// where the block was appended below the transcript and then truncated.
    static func documentHasScreenRecordings(_ document: VaultDocument) -> Bool {
        if containsNotice(document.body) { return true }
        guard let raw = FrontmatterCodec.readValue(document.body,
                                                   key: ScreenRecordingNotice.frontMatterCountKey),
              let count = Int(raw) else { return false }
        return count > 0
    }

    /// The project-level line of ADR 0011 §7, for the documents a context pack
    /// is about to render. `nil` when none of them has video.
    static func projectLine(documents: [VaultDocument]) -> String? {
        ScreenRecordingNotice.projectLine(
            meetingTitles: documents.filter(documentHasScreenRecordings).map(\.title))
    }

    /// The marker block, and only when it actually says something. Every note
    /// created from the template carries an *empty* marker pair, and hoisting
    /// that to the top of every no-video meeting's body would be exactly the
    /// noise ADR 0011 D6 rules out.
    private static func blockRange(in markdown: String) -> Range<String.Index>? {
        guard let start = markdown.range(of: ScreenRecordingNotice.startMarker),
              let end = markdown.range(of: ScreenRecordingNotice.endMarker,
                                       range: start.upperBound..<markdown.endIndex) else { return nil }
        let interior = markdown[start.upperBound..<end.lowerBound]
        guard !interior.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return start.lowerBound..<end.upperBound
    }
}
