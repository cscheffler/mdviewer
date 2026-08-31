import Foundation

/// §6.5: an ignore is keyed by **content**, never by position.
///
/// A character offset is invalidated by the first applied substitution — dashes
/// change length — and by any edit above it, so offset-keyed ignores would
/// silently expire and re-propose, breaking idempotence in practice.
public enum IgnoreKey {
    /// Characters either side of the occurrence that make up the window.
    public static let radius = 16

    /// Builds the record §9.1 stores.
    public static func make(
        rule: TypographyRule, character: String, in units: [UInt16], at index: Int
    ) -> IgnoredSubstitution {
        IgnoredSubstitution(rule: rule.rawValue, char: character,
                            window: window(units, at: index))
    }

    /// **Normalisation is class-folding, and it is what makes the guarantee
    /// hold.** Every quote folds to one sentinel, every dash run to another,
    /// and whitespace collapses.
    ///
    /// Without this the window is not invariant under the tool's own output:
    /// applying a substitution near an ignored occurrence would rewrite that
    /// occurrence's window, the ignore would stop matching, and the suggestion
    /// would be re-proposed — so `apply(apply(x)) != apply(x)` in exactly the
    /// non-empty-ignore-list case §6.6 claims to verify.
    /// The window is measured in **folded** characters, not raw ones.
    ///
    /// Slicing 16 raw units either side and folding afterwards is not
    /// invariant: `--` → `–` shrinks the text by one, so the raw slice moves
    /// and a different character enters at the far edge. The key then changes
    /// under the tool's own output, the ignore stops matching, and the
    /// suggestion is re-proposed on the second pass — precisely the
    /// `apply(apply(x)) != apply(x)` failure §6.6 claims to rule out. Measured
    /// on `He said "hello" -- then "goodbye"`: the ignored quote came back.
    ///
    /// So fold first, then take 16 folded characters either side. A generous
    /// raw span is folded to find them; four times the radius is more than any
    /// realistic run of collapsible whitespace.
    public static func window(_ units: [UInt16], at index: Int) -> String {
        let lower = max(0, index - radius * 4)
        let upper = min(units.count, index + radius * 4 + 1)
        var folded = ""
        var target: String.Index?
        var cursor = lower
        var pendingSpace = false

        /// One gate in front of every advance, however many units it eats.
        ///
        /// `cursor == index` was tested only where the loop advanced by one, so
        /// an occurrence anywhere but the *first* unit of a dash run was
        /// skipped over and the key was taken from the start of the folded
        /// text instead of from around the occurrence: on
        /// `"…prefix here -- and a long suffix…"` the second hyphen keyed
        /// `"a long prefix he"` where the first keyed the centred window.
        /// Every ignore of a dash-run occurrence therefore matched the wrong
        /// text, and `apply(apply(x)) != apply(x)` with a non-empty ignore
        /// list — the one thing M8's done-when clause names (verified on
        /// HEAD 7b79214).
        func anchor(before next: Int) {
            if target == nil, cursor <= index, index < next { target = folded.endIndex }
        }

        while cursor < upper {
            let unit = units[cursor]
            if unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D {
                anchor(before: cursor + 1)
                pendingSpace = !folded.isEmpty
                cursor += 1
                continue
            }
            if pendingSpace { folded.append(" "); pendingSpace = false }
            if RepairLexer.isQuote(unit) {
                anchor(before: cursor + 1)
                folded.append(quoteSentinel)
                cursor += 1
                continue
            }
            if isDash(unit) {
                var next = cursor
                while next < upper, isDash(units[next]) { next += 1 }
                anchor(before: next)
                folded.append(dashSentinel)
                cursor = next
                continue
            }
            // A surrogate pair is one character. Decoding the units one at a
            // time made every astral scalar `U+FFFD U+FFFD`, so two unrelated
            // emoji shared a key and ignoring one ignored the other.
            var next = cursor + 1
            if isHighSurrogate(unit), next < upper, isLowSurrogate(units[next]) { next += 1 }
            anchor(before: next)
            folded += String(decoding: units[cursor..<next], as: UTF16.self)
            cursor = next
        }
        let centre = target ?? folded.endIndex
        let before = folded.index(centre, offsetBy: -radius, limitedBy: folded.startIndex)
            ?? folded.startIndex
        let after = folded.index(centre, offsetBy: radius, limitedBy: folded.endIndex)
            ?? folded.endIndex
        return String(folded[before..<after])
    }

    static func isHighSurrogate(_ unit: UInt16) -> Bool { unit >= 0xD800 && unit <= 0xDBFF }
    static func isLowSurrogate(_ unit: UInt16) -> Bool { unit >= 0xDC00 && unit <= 0xDFFF }

    static let quoteSentinel: Character = "\u{0001}"
    static let dashSentinel: Character = "\u{0002}"

    public static func normalise(_ units: [UInt16]) -> String {
        var out = ""
        var index = 0
        var pendingSpace = false
        while index < units.count {
            let unit = units[index]
            if unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D {
                pendingSpace = !out.isEmpty
                index += 1
                continue
            }
            if pendingSpace { out.append(" "); pendingSpace = false }
            if RepairLexer.isQuote(unit) {
                out.append(quoteSentinel)
                index += 1
                continue
            }
            if isDash(unit) {
                // A *run*, so `--` and `—` fold to the same key: the whole point
                // is that substituting one does not invalidate the other's key.
                while index < units.count, isDash(units[index]) { index += 1 }
                out.append(dashSentinel)
                continue
            }
            out.unicodeScalars.append(contentsOf: String(decoding: [unit], as: UTF16.self).unicodeScalars)
            index += 1
        }
        return out
    }

    static func isDash(_ unit: UInt16) -> Bool {
        unit == 0x2D || unit == 0x2013 || unit == 0x2014
    }

    /// Whether a stored ignore covers this occurrence.
    ///
    /// §9.1 records the character as well as the rule and the window, and it
    /// has to be compared: the window folds every quote to one sentinel — which
    /// is exactly what keeps it invariant under the tool's own output — so
    /// without this an ignored `'` also silenced a `"` in the same position.
    /// The occurrence an ignore covers is never rewritten, so its character is
    /// stable across passes and comparing it cannot cost idempotence.
    public static func matches(
        _ ignore: IgnoredSubstitution, rule: TypographyRule, character: String,
        in units: [UInt16], at index: Int
    ) -> Bool {
        ignore.rule == rule.rawValue && ignore.char == character
            && ignore.window == window(units, at: index)
    }
}
