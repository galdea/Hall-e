import Foundation

// The one renderer behind every way a transcript leaves Imba-Context on the Mac:
// Copiar transcripción, Descargar .md and Compartir…. One formatter, so the
// three actions can never disagree about what a shared transcript says, and so
// a cloud share link added later has a body to send without inventing its own.
//
//   struct TranscriptShareDocument      what a transcript is, as values
//   enum TranscriptShareFormatter
//     static func markdown(_:locale:timeZone:) -> String
//     static func fileName(title:date:timeZone:) -> String
//     static func lines(from:) -> [TranscriptShareLine]
//
// Pure: no SwiftUI, no disk, no clipboard. `locale` and `timeZone` are injected
// rather than read, so the same document always renders the same bytes.
//
// Nothing here renders a file path. The screen-recording section is handed the
// block `ScreenRecordingNotice` already built (ADR 0011 D6) — this file never
// writes its own wording for it and never sees a clip's location.

/// One rendered transcript line: who, when, and what was said.
struct TranscriptShareLine: Equatable {
    var speaker: String?
    var offset: TimeInterval?
    var text: String
}

/// Everything a shared transcript can say. Every optional is genuinely optional:
/// a missing value drops its field, and a field that empties a line drops the
/// line, so a transcript with no project never exports `**Proyecto:** `.
struct TranscriptShareDocument {
    var title: String
    var date: Date?
    var duration: TimeInterval?
    var project: String?
    var participants: [String] = []
    /// The user's own written notes, rendered under `## Notas`.
    var notes: String?
    /// Optional AI-generated meeting summary, decisions, action items, and
    /// follow-ups (omitted cleanly when absent).
    var summary: String? = nil
    var decisions: [String] = []
    var actionItems: [String] = []
    var followUps: [String] = []
    /// `ScreenRecordingNotice.block(for:)`, already rendered. Never built here.
    var screenRecordingNotice: String?
    /// Segments, when the transcript was decoded from `transcript.json`.
    var segments: [TranscriptSegment] = []
    /// An already-rendered body, for a transcript that only ever arrives as
    /// text — an account copy fetched from the service has no segments.
    var body: String?
    /// File names of the photos attached to this meeting (ADR 0012 P1). Names
    /// only: a `.md` is text, and a reader who wants the images has them in the
    /// meeting. Empty drops the section rather than exporting "(0)".
    var photoFileNames: [String] = []

    init(title: String, date: Date? = nil, duration: TimeInterval? = nil, project: String? = nil,
         participants: [String] = [], notes: String? = nil,
         summary: String? = nil, decisions: [String] = [], actionItems: [String] = [], followUps: [String] = [],
         screenRecordingNotice: String? = nil,
         segments: [TranscriptSegment] = [], body: String? = nil, photoFileNames: [String] = []) {
        self.photoFileNames = photoFileNames
        self.title = title
        self.date = date
        self.duration = duration
        self.project = project
        self.participants = participants
        self.notes = notes
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.followUps = followUps
        self.screenRecordingNotice = screenRecordingNotice
        self.segments = segments
        self.body = body
    }
}

enum TranscriptShareFormatter {
    // MARK: - The document

    static func markdown(_ document: TranscriptShareDocument,
                         locale: Locale = .autoupdatingCurrent,
                         timeZone: TimeZone = .current) -> String {
        var blocks: [String] = ["# " + heading(document.title)]

        var facts: [String] = []
        if let date = document.date {
            facts.append(bold(PublicUICopy.text("Date", "Fecha")) + " " + stamp(date, locale: locale, timeZone: timeZone))
        }
        if let minutes = minutes(document.duration) {
            facts.append(bold(PublicUICopy.text("Duration", "Duración")) + " " + minutes)
        }
        if let project = trimmed(document.project) {
            facts.append(bold(PublicUICopy.text("Project", "Proyecto")) + " " + inline(project))
        }
        let participants = document.participants.compactMap(trimmed).map(inline)
        var header: [String] = []
        if !facts.isEmpty { header.append(facts.joined(separator: " · ")) }
        if !participants.isEmpty {
            header.append(bold(PublicUICopy.text("Participants", "Participantes")) + " "
                + participants.joined(separator: ", "))
        }
        if !header.isEmpty { blocks.append(header.joined(separator: "\n")) }

        // Above the notes and above the transcript, for the same reason the
        // meeting export puts it there: a reader that stops early, or a builder
        // that truncates, must still have seen it (ADR 0011 D6).
        if let notice = trimmed(document.screenRecordingNotice) {
            blocks.append("## " + PublicUICopy.text("Screen sharing", "Pantalla compartida") + "\n\n" + notice)
        }
        if let notes = trimmed(document.notes) {
            blocks.append("## " + PublicUICopy.text("Notes", "Notas") + "\n\n" + notes)
        }
        if let summary = trimmed(document.summary) {
            blocks.append("## " + PublicUICopy.text("Summary", "Resumen") + "\n\n" + summary)
        }
        let decisions = document.decisions.compactMap(trimmed).map(inline)
        if !decisions.isEmpty {
            blocks.append("## " + PublicUICopy.text("Decisions", "Decisiones") + "\n\n"
                + decisions.map { "- " + $0 }.joined(separator: "\n"))
        }
        let actionItems = document.actionItems.compactMap(trimmed).map(inline)
        if !actionItems.isEmpty {
            blocks.append("## " + PublicUICopy.text("Action items", "Tareas") + "\n\n"
                + actionItems.map { "- [ ] " + $0 }.joined(separator: "\n"))
        }
        let followUps = document.followUps.compactMap(trimmed).map(inline)
        if !followUps.isEmpty {
            blocks.append("## " + PublicUICopy.text("Follow-ups", "Seguimientos") + "\n\n"
                + followUps.map { "- " + $0 }.joined(separator: "\n"))
        }
        // Above the transcript, like the screen-recording notice and for the
        // same reason: a reader who stops early has still seen that the meeting
        // carries pages of handwriting the text does not contain.
        let photos = document.photoFileNames.compactMap(trimmed).map(inline)
        if !photos.isEmpty {
            let heading = PublicUICopy.text("Attached photos (\(photos.count))", "Fotos adjuntas (\(photos.count))")
            blocks.append("## " + heading + "\n\n" + photos.map { "- " + $0 }.joined(separator: "\n"))
        }
        if let transcript = transcriptSection(document) {
            blocks.append("## " + PublicUICopy.text("Transcript", "Transcripción") + "\n\n" + transcript)
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    /// `nil` when there is nothing to put under the heading, so a meeting whose
    /// only shareable fact is its screen-recording notice does not export an
    /// empty `## Transcripción`.
    private static func transcriptSection(_ document: TranscriptShareDocument) -> String? {
        if !document.segments.isEmpty {
            let rendered = lines(from: document.segments).map(render).filter { !$0.isEmpty }
            return rendered.isEmpty ? nil : rendered.joined(separator: "\n\n")
        }
        return trimmed(document.body)
    }

    private static func render(_ line: TranscriptShareLine) -> String {
        var prefix = ""
        if let speaker = trimmed(line.speaker) { prefix += bold(inline(speaker), colon: false) + " " }
        if let offset = line.offset, let time = timestamp(offset) { prefix += "[\(time)] " }
        let text = trimmed(line.text) ?? ""
        guard !text.isEmpty else { return "" }
        return prefix.isEmpty ? text : prefix.trimmingCharacters(in: .whitespaces) + ": " + text
    }

    // MARK: - Lines

    /// Consecutive segments by the same voice become one line, so a transcript
    /// reads as turns rather than as the chunks the provider happened to emit.
    ///
    /// The merge key is the *resolved label*, never `TranscriptSegment.speaker`:
    /// diarization is often absent, and two un-diarized segments from different
    /// tracks (the microphone and the Mac's output) are two different voices
    /// that would otherwise collapse into one turn.
    static func lines(from segments: [TranscriptSegment]) -> [TranscriptShareLine] {
        var lines: [TranscriptShareLine] = []
        for segment in segments {
            let text = trimmed(segment.text)
            guard let text else { continue }
            let label = speakerLabel(segment)
            if var last = lines.last, last.speaker == label {
                last.text += " " + text
                lines[lines.count - 1] = last
            } else {
                lines.append(TranscriptShareLine(speaker: label,
                                                 offset: segment.start.isFinite ? segment.start : nil,
                                                 text: text))
            }
        }
        return lines
    }

    /// Anonymous by construction: a diarization label is evidence about a voice
    /// cluster, never a person, so it is numbered and never named.
    static func speakerLabel(_ segment: TranscriptSegment) -> String {
        if let number = segment.displaySpeakerNumber {
            return PublicUICopy.text("Speaker \(number)", "Voz \(number)")
        }
        return segment.track == "mic"
            ? PublicUICopy.text("Microphone", "Micrófono")
            : PublicUICopy.text("Audio", "Audio")
    }

    // MARK: - The file name

    /// `YYYY-MM-DD Título.md`. The date is rendered by integer arithmetic in the
    /// given time zone rather than by a formatter, so a locale can never turn
    /// it into `15/07/2026` and a file name can never carry a `/`.
    static func fileName(title: String, date: Date?, timeZone: TimeZone = .current) -> String {
        var name = FilenameSanitizer.sanitize(title, maxBytes: 120)
        if let date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            if let year = parts.year, let month = parts.month, let day = parts.day {
                name = String(format: "%04d-%02d-%02d ", year, month, day) + name
            }
        }
        // Sanitized once more: the stamp was prepended after the first pass, and
        // a name that begins with a dot would be hidden.
        return FilenameSanitizer.sanitize(name, maxBytes: 150) + ".md"
    }

    // MARK: - Pieces

    private static func bold(_ label: String, colon: Bool = true) -> String {
        "**" + label + (colon ? ":" : "") + "**"
    }

    /// A title reaches a Markdown heading verbatim. Newlines would split the
    /// document in two, so they become spaces; nothing else is rewritten,
    /// because the user wrote it and it is their meeting.
    private static func heading(_ title: String) -> String {
        inline(title).isEmpty ? PublicUICopy.text("Meeting", "Reunión") : inline(title)
    }

    private static func inline(_ value: String) -> String {
        value.unicodeScalars
            .map { CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0) ? " " : String($0) }
            .joined()
            .trimmingCharacters(in: .whitespaces)
    }

    private static func stamp(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        var style = Date.FormatStyle.dateTime.day().month(.wide).year().hour().minute()
        style.locale = locale
        style.timeZone = timeZone
        return date.formatted(style)
    }

    /// Whole minutes, never a locale-formatted number: a shared transcript is
    /// read next to its timestamps, which are plain digits too. `nil` for a
    /// duration that is missing or not a time, so the field drops out — and for
    /// one under a minute, which would read "0 min" and say less than nothing.
    private static func minutes(_ duration: TimeInterval?) -> String? {
        guard let duration, duration.isFinite, duration >= 0,
              duration <= ScreenRecordingNotice.maximumRenderableSeconds else { return nil }
        let whole = Int(duration.rounded()) / 60
        return whole > 0 ? "\(whole) min" : nil
    }

    /// `hh:mm:ss`, by integer arithmetic, clamped before the conversion:
    /// `Int(someHugeDouble)` is a Swift runtime trap, and `start` is a decoded
    /// field a corrupt `transcript.json` can carry anything in.
    private static func timestamp(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0,
              seconds <= ScreenRecordingNotice.maximumRenderableSeconds else { return nil }
        let total = Int(seconds)
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }
}
