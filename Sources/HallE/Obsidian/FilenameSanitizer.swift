import Foundation

/// Makes safe, stable filenames for notes. Removes path-hostile and
/// filesystem-illegal characters, collapses whitespace, and bounds length by
/// UTF-8 byte count (APFS limit is 255 bytes).
enum FilenameSanitizer {
    private static let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
    /// Bidirectional controls and marks. They are invisible, so they let a name
    /// such as `report\u{202E}gnp.exe` read as `report exe.png` in Finder and in
    /// Imba-Context's own lists. They are dropped rather than replaced with a space:
    /// the visible name is already what the user meant to write. Only the
    /// bidirectional set is listed — other format characters (ZWJ, ZWNJ) are
    /// part of ordinary emoji and Indic text.
    private static let bidiControls: Set<Unicode.Scalar> = [
        "\u{061C}", "\u{200E}", "\u{200F}",
        "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
        "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}",
    ]

    static func sanitize(_ raw: String, maxBytes: Int = 180) -> String {
        // Normalize (NFC) so accented chars are single code points.
        var s = raw.precomposedStringWithCanonicalMapping

        // Drop invisible bidirectional controls outright.
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { !bidiControls.contains($0) }))

        // Replace illegal + control chars with a space.
        s = String(String.UnicodeScalarView(s.unicodeScalars.map { scalar in
            if illegal.contains(scalar) || scalar.properties.generalCategory == .control {
                return " "
            }
            return scalar
        }))

        // Collapse whitespace runs, trim.
        s = s.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
             .joined(separator: " ")
             .trimmingCharacters(in: .whitespaces)

        // Leading dots make hidden files; strip them, and the space a stripped
        // separator left behind with them, so `../../etc/passwd` cannot leave a
        // name that still reads as a path.
        while let first = s.first, first == "." || first == " " { s.removeFirst() }

        if s.isEmpty { s = "Untitled" }

        // Bound by UTF-8 bytes without splitting a character.
        if s.utf8.count > maxBytes {
            var truncated = ""
            var count = 0
            for ch in s {
                let n = String(ch).utf8.count
                if count + n > maxBytes { break }
                truncated.append(ch); count += n
            }
            s = truncated.trimmingCharacters(in: .whitespaces)
        }
        return s
    }
}
