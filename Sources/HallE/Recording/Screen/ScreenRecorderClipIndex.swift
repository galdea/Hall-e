import Foundation

// Public API of this file — the one way clip metadata reaches a `session.json`
// that `RecordingService` is **not** holding in memory (ADR 0011 D5).
//
//   enum ScreenRecorderClipIndex
//       static func merged(_:into:) -> [ScreenClip]            pure
//       static func removing(_:from:) -> [ScreenClip]?         pure
//       static func update(sessionIn:_:) -> Bool               read-modify-write
//       static func record(_:inSessionIn:) -> Bool
//       static func remove(fileName:inSessionIn:) -> Bool
//
// Two rules the whole file exists to keep:
//
// 1. **Never clobber.** `RecordingService.finalize` writes the whole in-memory
//    `currentSession` over `session.json`, so anything that edits the file
//    behind its back loses. Everything here reads what is on disk *now*, changes
//    `screenClips` and nothing else, and writes it straight back — and
//    `RecordingService.recordScreenClip` stays the only writer while a capture
//    is running. This is the path for afterwards: the launch recovery pass, and
//    a clip that finished after the session was released.
// 2. **No suspension point between the read and the write.** `update` is
//    synchronous from `load` to `persist`, so nothing else can save a stale copy
//    of the same session in between.

enum ScreenRecorderClipIndex {
    /// Replaces the entry of the same file name, or appends, and keeps the list
    /// in clip-number order. Entries whose name is not one of ours are dropped:
    /// everything downstream already refuses them.
    static func merged(_ clip: ScreenClip, into clips: [ScreenClip]?) -> [ScreenClip] {
        var result = (clips ?? []).filter { ScreenClipStore.isClipFileName($0.fileName) }
        if let index = result.firstIndex(where: { $0.fileName == clip.fileName }) {
            result[index] = clip
        } else {
            result.append(clip)
        }
        return result.sorted {
            (ScreenClipStore.index(ofClipFileName: $0.fileName) ?? 0)
                < (ScreenClipStore.index(ofClipFileName: $1.fileName) ?? 0)
        }
    }

    /// `nil` rather than `[]` when nothing is left, so a session with no clips
    /// reads exactly like one written before the field existed.
    static func removing(_ fileName: String, from clips: [ScreenClip]?) -> [ScreenClip]? {
        guard let clips else { return nil }
        let remaining = clips.filter { $0.fileName != fileName }
        return remaining.isEmpty ? nil : remaining
    }

    /// Reads `<folder>/session.json`, applies `change`, and writes it back when
    /// `change` reports that something actually changed. `false` means nothing
    /// was written — the file was unreadable, or the change was a no-op.
    @discardableResult
    static func update(sessionIn folder: URL,
                       fileManager: FileManager = .default,
                       _ change: (inout RecordingSession) -> Bool) -> Bool {
        let file = folder.appendingPathComponent("session.json")
        guard let data = fileManager.contents(atPath: file.path),
              var session = try? JSONDecoder().decode(RecordingSession.self, from: data) else {
            return false
        }
        guard change(&session) else { return false }
        guard let encoded = try? JSONEncoder().encode(session) else { return false }
        do {
            try encoded.write(to: file, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            Log.rec.error("screen clip index write failed: \(error, privacy: .public)")
            return false
        }
    }

    @discardableResult
    static func record(_ clip: ScreenClip, inSessionIn folder: URL,
                       fileManager: FileManager = .default) -> Bool {
        guard ScreenClipStore.isClipFileName(clip.fileName) else { return false }
        return update(sessionIn: folder, fileManager: fileManager) { session in
            let updated = merged(clip, into: session.screenClips)
            guard updated != session.screenClips else { return false }
            session.screenClips = updated
            return true
        }
    }

    @discardableResult
    static func remove(fileName: String, inSessionIn folder: URL,
                       fileManager: FileManager = .default) -> Bool {
        update(sessionIn: folder, fileManager: fileManager) { session in
            let updated = removing(fileName, from: session.screenClips)
            guard updated != session.screenClips else { return false }
            session.screenClips = updated
            return true
        }
    }
}
