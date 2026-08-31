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
        var target = folded.startIndex
        var cursor = lower
        var pendingSpace = false
        while cursor < upper {
            if cursor == index { target = folded.endIndex }
            let unit = units[cursor]
            if unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D {
                pendingSpace = !folded.isEmpty
                cursor += 1
                continue
            }
            if pendingSpace { folded.append(" "); pendingSpace = false }
            if cursor == index { target = folded.endIndex }
            if RepairLexer.isQuote(unit) {
                folded.append(quoteSentinel)
                cursor += 1
                continue
            }
            if isDash(unit) {
                while cursor < upper, isDash(units[cursor]) { cursor += 1 }
                folded.append(dashSentinel)
                continue
            }
            folded.unicodeScalars.append(
                contentsOf: String(decoding: [unit], as: UTF16.self).unicodeScalars)
            cursor += 1
        }
        let before = folded.index(target, offsetBy: -radius, limitedBy: folded.startIndex)
            ?? folded.startIndex
        let after = folded.index(target, offsetBy: radius, limitedBy: folded.endIndex)
            ?? folded.endIndex
        return String(folded[before..<after])
    }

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
    public static func matches(
        _ ignore: IgnoredSubstitution, rule: TypographyRule, in units: [UInt16], at index: Int
    ) -> Bool {
        ignore.rule == rule.rawValue && ignore.window == window(units, at: index)
    }
}
