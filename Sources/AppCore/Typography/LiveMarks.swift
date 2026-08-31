import AppKit
import Foundation

/// §6.5's live marks: every character the tool would change, underlined
/// distinctly from §5.1's attribute set.
///
/// **Purely lexical.** §6.1's AST corroboration is unavailable here: the AST
/// comes from the debounced off-main pipeline and, per §3.6, never crosses
/// back. So these marks are *lower fidelity than the command's*, and the
/// command in §6.4 remains the authority. Saying that plainly is better than
/// implying a parity the architecture cannot deliver.
public enum LiveMarks {
    /// The attribute the mark paints. A dotted underline in its own colour: the
    /// theme already spends solid underlines on links and strikethrough on
    /// struck text (§5.1), so a third solid line would be unreadable over them.
    @MainActor
    public static var attributes: [NSAttributedString.Key: Any] {
        [
            .underlineStyle: NSUnderlineStyle([.thick, .patternDot]).rawValue,
            .underlineColor: SourceTheme.typographyMark,
        ]
    }

    /// Marks within one line, in line-relative UTF-16 offsets.
    public static func ranges(
        line text: String, state: BlockState, inFrontMatter: Bool, rules: TypographyRules
    ) -> [NSRange] {
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }
        let spans = RepairLexer.spans(line: text, state: state, inFrontMatter: inFrontMatter)
        let map = ContextMap(spans: spans, length: units.count)
        // The same engine the command uses, over one line — so a mark and a
        // suggestion cannot disagree about what would change.
        let found = TypographyEngine.dashes(units, map: map, rules: rules, ignores: [])
            + TypographyEngine.quotes(units, map: map, rules: rules, ignores: [])
        return found.map { NSRange(location: $0.range.lowerBound, length: $0.range.count) }
    }
}
