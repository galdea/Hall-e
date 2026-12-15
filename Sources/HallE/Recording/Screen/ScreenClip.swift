import Foundation

// Public API of this file — the value types every other screen-recording
// slice codes against. Nothing here touches AVFoundation, ScreenCaptureKit,
// SwiftUI or the disk; it is all pure values.
//
//   enum ScreenClipQuality: String, Codable        .light / .highDefinition ("hd")
//       static var `default`: ScreenClipQuality    always `.light` (ADR 0011 D4)
//       var fileNameSuffix: String                 "light" / "hd"
//       var settings: ScreenClipSettings           the numbers the engine encodes with
//       var englishName / spanishName: String
//       var displayName: String                    the app's current language
//   struct ScreenClipSettings                      longEdgePixels, framesPerSecond,
//                                                  bitsPerSecond, keyframe/fragment
//                                                  intervals, h264ProfileName,
//                                                  estimatedMegabytesPerMinute
//   enum ScreenSurfaceKind: String, Codable        .window / .display
//   struct ScreenClip: Codable, Equatable          one recorded clip's metadata
//       var fileName: String                       bare name, never a path
//       var startOffsetSeconds: TimeInterval?      from the audio start; nil = unknown
//       var durationSeconds: TimeInterval?         nil = the clip never finalized
//       var quality: ScreenClipQuality
//       var bytes: Int64?
//       var surfaceKind: ScreenSurfaceKind?
//       var owningAppName: String?                 never rendered into an artifact
//       var isFinalized: Bool
//
// Deliberately absent, here and everywhere else: window titles and URLs
// (ADR 0011 D5 — both are a prompt-injection and data-leak channel).

/// The two capture qualities. `rawValue` is also the file-name suffix, so a
/// clip's quality survives the loss of `session.json`.
enum ScreenClipQuality: String, Codable, CaseIterable, Sendable {
    case light
    case highDefinition = "hd"

    /// ADR 0011 D4: Light is preselected every time and never remembered. There
    /// is deliberately no preference key behind this.
    static var `default`: ScreenClipQuality { .light }

    var fileNameSuffix: String { rawValue }

    var englishName: String {
        switch self {
        case .light: "light"
        case .highDefinition: "high definition"
        }
    }

    var spanishName: String {
        switch self {
        case .light: "ligera"
        case .highDefinition: "alta definición"
        }
    }

    /// The label shown in the app, in the language the app is running in.
    var displayName: String { PublicUICopy.text(englishName, spanishName) }

    /// The encoder numbers. Light is the default ultra-light preset for AI/visual
    /// analysis: HEVC at 2 fps, 1600 px long edge, 350 kbps, 10 s keyframe and
    /// fragment intervals (~2.6 MB/min, ~55–95 MB/h in practice on screen content
    /// while preserving crisp UI/text readability).
    var settings: ScreenClipSettings {
        switch self {
        case .light:
            ScreenClipSettings(
                codec: .hevc,
                longEdgePixels: 1600,
                framesPerSecond: 2,
                bitsPerSecond: 350_000,
                maxKeyframeIntervalSeconds: 10,
                movieFragmentIntervalSeconds: 10,
                h264ProfileName: nil
            )
        case .highDefinition:
            ScreenClipSettings(
                codec: .h264,
                longEdgePixels: 2560,
                framesPerSecond: 30,
                bitsPerSecond: 8_000_000,
                maxKeyframeIntervalSeconds: 2,
                movieFragmentIntervalSeconds: 5,
                h264ProfileName: "High"
            )
        }
    }
}

/// Pure codec identifier so `ScreenClip` stays free of AVFoundation imports.
enum ScreenClipCodec: String, Equatable, Sendable {
    case hevc
    case h264
}

/// What the encoder is asked for. A plain value type: the capture slice turns
/// it into AVAssetWriter settings, and nothing here imports AVFoundation.
struct ScreenClipSettings: Equatable, Sendable {
    var codec: ScreenClipCodec = .hevc
    /// The capture surface is requested at its size in points; the long edge is
    /// capped at this many pixels.
    var longEdgePixels: Int
    var framesPerSecond: Int
    var bitsPerSecond: Int
    /// Keyframe at least this often, so an AI can seek into the middle cheaply.
    var maxKeyframeIntervalSeconds: Double = 10
    /// Written periodically so a clip interrupted by a crash is still readable.
    var movieFragmentIntervalSeconds: Double = 10
    /// Only applicable when `codec == .h264`; `nil` for HEVC.
    var h264ProfileName: String? = nil

    /// Derived from the bitrate rather than written down, so the two can never
    /// drift apart. Light ≈ 2.6 MB/min, high definition ≈ 60 MB/min.
    var estimatedMegabytesPerMinute: Double {
        Double(bitsPerSecond) / 8 * 60 / 1_000_000
    }
}

/// What was shared. An enum rather than free text, because it is rendered into
/// artifacts an AI reads.
enum ScreenSurfaceKind: String, Codable, Sendable {
    case window
    case display

    var englishName: String {
        switch self {
        case .window: "window"
        case .display: "display"
        }
    }

    var spanishName: String {
        switch self {
        case .window: "ventana"
        case .display: "pantalla"
        }
    }
}

/// One screen clip recorded during a meeting. Everything except the file name
/// and the quality is optional, because a clip rebuilt from the files alone —
/// after a lost `session.json` — knows only those two plus its size on disk.
struct ScreenClip: Codable, Equatable, Identifiable, Sendable {
    /// Bare name inside the session folder, e.g. `screen-01-light.mp4`. Never a
    /// path: `ScreenClipStore.isClipFileName` is what guards that.
    var fileName: String
    /// Seconds from the start of the meeting's audio, measured on a monotonic
    /// clock (`ScreenClipTimeline`). `nil` when it could not be established.
    var startOffsetSeconds: TimeInterval?
    /// `nil` means the clip never finalized — the app crashed or was quit mid
    /// clip. `ScreenClipStore.audit` reports those.
    var durationSeconds: TimeInterval?
    var quality: ScreenClipQuality
    var bytes: Int64?
    var surfaceKind: ScreenSurfaceKind?
    /// Kept for the owner's own reference only. Deliberately never rendered
    /// into a transcript, note or sidecar: it is OS-supplied free text.
    var owningAppName: String?

    var id: String { fileName }

    /// The clip was written through to the end. An unfinalized clip may still
    /// be playable — the fragment interval sees to that — but its duration is
    /// unknown and it needs recovering or reporting at launch (ADR 0011 D5).
    var isFinalized: Bool { durationSeconds != nil }

    init(fileName: String,
         quality: ScreenClipQuality,
         startOffsetSeconds: TimeInterval? = nil,
         durationSeconds: TimeInterval? = nil,
         bytes: Int64? = nil,
         surfaceKind: ScreenSurfaceKind? = nil,
         owningAppName: String? = nil) {
        self.fileName = fileName
        self.quality = quality
        self.startOffsetSeconds = startOffsetSeconds
        self.durationSeconds = durationSeconds
        self.bytes = bytes
        self.surfaceKind = surfaceKind
        self.owningAppName = owningAppName
    }

    /// Lenient about every field. A clip written by a later build, or damaged,
    /// must not take the whole `session.json` down with it — losing a meeting's
    /// transcript status over a stray video entry would be a far worse failure
    /// than losing the entry. The leniency lives here rather than in
    /// `RecordingSession` so that session's own fields stay strict.
    ///
    /// A clip that decodes to an empty `fileName` names nothing: it fails
    /// `ScreenClipStore.isClipFileName`, so every consumer — the renderers,
    /// the audit and the deletion guard — already drops it.
    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            // The entry is not a JSON object at all — a stray string, number or
            // array where a clip was expected. `RecordingSession`'s own
            // conformance is synthesized, so it decodes `screenClips` with a
            // plain `decodeIfPresent([ScreenClip].self, …)` that does not catch
            // a per-element failure: one malformed element thrown from here
            // would take the whole `session.json` down, and `RecordingStore`
            // drops a session it cannot decode. A clip that names nothing is
            // already handled everywhere — it fails `isClipFileName`, so the
            // renderers, the audit and the deletion guard all skip it.
            fileName = ""
            startOffsetSeconds = nil
            durationSeconds = nil
            quality = .light
            bytes = nil
            surfaceKind = nil
            owningAppName = nil
            return
        }
        fileName = ((try? container.decodeIfPresent(String.self, forKey: .fileName)) ?? nil) ?? ""
        startOffsetSeconds = try? container.decodeIfPresent(TimeInterval.self, forKey: .startOffsetSeconds)
        durationSeconds = try? container.decodeIfPresent(TimeInterval.self, forKey: .durationSeconds)
        bytes = try? container.decodeIfPresent(Int64.self, forKey: .bytes)
        surfaceKind = (try? container.decodeIfPresent(ScreenSurfaceKind.self, forKey: .surfaceKind)) ?? nil
        owningAppName = try? container.decodeIfPresent(String.self, forKey: .owningAppName)
        let declared = (try? container.decodeIfPresent(ScreenClipQuality.self, forKey: .quality)) ?? nil
        quality = declared ?? ScreenClipStore.quality(ofClipFileName: fileName) ?? .light
    }
}
