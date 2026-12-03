import Foundation

/// Locate the finalized transcript of a recording whose account ownership the caller verified.
struct MacArchiveSource {
    let url: URL
    let transcript: Transcript
    let recovered: Bool

    static func load(for session: RecordingSession, in root: URL) -> Self? {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let folder = session.folderURL(in: base).standardizedFileURL
        guard folder.path.hasPrefix(base.path + "/") else { return nil }
        // HistoricalBackfill preserves the previous completed transcript here before replacement.
        // Drafts and provider responses in the same folder are never archive sources.
        for (relative, recovered) in [("transcript.json", false), ("pre-deepgram/transcript.json", true)] {
            let file = folder.appendingPathComponent(relative).standardizedFileURL
            guard file.resolvingSymlinksInPath().standardizedFileURL.path == file.path,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let bytes = try? Data(contentsOf: file, options: .mappedIfSafe),
                  let transcript = try? JSONDecoder().decode(Transcript.self, from: bytes),
                  transcript.sessionID == session.id, transcript.status == .completed,
                  transcript.segments.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            else { continue }
            return Self(url: file, transcript: transcript, recovered: recovered)
        }
        return nil
    }
}
