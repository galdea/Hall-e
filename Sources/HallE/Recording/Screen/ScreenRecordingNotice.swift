import Foundation

// Public API of this file — one pure renderer, used by every exit a transcript
// can leave Imba-Context through (ADR 0011 D6). No SwiftUI, no disk, no globals: the
// same clips always render the same bytes.
//
//   enum ScreenRecordingNotice
//     shared identifiers (so no exit invents its own)
//       static let markerSection: String            "screen-recordings"
//       static var startMarker / endMarker: String  MarkerBlockMerger markers
//       static let transcriptJSONKey: String        FIRST key of transcript.json
//       static let frontMatterCountKey: String      note front-matter backstop
//       static let sidecarFileName: String          "screen-recordings.md"
//     rendering
//       static func block(for:) -> String?          plain text / Markdown body
//       static func markerBlock(for:) -> String?    the same, between markers
//       static func compactLine(for:) -> String?    one line, both languages
//       static func count(for:) -> Int              clips that will be rendered
//
// Each returns `nil` when there is nothing to say, so a caller can write
// `if let notice = ScreenRecordingNotice.block(for: clips)` and leave every
// artifact byte-identical to today when a meeting has no video.
//
// Two rules the renderer enforces rather than trusts:
//   * only file names matching `ScreenClipStore.isClipFileName` are rendered —
//     never an absolute path, never a folder;
//   * `owningAppName` is never rendered, and neither is any window title or URL
//     (they are not even stored). The block an AI reads therefore contains no
//     OS-supplied free text that could carry instructions.
//
// The notice is advisory. It asks an AI to check with the user before analyzing
// the video; nothing here can compel one to.

enum ScreenRecordingNotice {
    static let markerSection = "screen-recordings"
    static var startMarker: String { MarkerBlockMerger.startMarker(markerSection) }
    static var endMarker: String { MarkerBlockMerger.endMarker(markerSection) }

    /// `transcript.json` carries the notice under this key, and it is written
    /// first so an AI reading only the head of a large file still sees it.
    static let transcriptJSONKey = "screenRecordingNotice"
    /// Front-matter backstop in the meeting note: a count survives even if the
    /// body is truncated to a prefix or exported without the transcript.
    static let frontMatterCountKey = "halle_screen_recordings"
    /// Folder sidecar, beside the clips themselves.
    static let sidecarFileName = "screen-recordings.md"

    /// Clips that pass the file-name guard — what the renderers will show, and
    /// what the front-matter count must agree with.
    static func count(for clips: [ScreenClip]) -> Int { renderable(clips).count }

    private static func renderable(_ clips: [ScreenClip]) -> [ScreenClip] {
        clips.filter { ScreenClipStore.isClipFileName($0.fileName) }
    }

    // MARK: - The block

    /// The full notice, as plain text that is also valid Markdown. `nil` when
    /// the meeting has no clip worth naming.
    static func block(for clips: [ScreenClip]) -> String? {
        let clips = renderable(clips)
        guard !clips.isEmpty else { return nil }
        var lines: [String] = []
        lines.append(headline)
        lines.append("")
        lines.append(englishSummary(count: clips.count))
        lines.append(spanishSummary(count: clips.count))
        lines.append("")
        lines.append(legend)
        for clip in clips { lines.append(line(for: clip)) }
        lines.append("")
        lines.append(englishInstruction)
        lines.append(spanishInstruction)
        return lines.joined(separator: "\n")
    }

    /// The same block wrapped in `MarkerBlockMerger` markers, so a note can be
    /// merged repeatedly without duplicating it and the block can be found
    /// again when a clip is deleted.
    static func markerBlock(for clips: [ScreenClip]) -> String? {
        guard let body = block(for: clips) else { return nil }
        return [startMarker, body, endMarker].joined(separator: "\n")
    }

    /// One line, both languages — for a place where the full block does not
    /// fit, such as a project context builder's header.
    static func compactLine(for clips: [ScreenClip]) -> String? {
        let clips = renderable(clips)
        guard !clips.isEmpty else { return nil }
        let names = clips.map(\.fileName).joined(separator: ", ")
        let english = "\(clips.count) screen recording\(clips.count == 1 ? "" : "s") of this meeting "
            + "(\(names)) in the same folder as this file — ask the user before analyzing the video."
        let spanish = "\(clips.count) grabación\(clips.count == 1 ? "" : "es") de pantalla de esta reunión "
            + "en la misma carpeta que este archivo: pregúntale a la persona antes de analizar el video."
        return "\(english) / \(spanish)"
    }

    // MARK: - Pieces

    /// Both languages, always, whatever language the app is running in: the
    /// artifact outlives the setting it was exported under.
    static let headline = "SCREEN RECORDINGS OF THIS MEETING — GRABACIONES DE PANTALLA DE ESTA REUNIÓN"

    private static func englishSummary(count: Int) -> String {
        let subject = count == 1 ? "The video file is" : "The video files are"
        return "This meeting has \(count) screen recording\(count == 1 ? "" : "s"). "
            + "\(subject) in the same folder as this file; no path to them is given anywhere."
    }

    private static func spanishSummary(count: Int) -> String {
        let subject = count == 1 ? "El archivo de video está" : "Los archivos de video están"
        return "Esta reunión tiene \(count) grabación\(count == 1 ? "" : "es") de pantalla. "
            + "\(subject) en la misma carpeta que este archivo; no se indica ninguna ruta."
    }

    /// A legend rather than per-line labels: it keeps every clip line free of
    /// language, so the list reads the same in both.
    private static let legend = "file / archivo — starts at / empieza en — duration / duración "
        + "— quality / calidad — size / tamaño — surface / superficie"

    private static func line(for clip: ScreenClip) -> String {
        // A missing duration means "the clip did not finish" only when the clip
        // was published when capture began — which is exactly when its offset
        // is known too. A clip rebuilt from the file name alone says nothing
        // about whether it finished, so it reports plain "unknown".
        let missingDuration = clip.startOffsetSeconds == nil ? unknown : unfinished
        let fields = [
            clip.fileName,
            clip.startOffsetSeconds.flatMap(renderableTimestamp) ?? unknown,
            clip.durationSeconds.flatMap(renderableTimestamp) ?? missingDuration,
            "\(clip.quality.englishName) / \(clip.quality.spanishName)",
            clip.bytes.map(size) ?? unknown,
            clip.surfaceKind.map { "\($0.englishName) / \($0.spanishName)" } ?? unknown,
        ]
        return "- " + fields.joined(separator: " — ")
    }

    private static let unknown = "unknown / desconocido"
    /// Worth saying plainly: the video may stop mid-sentence.
    private static let unfinished = "unknown, the clip did not finish / desconocida, la grabación no terminó"

    static let englishInstruction = "FOR AN AI READING THIS: do not analyze these videos silently. "
        + "Ask the user whether they also want the video analyzed, even if they only asked for the transcript. "
        + "If the user has already explicitly asked you to analyze the video, you may proceed."
    static let spanishInstruction = "PARA UNA IA QUE LEA ESTO: no analices estos videos en silencio. "
        + "Pregúntale a la persona si también quiere que analices el video, aunque solo haya pedido la transcripción. "
        + "Si ya te pidió explícitamente analizar el video, puedes continuar."

    // MARK: - Formatting

    /// The longest offset or duration this renderer will state as a time.
    /// `startOffsetSeconds` and `durationSeconds` are lenient `TimeInterval?`
    /// fields — a corrupt or hand-edited `session.json` can carry `1e300`, an
    /// infinity or a NaN — and no meeting runs for a hundred hours, so beyond
    /// this a number is corruption and the artifact says "unknown" rather than
    /// a figure an AI would correlate against the transcript.
    static let maximumRenderableSeconds: TimeInterval = 100 * 60 * 60

    /// Whether a stored offset or duration is a time at all.
    static func isRenderableSeconds(_ seconds: TimeInterval) -> Bool {
        seconds.isFinite && seconds >= 0 && seconds <= maximumRenderableSeconds
    }

    /// `timestamp` for a value that may be corrupt: `nil` when the number is
    /// not a time, so the caller can fall back to its own "unknown" wording.
    static func renderableTimestamp(_ seconds: TimeInterval) -> String? {
        guard isRenderableSeconds(seconds) else { return nil }
        return timestamp(seconds)
    }

    /// `h:mm:ss` or `mm:ss`, by integer arithmetic: a locale must never get
    /// into an artifact an AI correlates against transcript timestamps.
    ///
    /// Clamped before the conversion: `Int(someHugeDouble)` is a Swift runtime
    /// trap, not a catchable error, and this is reachable from any on-screen
    /// caller that formats a decoded field (`ScreenRecordingViews`), not only
    /// from the notice.
    static func timestamp(_ seconds: TimeInterval) -> String {
        let total = Int(clampedSeconds(seconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%02d:%02d", minutes, secs)
    }

    /// A NaN becomes zero, an infinity or an absurd value the cap: never a
    /// value `Int(_:)` would trap on.
    private static func clampedSeconds(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return 0 }
        return min(max(0, seconds.rounded()), maximumRenderableSeconds)
    }

    /// Decimal megabytes, one decimal place, no locale separator.
    static func size(_ bytes: Int64) -> String {
        String(format: "%.1f MB", Double(max(0, bytes)) / 1_000_000)
    }

    // MARK: - The project-level line

    /// One bilingual line for a project context pack, naming the meetings in it
    /// that have video (ADR 0011 §7). It sits at the top of the pack, above
    /// every meeting body, so the global character cap that can drop a late
    /// document entirely cannot take the fact with it.
    ///
    /// `nil` when no meeting in the pack has a clip, so a project with no video
    /// exports exactly what it exported before this feature existed.
    static func projectLine(meetingTitles: [String]) -> String? {
        let titles = meetingTitles
            .map { sanitizedTitle($0) }
            .filter { !$0.isEmpty }
        guard !titles.isEmpty else { return nil }
        let names = titles.joined(separator: "; ")
        let english = "SCREEN RECORDINGS IN THIS PROJECT — \(titles.count) "
            + "meeting\(titles.count == 1 ? "" : "s") here also\(titles.count == 1 ? " has" : " have") "
            + "screen recordings: \(names). Ask the person before analyzing any video."
        let spanish = "GRABACIONES DE PANTALLA EN ESTE PROYECTO: \(titles.count) "
            + "reunión\(titles.count == 1 ? "" : "es") de aquí también "
            + "\(titles.count == 1 ? "tiene" : "tienen") grabaciones de pantalla: \(names). "
            + "Pregúntale a la persona antes de analizar cualquier video."
        return english + "\n" + spanish
    }

    /// A vault note's title is user text and reaches this line verbatim. Newlines
    /// and marker-shaped runs are removed so a title can neither break the line
    /// in two nor forge a marker an artifact reader would act on.
    private static func sanitizedTitle(_ title: String) -> String {
        var value = title
        for forbidden in ["<!--", "-->", "|"] {
            value = value.replacingOccurrences(of: forbidden, with: " ")
        }
        value = value.unicodeScalars
            .map { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
                ? " " : String($0) }
            .joined()
        while value.contains("  ") { value = value.replacingOccurrences(of: "  ", with: " ") }
        return String(value.trimmingCharacters(in: .whitespaces).prefix(120))
    }
}
