import Foundation

/// The normalised project-name key of ADR 0009 section 1: Unicode NFKD, combining marks dropped,
/// lowercased, runs of whitespace collapsed to one space, trimmed.
///
/// One algorithm in three languages. `docs/project-name-vectors.json` is the shared table the
/// Worker (`nameKey` in `coordinator/src/account-meetings.mjs`), this Mac and the phone each
/// assert; the Worker's output is the only key ever stored, and this copy exists so a
/// disagreement shows up as a failing test instead of a silent duplicate or a silent merge.
enum ProjectNameKey {
    static func key(_ name: String) -> String {
        var withoutMarks = String.UnicodeScalarView()
        for scalar in name.decomposedStringWithCompatibilityMapping.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark: continue
            default: withoutMarks.append(scalar)
            }
        }
        // Marks go before lowercasing so a dotted capital I decomposes to a plain "i" everywhere.
        // `lowercased()` is the stdlib's locale-independent mapping, the same default mapping
        // JavaScript's `toLowerCase` applies; neither case-folds, so "ß" stays "ß".
        let sigmaCorrected = String.UnicodeScalarView(applyingFinalSigma(Array(withoutMarks)))
        return collapsingWhitespace(String(sigmaCorrected).lowercased())
    }

    /// Unicode's Final_Sigma rule, which JavaScript's `toLowerCase` applies and Swift's
    /// `lowercased()` does not: a capital sigma preceded by a cased letter and not followed by one
    /// lowercases to "ς", not "σ". Verified against the Worker's `nameKey` over the Latin, Greek,
    /// Cyrillic, compatibility and whitespace ranges. Substituting before lowercasing keeps the
    /// rest of the mapping the standard library's, since "ς" is already lower case.
    private static func applyingFinalSigma(_ scalars: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var corrected = scalars
        let finalSigma = Unicode.Scalar(0x03c2)!
        for index in scalars.indices where scalars[index].value == 0x03a3 {
            if cased(scalars[..<index].reversed()), !cased(scalars[scalars.index(after: index)...]) {
                corrected[index] = finalSigma
            }
        }
        return corrected
    }

    /// Whether the first scalar that is not Case_Ignorable is Cased, as the rule's context requires.
    private static func cased<S: Sequence>(_ scalars: S) -> Bool where S.Element == Unicode.Scalar {
        for scalar in scalars {
            if scalar.properties.isCased { return true }
            if !scalar.properties.isCaseIgnorable { return false }
        }
        return false
    }

    /// Collapse and trim using JavaScript's `\s`, which `CharacterSet.whitespacesAndNewlines` is
    /// not: the Worker's regular expression treats U+FEFF as whitespace and U+0085 as ordinary.
    private static func collapsingWhitespace(_ value: String) -> String {
        var collapsed = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in value.unicodeScalars {
            if isWhitespace(scalar) {
                pendingSpace = !collapsed.isEmpty
                continue
            }
            if pendingSpace {
                collapsed.append(" ")
                pendingSpace = false
            }
            collapsed.append(scalar)
        }
        return String(collapsed)
    }

    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09...0x0d, 0x20, 0xa0, 0x1680, 0x2000...0x200a,
             0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff: true
        default: false
        }
    }
}
