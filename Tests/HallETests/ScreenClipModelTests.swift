import Testing
import Foundation
@testable import HallE

/// ADR 0011 D4 and D5, slice CORE. The model and the store are pure, so every
/// test here runs under a temporary recordings root and nothing reads or
/// writes the real library.
@Suite("Screen clips · model and store")
struct ScreenClipModelTests {
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    // MARK: - Quality presets

    /// Ultra-light HEVC default preset (~2.6 MB/min) and HD preset (60 MB/min):
    /// the MB/min figure stays derived from the bitrate rather than duplicated.
    @Test func qualityPresetsCarryTheirNumbers() {
        let light = ScreenClipQuality.light.settings
        #expect(light.codec == .hevc)
        #expect(light.longEdgePixels == 1600)
        #expect(light.framesPerSecond == 2)
        #expect(light.bitsPerSecond == 350_000)
        #expect(light.h264ProfileName == nil)
        #expect(light.maxKeyframeIntervalSeconds == 10)
        #expect(light.movieFragmentIntervalSeconds == 10)
        #expect(abs(light.estimatedMegabytesPerMinute - 2.625) < 0.01)

        let hd = ScreenClipQuality.highDefinition.settings
        #expect(hd.codec == .h264)
        #expect(hd.longEdgePixels == 2560)
        #expect(hd.framesPerSecond == 30)
        #expect(hd.bitsPerSecond == 8_000_000)
        #expect(hd.h264ProfileName == "High")
        #expect(abs(hd.estimatedMegabytesPerMinute - 60) < 0.01)
    }

    /// D4: Light is the default every time. Nothing in the model reads a
    /// preference, so there is nothing that could remember High.
    @Test func lightIsAlwaysTheDefault() {
        #expect(ScreenClipQuality.default == .light)
        #expect(ScreenClipQuality.light.fileNameSuffix == "light")
        #expect(ScreenClipQuality.highDefinition.fileNameSuffix == "hd")
    }

    // MARK: - Codable

    @Test func clipRoundTripsThroughJSON() throws {
        let clip = ScreenClip(fileName: "screen-02-hd.mp4", quality: .highDefinition,
                              startOffsetSeconds: 754, durationSeconds: 95,
                              bytes: 7_200_000, surfaceKind: .window, owningAppName: "Safari")
        let data = try JSONEncoder().encode(clip)
        #expect(try JSONDecoder().decode(ScreenClip.self, from: data) == clip)
    }

    /// A clip written by a later build — or damaged — must not take the whole
    /// session down with it. The quality falls back to the file name, which is
    /// the one place it is also recorded.
    @Test func clipDecodesLenientlyAndRecoversQualityFromItsName() throws {
        let json = Data(#"{"fileName":"screen-03-hd.mp4","quality":"ultra","surfaceKind":"portal"}"#.utf8)
        let clip = try JSONDecoder().decode(ScreenClip.self, from: json)
        #expect(clip.quality == .highDefinition)
        #expect(clip.surfaceKind == nil)
        #expect(clip.startOffsetSeconds == nil)
        #expect(!clip.isFinalized)
    }

    /// The backward-compatible half of D5: a `session.json` written before the
    /// field existed still decodes, and reads as "no video" rather than
    /// failing or inventing an empty list.
    @Test func olderSessionJSONWithoutScreenClipsStillDecodes() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.session()
        session.screenClips = nil
        try session.persist(in: box.url)

        let raw = try box.sessionJSON(session)
        let object = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        #expect(object["screenClips"] == nil)

        let decoded = try JSONDecoder().decode(RecordingSession.self, from: raw)
        #expect(decoded.screenClips == nil)
    }

    /// A damaged clip entry must cost the meeting its video entry, never its
    /// transcript status. It decodes to a name that names nothing, and every
    /// consumer already drops those.
    @Test func aDamagedClipEntryDoesNotTakeTheSessionDownWithIt() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.session()
        session.transcriptStatus = .completed
        try session.persist(in: box.url)
        var object = try #require(try JSONSerialization.jsonObject(
            with: try box.sessionJSON(session)) as? [String: Any])
        object["screenClips"] = [["durationSeconds": 10], ["fileName": "screen-01-light.mp4"]]
        let raw = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(RecordingSession.self, from: raw)
        #expect(decoded.transcriptStatus == .completed)
        #expect(decoded.screenClips?.count == 2)
        #expect(decoded.screenClips?.first?.fileName == "")
        #expect(!ScreenClipStore.isClipFileName(""))
        #expect(ScreenRecordingNotice.count(for: decoded.screenClips ?? []) == 1)
    }

    @Test func sessionRoundTripsWithScreenClips() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.session()
        session.screenClips = [ScreenClip(fileName: "screen-01-light.mp4", quality: .light,
                                          startOffsetSeconds: 30, durationSeconds: 60,
                                          bytes: 11_000_000, surfaceKind: .window)]
        try session.persist(in: box.url)
        let decoded = try JSONDecoder().decode(RecordingSession.self, from: box.sessionJSON(session))
        #expect(decoded.screenClips == session.screenClips)
    }

    /// D5 forbids window titles and URLs anywhere. The model has no field for
    /// either, and this pins that: the encoded keys are exactly the seven D5
    /// names.
    @Test func clipStoresNoWindowTitleOrURL() throws {
        let clip = ScreenClip(fileName: "screen-01-light.mp4", quality: .light,
                              startOffsetSeconds: 1, durationSeconds: 2, bytes: 3,
                              surfaceKind: .display, owningAppName: "Chrome")
        let object = try #require(try JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(clip)) as? [String: Any])
        #expect(Set(object.keys) == ["fileName", "startOffsetSeconds", "durationSeconds",
                                     "quality", "bytes", "surfaceKind", "owningAppName"])
    }

    // MARK: - Naming

    @Test func namesAreZeroPaddedAndCarryTheQuality() {
        #expect(ScreenClipStore.fileName(index: 1, quality: .light) == "screen-01-light.mp4")
        #expect(ScreenClipStore.fileName(index: 12, quality: .highDefinition) == "screen-12-hd.mp4")
        #expect(ScreenClipStore.fileName(index: 103, quality: .light) == "screen-103-light.mp4")
        #expect(ScreenClipStore.index(ofClipFileName: "screen-07-hd.mp4") == 7)
        #expect(ScreenClipStore.quality(ofClipFileName: "screen-07-hd.mp4") == .highDefinition)
    }

    /// The guard that keeps deletion and rendering inside the session folder.
    @Test func onlyOurOwnNamesAreAccepted() {
        for bad in ["../screen-01-light.mp4", "/tmp/screen-01-light.mp4", "screen-1-light.mp4",
                    "screen-01-ultra.mp4", "screen-01-light.mov", "mic.m4a", "screen--light.mp4",
                    "screen-01-light.mp4.mp4", "screen-0a-light.mp4", "", "screen-01-light-extra.mp4"] {
            #expect(!ScreenClipStore.isClipFileName(bad), "accepted \(bad)")
        }
        #expect(ScreenClipStore.isClipFileName("screen-01-light.mp4"))
        #expect(ScreenClipStore.isClipFileName("screen-99-hd.mp4"))
    }

    /// Numbering runs across both qualities and across both sources of truth,
    /// so a clip whose file was deleted by hand never has its number reused.
    @Test func nextNameContinuesAcrossQualitiesAndSources() {
        #expect(ScreenClipStore.nextFileName(quality: .light, existingFileNames: [])
                == "screen-01-light.mp4")
        #expect(ScreenClipStore.nextFileName(quality: .highDefinition,
                                             existingFileNames: ["screen-01-light.mp4", "mic.m4a"])
                == "screen-02-hd.mp4")
        #expect(ScreenClipStore.nextFileName(quality: .light,
                                             existingFileNames: ["screen-09-light.mp4"],
                                             recorded: [ScreenClip(fileName: "screen-10-hd.mp4",
                                                                   quality: .highDefinition)])
                == "screen-11-light.mp4")
    }

    // MARK: - Rebuilding from the files

    /// D5: the clips must be reconstructible from the file names alone. Here
    /// the metadata is gone entirely.
    @Test func clipsRebuildFromFileNamesAndSizesWhenMetadataIsLost() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let folder = try box.folder(for: box.session())
        try box.writeClip("screen-02-hd.mp4", bytes: 2_000, in: folder)
        try box.writeClip("screen-01-light.mp4", bytes: 1_000, in: folder)
        try box.writeClip("notes.txt", bytes: 5, in: folder)

        let clips = ScreenClipStore.rebuild(recorded: nil, in: folder)
        #expect(clips.map(\.fileName) == ["screen-01-light.mp4", "screen-02-hd.mp4"])
        #expect(clips.map(\.quality) == [.light, .highDefinition])
        #expect(clips.map(\.bytes) == [1_000, 2_000])
        #expect(clips.allSatisfy { $0.startOffsetSeconds == nil })
    }

    /// Recorded metadata wins where it exists; the size is always re-read, so
    /// a clip the writer never got to update still reports its real size.
    @Test func rebuildPrefersRecordedMetadataAndRefreshesTheSize() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let folder = try box.folder(for: box.session())
        try box.writeClip("screen-01-light.mp4", bytes: 4_000, in: folder)
        let recorded = [ScreenClip(fileName: "screen-01-light.mp4", quality: .light,
                                   startOffsetSeconds: 42, durationSeconds: 60, bytes: 1)]

        let clip = try #require(ScreenClipStore.rebuild(recorded: recorded, in: folder).first)
        #expect(clip.startOffsetSeconds == 42)
        #expect(clip.durationSeconds == 60)
        #expect(clip.bytes == 4_000)
    }

    /// The three things an audit has to be able to say at launch (D5). They
    /// are deliberately distinct: a clip the metadata knows about but never
    /// gave a duration really was interrupted, whereas one merely found on
    /// disk says nothing about whether it finished.
    @Test func auditReportsUnfinalizedRecoveredAndMissingClipsSeparately() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let folder = try box.folder(for: box.session())
        try box.writeClip("screen-01-light.mp4", bytes: 1_000, in: folder)
        try box.writeClip("screen-02-light.mp4", bytes: 2_000, in: folder)
        try box.writeClip("screen-04-hd.mp4", bytes: 4_000, in: folder)
        let recorded = [
            ScreenClip(fileName: "screen-01-light.mp4", quality: .light,
                       startOffsetSeconds: 0, durationSeconds: 10),
            ScreenClip(fileName: "screen-03-hd.mp4", quality: .highDefinition,
                       startOffsetSeconds: 90, durationSeconds: 10),
            // Published when capture began, then the app was quit mid-clip.
            ScreenClip(fileName: "screen-04-hd.mp4", quality: .highDefinition,
                       startOffsetSeconds: 120),
        ]

        let audit = ScreenClipStore.audit(recorded: recorded, in: folder)
        #expect(audit.clips.map(\.fileName)
                == ["screen-01-light.mp4", "screen-02-light.mp4", "screen-04-hd.mp4"])
        #expect(audit.recoveredFromDisk == ["screen-02-light.mp4"])
        #expect(audit.unfinalized == ["screen-04-hd.mp4"])
        #expect(audit.missingFiles == ["screen-03-hd.mp4"])
        #expect(audit.needsAttention)
    }

    @Test func anEmptyFolderNeedsNoAttention() throws {
        let box = try Library()
        defer { box.cleanUp() }
        let folder = try box.folder(for: box.session())
        let audit = ScreenClipStore.audit(recorded: nil, in: folder)
        #expect(audit.clips.isEmpty)
        #expect(!audit.needsAttention)
    }

    // MARK: - Offsets

    /// The offset is measured on `systemUptime`, so a wall clock stepped
    /// mid-meeting cannot make a clip claim to start before the audio did.
    @Test func offsetsAreMeasuredOnTheMonotonicClock() {
        let timeline = ScreenClipTimeline(audioStartUptime: 1_000, audioStartWallClock: start)
        #expect(timeline.offset(atUptime: 1_030) == 30)
        #expect(timeline.offset(atUptime: 1_000) == 0)
        // A clock that went backwards clamps rather than going negative.
        #expect(timeline.offset(atUptime: 900) == 0)
        #expect(ScreenClipTimeline.duration(fromUptime: 1_030, toUptime: 1_125) == 95)
        #expect(ScreenClipTimeline.duration(fromUptime: 1_125, toUptime: 1_030) == 0)
    }

    @Test func wallClockOffsetIsTheFallback() {
        let timeline = ScreenClipTimeline(audioStartUptime: 1_000, audioStartWallClock: start)
        #expect(timeline.offset(atWallClock: start.addingTimeInterval(120)) == 120)
        #expect(timeline.offset(atWallClock: start.addingTimeInterval(-5)) == 0)
    }

    // MARK: - Deleting one clip

    @Test func deletingOneClipRemovesTheFileAndItsMetadata() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.session()
        let folder = try box.folder(for: session)
        try box.writeClip("screen-01-light.mp4", bytes: 1_000, in: folder)
        try box.writeClip("screen-02-hd.mp4", bytes: 2_000, in: folder)
        session.screenClips = [ScreenClip(fileName: "screen-01-light.mp4", quality: .light),
                               ScreenClip(fileName: "screen-02-hd.mp4", quality: .highDefinition)]

        let removed = try ScreenClipStore.deleteClip(named: "screen-01-light.mp4",
                                                     from: &session, in: box.url)
        #expect(removed)
        #expect(session.screenClips?.map(\.fileName) == ["screen-02-hd.mp4"])
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("screen-01-light.mp4").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("screen-02-hd.mp4").path))
    }

    /// Deleting the last clip clears the index back to `nil`, so the session
    /// reads exactly like one that never had a video.
    @Test func deletingTheLastClipClearsTheIndex() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.session()
        let folder = try box.folder(for: session)
        try box.writeClip("screen-01-light.mp4", bytes: 1_000, in: folder)
        session.screenClips = [ScreenClip(fileName: "screen-01-light.mp4", quality: .light)]

        try ScreenClipStore.deleteClip(named: "screen-01-light.mp4", from: &session, in: box.url)
        #expect(session.screenClips == nil)
    }

    /// The guard: a crafted name never reaches outside the session folder, and
    /// the mic track cannot be deleted through this door.
    @Test func deletionRefusesAnythingThatIsNotOurOwnClip() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.session()
        let folder = try box.folder(for: session)
        let outside = box.url.appendingPathComponent("secret.mp4")
        try Data("x".utf8).write(to: outside)
        try box.writeClip("mic.m4a", bytes: 10, in: folder)

        for bad in ["../secret.mp4", "/etc/hosts", "mic.m4a", "screen-01-light.mp4/../../secret.mp4"] {
            #expect(throws: ScreenClipStoreError.self) {
                try ScreenClipStore.deleteClip(named: bad, from: &session, in: box.url)
            }
        }
        #expect(FileManager.default.fileExists(atPath: outside.path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("mic.m4a").path))
    }

    /// A clip whose file was already removed by hand still gets cleaned out of
    /// the metadata, rather than leaving an entry that renders a notice for a
    /// video that is not there.
    @Test func deletingAnAlreadyMissingClipStillClearsItsEntry() throws {
        let box = try Library()
        defer { box.cleanUp() }
        var session = box.session()
        _ = try box.folder(for: session)
        session.screenClips = [ScreenClip(fileName: "screen-01-light.mp4", quality: .light)]

        let removed = try ScreenClipStore.deleteClip(named: "screen-01-light.mp4",
                                                     from: &session, in: box.url)
        #expect(removed == false)
        #expect(session.screenClips == nil)
    }
}

/// A recordings root of its own, so these tests never touch the real library.
private struct Library {
    let url: URL
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("halle-screen-core-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: url) }

    func session() -> RecordingSession {
        var session = RecordingSession(event: event(), notePath: nil, sourceKind: .manual, startedAt: start)
        session.folderPath = "Unclassified/screen-core"
        session.micStartedAt = start
        session.endedAt = start.addingTimeInterval(1_800)
        session.state = .completed
        return session
    }

    @discardableResult
    func folder(for session: RecordingSession) throws -> URL {
        let folder = session.folderURL(in: url)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func writeClip(_ name: String, bytes: Int, in folder: URL) throws {
        try Data(repeating: 0, count: bytes).write(to: folder.appendingPathComponent(name))
    }

    func sessionJSON(_ session: RecordingSession) throws -> Data {
        try Data(contentsOf: session.folderURL(in: url).appendingPathComponent("session.json"))
    }

    private func event() -> UnifiedEvent {
        UnifiedEvent(dedupKey: "local:screen-core", title: "Revisión del sitio", startTs: start,
                     endTs: start.addingTimeInterval(3600), isAllDay: false, status: "confirmed",
                     effectiveResponse: nil, meetingURL: nil, location: nil, descriptionText: nil,
                     htmlLink: nil, organizerEmail: nil, attendeesJSON: nil, iCalUID: nil,
                     winnerAccountEmail: "owner@example.com", projectId: nil,
                     projectConfidence: nil, sourcesJSON: "[]")
    }
}
