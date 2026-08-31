import Foundation

/// One thing the tool would change.
public struct Substitution: Sendable, Equatable, Identifiable {
    public let id = UUID()
    /// UTF-16 offsets, the units `NSTextStorage` is addressed in.
    public let range: Range<Int>
    public let replacement: String
    public let original: String
    public let rule: TypographyRule
    public let context: TypographyContext
    public let confidence: Confidence

    public static func == (a: Substitution, b: Substitution) -> Bool {
        a.range == b.range && a.replacement == b.replacement && a.rule == b.rule
    }
}

/// §6.4 and §6.6. Produces every substitution the tool would make, then applies
/// them.
public enum TypographyEngine {
    /// Everything the tool would change, in document order.
    ///
    /// Context is classified across the **whole document even when the scope is
    /// a selection** (§6.4): whether a line sits inside a fenced code block
    /// depends on lines above it, which may lie outside the selection.
    public static func substitutions(
        in text: String,
        rules: TypographyRules = TypographyRules(),
        ignores: [IgnoredSubstitution] = [],
        scope: Range<Int>? = nil
    ) -> [Substitution] {
        let units = Array(text.utf16)
        let map = RepairLexer.map(text)
        var found: [Substitution] = []

        // §6.4/§6.6 premise 3: dashes first, so quote classification sees the
        // final neighbouring characters. A dash *is* a character the quote
        // classifier consults.
        found += dashes(units, map: map, rules: rules, ignores: ignores)
        found += quotes(units, map: map, rules: rules, ignores: ignores)
        found.sort { $0.range.lowerBound < $1.range.lowerBound }

        guard let scope else { return found }
        // Classify globally, filter to the scope.
        return found.filter { $0.range.lowerBound >= scope.lowerBound && $0.range.upperBound <= scope.upperBound }
    }

    // MARK: - Applying

    /// Applies substitutions **back to front by offset** so earlier ranges stay
    /// valid as lengths change (`--` → `–` shrinks by one).
    public static func apply(_ substitutions: [Substitution], to text: String) -> String {
        var units = Array(text.utf16)
        for substitution in substitutions.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            guard substitution.range.lowerBound >= 0,
                  substitution.range.upperBound <= units.count else { continue }
            units.replaceSubrange(substitution.range, with: Array(substitution.replacement.utf16))
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// The whole tool, as §6.6's `apply` — everything automatic mode would do.
    public static func applyAutomatic(
        to text: String,
        rules: TypographyRules = TypographyRules(),
        ignores: [IgnoredSubstitution] = []
    ) -> String {
        let all = substitutions(in: text, rules: rules, ignores: ignores)
        // Automatic mode applies high-confidence substitutions only (§6.3),
        // and only where the rule is set to auto.
        let automatic = all.filter {
            $0.confidence == .high && rules.action(for: $0.rule) == .auto
        }
        return apply(automatic, to: text)
    }

    // MARK: - Dashes

    static func dashes(
        _ units: [UInt16], map: ContextMap, rules: TypographyRules, ignores: [IgnoredSubstitution]
    ) -> [Substitution] {
        var found: [Substitution] = []
        var index = 0
        while index < units.count {
            let context = map[index]
            guard let rule = TypographyRules.dashRule(for: context),
                  rules.action(for: rule) != .off
            else { index += 1; continue }

            if units[index] == 0x2D {                              // '-'
                var run = 0
                while index + run < units.count, units[index + run] == 0x2D { run += 1 }
                // The whole run must share the context, or a dash straddling a
                // boundary could be rewritten under the wrong rule.
                let sameContext = (index..<(index + run)).allSatisfy { map[$0] == context }
                if context == .prose, sameContext, run == 2 || run == 3 {
                    let replacement = run == 2 ? "\u{2013}" : "\u{2014}"
                    add(&found, units: units, range: index..<(index + run),
                        replacement: replacement, rule: rule, context: context,
                        confidence: .high, ignores: ignores)
                }
                index += max(run, 1)
                continue
            }
            if context == .code, units[index] == 0x2013 || units[index] == 0x2014 {
                let replacement = units[index] == 0x2013 ? "--" : "---"
                add(&found, units: units, range: index..<(index + 1),
                    replacement: replacement, rule: rule, context: context,
                    confidence: .high, ignores: ignores)
            }
            index += 1
        }
        return found
    }

    // MARK: - Quotes

    static func quotes(
        _ units: [UInt16], map: ContextMap, rules: TypographyRules, ignores: [IgnoredSubstitution]
    ) -> [Substitution] {
        var found: [Substitution] = []
        for index in units.indices where RepairLexer.isQuote(units[index]) {
            let context = map[index]
            guard let rule = TypographyRules.quoteRule(for: context),
                  rules.action(for: rule) != .off
            else { continue }

            let unit = units[index]
            let single = RepairLexer.singleQuotes.contains(unit)
            let isStraight = unit == 0x22 || unit == 0x27

            if TypographyRules.wantsCurlyQuotes(context) {
                // Already-curly quotes are read as quotes when classifying
                // their neighbours, but are not themselves rewritten unless the
                // optional normalise rule is on (§6.3).
                if !isStraight, rules.action(for: .normaliseCurly) == .off { continue }
                let verdict = QuoteClassifier.classify(units, at: index)
                guard let wanted = QuoteClassifier.curly(verdict.form, single: single) else { continue }
                guard wanted != unit else { continue }
                add(&found, units: units, range: index..<(index + 1),
                    replacement: String(decoding: [wanted], as: UTF16.self),
                    rule: isStraight ? rule : .normaliseCurly,
                    context: context, confidence: verdict.confidence, ignores: ignores)
            } else {
                // Everywhere else, markdown and embedded languages need the
                // straight forms.
                guard !isStraight else { continue }
                add(&found, units: units, range: index..<(index + 1),
                    replacement: single ? "'" : "\"",
                    rule: rule, context: context, confidence: .high, ignores: ignores)
            }
        }
        return found
    }

    // MARK: - Shared

    private static func add(
        _ found: inout [Substitution], units: [UInt16], range: Range<Int>,
        replacement: String, rule: TypographyRule, context: TypographyContext,
        confidence: Confidence, ignores: [IgnoredSubstitution]
    ) {
        let original = String(decoding: units[range], as: UTF16.self)
        // §6.5: an ignore is part of the function's input, so it is consulted
        // here rather than filtered by the caller — §6.6 asserts idempotence
        // with a non-empty list.
        let ignored = ignores.contains {
            IgnoreKey.matches($0, rule: rule, character: original, in: units, at: range.lowerBound)
        }
        guard !ignored else { return }
        found.append(Substitution(
            range: range,
            replacement: replacement,
            original: original,
            rule: rule, context: context, confidence: confidence
        ))
    }

    /// Why a substitution was not applied. Automatic mode holds back what §6.3
    /// calls ambiguous; the confirm walk holds back what the *reader* skipped,
    /// and calling that "ambiguous" told them the tool was unsure when it was
    /// not.
    public enum Skip: Sendable {
        case ambiguous, chosen
    }

    /// A summary line for §6.4's automatic mode.
    public static func summary(
        _ applied: [Substitution], skipped: Int, skip: Skip = .ambiguous, blocked: Int = 0
    ) -> String {
        let quotes = applied.filter { $0.rule != .proseDash && $0.rule != .codeDash }.count
        let dashes = applied.count - quotes
        var text = "\(applied.count) change\(applied.count == 1 ? "" : "s")"
        if !applied.isEmpty { text += ": \(quotes) quote\(quotes == 1 ? "" : "s"), \(dashes) dash\(dashes == 1 ? "" : "es")" }
        if skipped > 0 {
            text += ". \(skipped) skipped\(skip == .ambiguous ? " as ambiguous" : "")"
        }
        if blocked > 0 {
            text += ". \(blocked) held back — applying \(blocked == 1 ? "it" : "them") "
                + "would have changed the document's structure"
        }
        return text + "."
    }
}
