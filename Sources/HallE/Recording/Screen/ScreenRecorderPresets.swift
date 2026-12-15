import Foundation
import CoreGraphics
import AVFoundation

// Public API of this file — the arithmetic that turns a chosen surface and a
// `ScreenClipQuality` into the two things the encoder needs: an output size in
// pixels and an `AVAssetWriter` output-settings dictionary. Pure: no picker, no
// stream, no disk, so every row of ADR 0011 D4's size table is a unit test.
//
//   struct ScreenRecorderSurface                   what the picker chose, in values
//       kind, pointSize, pointPixelScale, owningAppName
//   enum ScreenRecorderPresets
//       static func pixelSize(for:quality:) -> CGSize?
//       static func videoOutputSettings(pixelSize:settings:) -> [String: Any]
//       static func captureScale(for:quality:) -> CGFloat
//       static func sanitizedAppName(_:) -> String?
//
// ADR 0011 D4 again, because it is the whole point of Light: the capture is
// requested at the surface's size **in points** — the size at which its text was
// laid out — not at its 2× backing store. That is a 4× saving in pixels on a
// Retina surface at no cost in legibility. The long-edge cap is the only place
// Light can lose text, and the table in the ADR says where that starts to bite.

/// The surface the user picked, reduced to plain values. No ScreenCaptureKit
/// type crosses this seam, which is what lets the orchestration be tested with
/// a fake picker and what keeps window titles from ever reaching this far —
/// there is no field for one (ADR 0011 D5).
struct ScreenRecorderSurface: Equatable, Sendable {
    var kind: ScreenSurfaceKind
    /// `SCContentFilter.contentRect`, which is in points.
    var pointSize: CGSize
    /// `SCContentFilter.pointPixelScale`: 2 on a Retina surface, 1 otherwise.
    var pointPixelScale: CGFloat
    /// Only ever an application name, never a window title, and only where
    /// macOS supplies it lawfully. Sanitized before it is stored.
    var owningAppName: String?

    init(kind: ScreenSurfaceKind, pointSize: CGSize, pointPixelScale: CGFloat,
         owningAppName: String? = nil) {
        self.kind = kind
        self.pointSize = pointSize
        self.pointPixelScale = pointPixelScale
        self.owningAppName = owningAppName
    }
}

enum ScreenRecorderPresets {
    static func readabilityHint(for surface: ScreenRecorderSurface, quality: ScreenClipQuality) -> String? {
        guard quality == .light, surface.kind == .display,
              max(surface.pointSize.width, surface.pointSize.height) > 2_000 else { return nil }
        return PublicUICopy.text(
            "Small text on this display may be hard to read in Light. Choose High definition or record a single window for clearer text.",
            "El texto pequeño de esta pantalla puede ser difícil de leer en calidad ligera. Elige alta definición o graba una sola ventana para leerlo mejor.")
    }

    /// How many pixels per point the capture asks for, before the long-edge cap.
    ///
    /// Light asks for **1**: the surface's own point size. High definition asks
    /// for the surface's real scale, capped at 2 so a hypothetical 3× surface
    /// does not quietly triple the file.
    ///
    /// Neither ever exceeds the surface's native scale, so neither can upscale.
    static func captureScale(for surface: ScreenRecorderSurface,
                             quality: ScreenClipQuality) -> CGFloat {
        let native = max(1, surface.pointPixelScale.isFinite ? surface.pointPixelScale : 1)
        switch quality {
        case .light: return 1
        case .highDefinition: return min(native, 2)
        }
    }

    /// The output size in pixels, or `nil` for a surface that reports no usable
    /// size — a clip is refused rather than written at a guessed resolution.
    ///
    /// Three rules, in order: scale by `captureScale`, shrink uniformly until the
    /// long edge fits `settings.longEdgePixels`, and never return more pixels
    /// than the surface actually has. The result is rounded to even numbers
    /// because H.264's 4:2:0 chroma planes are half-sized in each dimension.
    static func pixelSize(for surface: ScreenRecorderSurface,
                          quality: ScreenClipQuality) -> CGSize? {
        let points = surface.pointSize
        guard points.width.isFinite, points.height.isFinite,
              points.width >= 1, points.height >= 1 else { return nil }

        let scale = captureScale(for: surface, quality: quality)
        var width = points.width * scale
        var height = points.height * scale

        let cap = CGFloat(quality.settings.longEdgePixels)
        let longEdge = max(width, height)
        if longEdge > cap {
            let factor = cap / longEdge
            width *= factor
            height *= factor
        }

        // Belt and braces for the "never upscale" rule: whatever the arithmetic
        // above produced, the surface cannot supply more pixels than it has.
        let nativeScale = max(1, surface.pointPixelScale.isFinite ? surface.pointPixelScale : 1)
        let nativeLongEdge = max(points.width, points.height) * nativeScale
        if max(width, height) > nativeLongEdge {
            let factor = nativeLongEdge / max(width, height)
            width *= factor
            height *= factor
        }

        return CGSize(width: CGFloat(evenPixels(width)), height: CGFloat(evenPixels(height)))
    }

    /// Rounds to the nearest even pixel count, never below 2.
    static func evenPixels(_ value: CGFloat) -> Int {
        let rounded = Int(value.rounded())
        return max(2, rounded - (rounded % 2))
    }

    /// The `AVAssetWriterInput` output settings for one clip.
    ///
    /// The default `.light` preset uses HEVC (`AVVideoCodecType.hevc`) at 2 fps
    /// and 350 kbps to keep screen recordings ultra-light (~55–95 MB/h) while
    /// preserving crisp UI/text readability for visual/AI analysis.
    /// `AVVideoProfileLevelH264HighAutoLevel` is H.264-only and must not be
    /// passed when encoding HEVC. `AVVideoMaxKeyFrameIntervalDurationKey` is a
    /// duration rather than a frame count so the ceiling holds whatever the
    /// real capture rate turns out to be — a static screen produces far fewer
    /// frames than the nominal rate.
    static func videoOutputSettings(pixelSize: CGSize,
                                    settings: ScreenClipSettings) -> [String: Any] {
        let codec: AVVideoCodecType = switch settings.codec {
        case .hevc: .hevc
        case .h264: .h264
        }
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: settings.bitsPerSecond,
            AVVideoMaxKeyFrameIntervalDurationKey: settings.maxKeyframeIntervalSeconds,
            AVVideoExpectedSourceFrameRateKey: settings.framesPerSecond,
            AVVideoAllowFrameReorderingKey: false,
        ]
        if settings.codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        return [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: Int(pixelSize.width),
            AVVideoHeightKey: Int(pixelSize.height),
            AVVideoCompressionPropertiesKey: compression,
        ]
    }

    /// The one piece of OS-supplied free text the model is allowed to hold, and
    /// only ever an **application** name (ADR 0011, *Security and privacy*).
    /// Markdown comment and table syntax, control characters and newlines come
    /// out, and the result is truncated, so a hostile app name cannot close a
    /// marker block or break a table in an artifact a model reads. A window
    /// title is never read at all, so there is nothing here to sanitize it.
    static func sanitizedAppName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = raw
        for token in ["<!--", "-->", "|", "<", ">"] {
            text = text.replacingOccurrences(of: token, with: " ")
        }
        text = String(text.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || scalar == "\n" || scalar == "\r"
                ? " " : Character(scalar)
        })
        text = text.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        text = String(text.prefix(40)).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
