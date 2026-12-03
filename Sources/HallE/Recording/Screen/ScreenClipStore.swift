import Foundation

// Public API of this file.
//
//   struct ScreenClipTimeline                      the monotonic origin of a meeting
//       init(audioStartUptime:audioStartWallClock:)
//       static func startingNow(audioStartedAt:) -> ScreenClipTimeline
//       func offset(atUptime:) -> TimeInterval
//       func offset(atWallClock:) -> TimeInterval
//       static var currentUptime: TimeInterval
//       static func duration(fromUptime:toUptime:) -> TimeInterval
//
//   RecordingService.screenClipTimeline                 the live meeting's origin
//   RecordingService.recordScreenClip(_:)               the only writer while a
//                                                       capture is running
//
//   enum ScreenClipStore
//     naming
//       static func isClipFileName(_:) -> Bool
//       static func index(ofClipFileName:) -> Int?
//       static func quality(ofClipFileName:) -> ScreenClipQuality?
//       static func fileName(index:quality:) -> String
//       static func nextFileName(quality:existingFileNames:recorded:) -> String
//       static func nextFileName(quality:in:recorded:) -> String        (reads a folder)
//     reconstruction
//       static func clipFileNames(in folder: URL) -> [String]
//       static func rebuild(recorded:in:) -> [ScreenClip]
//       static func audit(recorded:in:) -> ScreenClipAudit
//       static func fileSize(of:) -> Int64?
//     deletion
//       static func deleteClip(named:from:in:) throws -> Bool           (mutates a session)
//
//   struct ScreenClipAudit                         clips + recoveredFromDisk /
//                                                  unfinalized / missingFiles
//   enum ScreenClipStoreError                      .unsafeFileName
//
// Everything is `static` and takes the folder it works in, so tests run under a
// temporary recordings root and nothing here reaches the real library. None of
// it writes `session.json`: the caller owns the session value and persists it,
// which matters during a live recording, where `RecordingService` holds the
// authoritative copy of the session and is the only writer.

/// The meeting's time origin. The offsets stored on a clip are measured against
/// `systemUptime`, not the wall clock: the wall clock can be stepped by NTP or
/// by the user mid-meeting, and a clip that then claims to start before the
/// audio did would send an AI to the wrong moment.
///
/// `systemUptime` is meaningless across launches, so this is created when the
/// audio starts and lives in memory only — no `session.json` field. A clip
/// recorded after the origin was lost falls back to the wall clock, or records
/// no offset at all, and the notice says "unknown" rather than guessing.
struct ScreenClipTimeline: Equatable, Sendable {
    /// `ProcessInfo.processInfo.systemUptime` at the moment the audio started.
    let audioStartUptime: TimeInterval
    /// The same moment on the wall clock, for the fallback path.
    let audioStartWallClock: Date

    init(audioStartUptime: TimeInterval, audioStartWallClock: Date) {
        self.audioStartUptime = audioStartUptime
        self.audioStartWallClock = audioStartWallClock
    }

    /// Captured at the moment the microphone actually began capturing — the
    /// same instant `RecordingSession.micStartedAt` records.
    static func startingNow(audioStartedAt: Date = Date()) -> ScreenClipTimeline {
        ScreenClipTimeline(audioStartUptime: currentUptime, audioStartWallClock: audioStartedAt)
    }

    static var currentUptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Seconds into the meeting, clamped at zero: a clip can never be reported
    /// as starting before the audio.
    func offset(atUptime uptime: TimeInterval) -> TimeInterval {
        max(0, uptime - audioStartUptime)
    }

    /// Wall-clock fallback, for a clip whose start was only ever stamped as a
    /// `Date`. Same clamp, and the same caveat: it is only as good as the clock.
    func offset(atWallClock date: Date) -> TimeInterval {
        max(0, date.timeIntervalSince(audioStartWallClock))
    }

    /// Length of a clip, measured on the monotonic clock.
    static func duration(fromUptime start: TimeInterval, toUptime end: TimeInterval) -> TimeInterval {
        max(0, end - start)
    }
}

/// What a session folder actually holds versus what its metadata claims.
struct ScreenClipAudit: Equatable, Sendable {
    /// The reconciled list, ordered by clip number. Only clips whose file is
    /// present on disk appear here.
    var clips: [ScreenClip] = []
    /// Clip files found on disk that the metadata did not know about — a lost
    /// or never-written `session.json`.
    var recoveredFromDisk: [String] = []
    /// Clips the metadata knows about — so they were published when capture
    /// began — whose duration was never written: the app crashed or was quit
    /// mid-clip (ADR 0011 D5). A clip merely found on disk without metadata is
    /// *not* listed here; it is in `recoveredFromDisk`, because nothing says
    /// whether it finished.
    var unfinalized: [String] = []
    /// Metadata entries whose file is gone. Dropped from `clips`, reported here.
    var missingFiles: [String] = []

    var needsAttention: Bool {
        !recoveredFromDisk.isEmpty || !unfinalized.isEmpty || !missingFiles.isEmpty
    }
}

enum ScreenClipStoreError: LocalizedError {
    /// A name that is not exactly `screen-NN-<quality>.mp4`. Refusing it is
    /// what keeps deletion inside the session folder.
    case unsafeFileName(String)

    var errorDescription: String? {
        switch self {
        case .unsafeFileName:
            PublicUICopy.text("That is not a screen recording of this meeting.",
                              "Ese archivo no es una grabación de pantalla de esta reunión.")
        }
    }
}

enum ScreenClipStore {
    /// `screen-01-light.mp4`. Two digits at least, so the clips sort naturally
    /// in Finder, and more once a meeting passes ninety-nine clips.
    static let fileNamePrefix = "screen-"
    static let fileExtension = "mp4"
    /// The longest run of digits a clip number may have. Nine digits is a
    /// billion clips in one meeting, so the cap costs nothing real — and it is
    /// what keeps a crafted or corrupted name like `screen-9223372036854775807-light.mp4`
    /// out of `nextFileName`, where `highest + 1` would trap on overflow.
    static let maximumIndexDigits = 9
    /// The largest number the bound above can express. Every name this type
    /// *generates* is clamped to it, so a generated name always round-trips
    /// through `isClipFileName` — a name we make but refuse would be invisible
    /// to `rebuild`, `audit`, the deletion guard and every notice, which is the
    /// same failure the bound exists to prevent. Reaching it means a billion
    /// clips in one meeting; it is a closed invariant, not a real limit.
    static let maximumIndex = 999_999_999

    // MARK: - Naming

    static func fileName(index: Int, quality: ScreenClipQuality) -> String {
        let number = String(format: "%02d", min(max(1, index), maximumIndex))
        return "\(fileNamePrefix)\(number)-\(quality.fileNameSuffix).\(fileExtension)"
    }

    /// Strict: anything with a path separator, a `..`, a different extension or
    /// an unknown quality suffix is not one of ours.
    static func isClipFileName(_ name: String) -> Bool {
        parse(name) != nil
    }

    static func index(ofClipFileName name: String) -> Int? { parse(name)?.index }

    static func quality(ofClipFileName name: String) -> ScreenClipQuality? { parse(name)?.quality }

    private static func parse(_ name: String) -> (index: Int, quality: ScreenClipQuality)? {
        guard !name.contains("/"), !name.contains(":"), name != ".", name != "..",
              name.hasPrefix(fileNamePrefix), name.hasSuffix(".\(fileExtension)") else { return nil }
        let body = name.dropFirst(fileNamePrefix.count).dropLast(fileExtension.count + 1)
        let parts = body.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let digits = parts[0]
        guard digits.count >= 2, digits.count <= maximumIndexDigits,
              digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
              let index = Int(digits), index > 0,
              let quality = ScreenClipQuality(rawValue: String(parts[1])) else { return nil }
        return (index, quality)
    }

    /// The next free name. Numbering runs across both qualities — the number is
    /// "the nth clip of this meeting", not "the nth light clip" — and is taken
    /// from the disk *and* the metadata, so a clip whose file was removed by
    /// hand never has its number reused by a second clip.
    static func nextFileName(quality: ScreenClipQuality,
                             existingFileNames: [String],
                             recorded: [ScreenClip]? = nil) -> String? {
        let used = existingFileNames + (recorded ?? []).map(\.fileName)
        let indices = Set(used.compactMap { index(ofClipFileName: $0) })
        let highest = indices.max() ?? 0
        if highest < maximumIndex { return fileName(index: highest + 1, quality: quality) }
        // A hand-made file can occupy the highest legal index after just one clip.
        // Search for a gap without allocating the entire range or reusing either quality's index.
        guard let free = (1...maximumIndex).first(where: { !indices.contains($0) }) else { return nil }
        return fileName(index: free, quality: quality)
    }

    static func nextFileName(quality: ScreenClipQuality,
                             in folder: URL,
                             recorded: [ScreenClip]? = nil,
                             fileManager: FileManager = .default) -> String? {
        nextFileName(quality: quality,
                     existingFileNames: clipFileNames(in: folder, fileManager: fileManager),
                     recorded: recorded)
    }

    // MARK: - Reconstruction

    /// Clip files in a session folder, ordered by clip number. A folder that
    /// does not exist yields nothing rather than raising.
    static func clipFileNames(in folder: URL, fileManager: FileManager = .default) -> [String] {
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter(isClipFileName).sorted { lhs, rhs in
            (index(ofClipFileName: lhs) ?? 0) < (index(ofClipFileName: rhs) ?? 0)
        }
    }

    /// The list an artifact should be rendered from: the recorded metadata
    /// where it exists, and a clip reconstructed from the file name plus its
    /// size on disk where it does not. This is what makes ADR 0011 D5's "clips
    /// must be reconstructible from the file names if session.json is lost"
    /// true in one place instead of in every exit.
    static func rebuild(recorded: [ScreenClip]?,
                        in folder: URL,
                        fileManager: FileManager = .default) -> [ScreenClip] {
        audit(recorded: recorded, in: folder, fileManager: fileManager).clips
    }

    /// `rebuild` plus what was wrong. The launch pass reports `unfinalized`,
    /// `recoveredFromDisk` and `missingFiles`; the artifact renderers use only
    /// `clips`.
    static func audit(recorded: [ScreenClip]?,
                      in folder: URL,
                      fileManager: FileManager = .default) -> ScreenClipAudit {
        var byName: [String: ScreenClip] = [:]
        for clip in recorded ?? [] where isClipFileName(clip.fileName) {
            byName[clip.fileName] = clip
        }
        var audit = ScreenClipAudit()
        let onDisk = clipFileNames(in: folder, fileManager: fileManager)
        for name in onDisk {
            guard let quality = quality(ofClipFileName: name) else { continue }
            let known = byName.removeValue(forKey: name)
            var clip = known ?? ScreenClip(fileName: name, quality: quality)
            if known == nil {
                // Nothing but the file: say so, so the launch pass can offer to
                // recover it rather than leaving a silent half-clip behind.
                audit.recoveredFromDisk.append(name)
            }
            clip.bytes = fileSize(of: folder.appendingPathComponent(name), fileManager: fileManager) ?? clip.bytes
            if known != nil && !clip.isFinalized { audit.unfinalized.append(name) }
            audit.clips.append(clip)
        }
        // Whatever the metadata still claims has no file behind it.
        audit.missingFiles = byName.keys
            .sorted { (index(ofClipFileName: $0) ?? 0) < (index(ofClipFileName: $1) ?? 0) }
        return audit
    }

    static func fileSize(of url: URL, fileManager: FileManager = .default) -> Int64? {
        guard let value = try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber else { return nil }
        return value.int64Value
    }

    // MARK: - Deletion

    /// Deletes one clip and takes it out of the session's metadata (ADR 0011
    /// D7). Guarded three ways: the name must be exactly one of ours, it is
    /// appended to the session's own folder, and the result must still resolve
    /// inside that folder — so no caller can walk out of it with a crafted
    /// name. The caller persists the session afterwards.
    ///
    /// Returns `false` when there was nothing of that name to delete; the
    /// metadata is still cleaned up, which is what "clears the index" means.
    @discardableResult
    static func deleteClip(named fileName: String,
                           from session: inout RecordingSession,
                           in recordingsRoot: URL,
                           fileManager: FileManager = .default) throws -> Bool {
        guard isClipFileName(fileName) else { throw ScreenClipStoreError.unsafeFileName(fileName) }
        let folder = session.folderURL(in: recordingsRoot).standardizedFileURL
        let target = folder.appendingPathComponent(fileName).standardizedFileURL
        guard target.deletingLastPathComponent() == folder else {
            throw ScreenClipStoreError.unsafeFileName(fileName)
        }
        var removed = false
        if fileManager.fileExists(atPath: target.path) {
            try fileManager.removeItem(at: target)
            removed = true
        }
        if let clips = session.screenClips {
            let remaining = clips.filter { $0.fileName != fileName }
            // `nil` rather than `[]`: a session with no clips reads exactly
            // like one written before this field existed.
            session.screenClips = remaining.isEmpty ? nil : remaining
        }
        return removed
    }
}
