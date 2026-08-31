import Foundation

/// §6.3. Quote direction is derived from the character classes on either side —
/// **not** from an open/closed counter walking the paragraph.
///
/// That matters for §6.6: a positional function gives the same answer on a
/// second pass, whereas a counter would drift the moment any quote in the
/// paragraph changed form.
public enum QuoteClassifier {
    public enum Form: Sendable, Equatable {
        case opening, closing, apostrophe
        /// `5'6"`, `a 30" monitor` — a measurement, which stays straight.
        case prime
    }

    public struct Verdict: Sendable, Equatable {
        public let form: Form
        public let confidence: Confidence
    }

    enum CharacterClass { case letter, digit, whitespace, punctuation, quote }

    static func classOf(_ unit: UInt16?) -> CharacterClass {
        guard let unit else { return .whitespace }        // the edge reads as space
        if RepairLexer.isQuote(unit) { return .quote }
        if RepairLexer.isLetter(unit) { return .letter }
        if RepairLexer.isDigit(unit) { return .digit }
        if unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D { return .whitespace }
        // Beyond ASCII, ask Unicode rather than guessing. Treating everything
        // above 0x7F as a letter made an en dash a letter, so `x--'y'` read as
        // an apostrophe between two letters on the *second* pass and as
        // something else on the first — breaking §6.6's premise 3 outright.
        // A surrogate has no properties of its own; it is part of a character
        // well outside anything this classifier cares about, so it reads as a
        // letter, which is the neutral answer here.
        guard let scalar = Unicode.Scalar(UInt32(unit)) else { return .letter }
        if scalar.properties.isAlphabetic { return .letter }
        if scalar.properties.numericType != nil { return .digit }
        if scalar.properties.isWhitespace { return .whitespace }
        return .punctuation
    }

    /// A combining mark has no class of its own: it belongs to the character it
    /// is attached to.
    ///
    /// Decomposed text is what makes this matter. In NFD, `cafe\u{301}'s` puts
    /// U+0301 immediately before the apostrophe; read as punctuation it hit
    /// §6.3's "punctuation before, letter after" row and produced an *opening*
    /// quote at high confidence — `café‘s` — silently applied, where both NFC
    /// and ASCII correctly give `’` (verified on HEAD 7b79214).
    static func isCombining(_ unit: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(UInt32(unit)) else { return false }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return false
        }
    }

    /// `units[index]` must be a quote.
    public static func classify(_ units: [UInt16], at index: Int) -> Verdict {
        let unit = units[index]
        let isSingle = RepairLexer.singleQuotes.contains(unit)
        var back = index - 1
        while back >= 0, isCombining(units[back]) { back -= 1 }
        var forward = index + 1
        while forward < units.count, isCombining(units[forward]) { forward += 1 }
        let before = classOf(back >= 0 ? units[back] : nil)
        let after = classOf(forward < units.count ? units[forward] : nil)

        // A measurement. Checked before everything else: `30"` would otherwise
        // read as a closing quote and be curled into nonsense.
        if before == .digit, after != .letter { return Verdict(form: .prime, confidence: .high) }

        if isSingle {
            // `don't`, `it's`.
            if before == .letter, after == .letter {
                return Verdict(form: .apostrophe, confidence: .high)
            }
            // `'90s`, `'tis`. Genuinely ambiguous against an opening single
            // quote, so §6.3 proposes the closing form and says it is unsure.
            //
            // Only after whitespace. §6.3's punctuation rows are explicitly
            // high-confidence, and they exist precisely so a quote next to a
            // dash classifies the same before and after that dash changes —
            // letting the elision rule claim it would make it low-confidence
            // on one pass and high on the next.
            if before == .whitespace, after == .letter || after == .digit {
                return Verdict(form: .closing, confidence: .low)
            }
        }

        if before == .whitespace, after == .letter || after == .digit || after == .quote {
            return Verdict(form: .opening, confidence: .high)
        }
        if before == .letter || before == .digit,
           after == .whitespace || after == .punctuation || after == .quote {
            return Verdict(form: .closing, confidence: .high)
        }
        // The two punctuation rows exist because a dash substitution can change
        // the character immediately before a quote. Without them that quote
        // would be unclassified before *and* after the dash changed, which
        // §6.6's premise 3 relies on not happening.
        if before == .punctuation, after == .letter || after == .digit {
            return Verdict(form: .opening, confidence: .high)
        }
        if before == .punctuation, after == .whitespace {
            return Verdict(form: .closing, confidence: .high)
        }
        // Everything left is unbalanced or unreadable: guess, and say so.
        if before == .whitespace { return Verdict(form: .opening, confidence: .low) }
        return Verdict(form: .closing, confidence: .low)
    }

    /// The typographic character a form calls for.
    public static func curly(_ form: Form, single: Bool) -> UInt16? {
        switch form {
        case .prime: nil                                    // stays straight
        case .opening: single ? 0x2018 : 0x201C
        case .closing, .apostrophe: single ? 0x2019 : 0x201D
        }
    }
}
