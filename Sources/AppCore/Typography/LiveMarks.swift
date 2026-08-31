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
            markKey: true,
        ]
    }

    /// A key of our own beside the underline, so §6.5's click-a-mark can ask
    /// the storage "is there a mark here?" in constant time. Matching on the
    /// underline colour instead would also match a link.
    public static let markKey = NSAttributedString.Key("MDViewerTypographyMark")

    /// The document text around a line, so an ignore keyed from the whole
    /// document still matches when the key is recomputed from one line.
    ///
    /// §6.5 keys an ignore by a normalised window of 16 characters either side.
    /// Sixteen characters either side of an occurrence near a line edge reach
    /// into the neighbouring lines, so a line-local key and the document key
    /// disagree there and the ignore silently stops matching. Passing the
    /// surrounding text makes the two identical.
    public struct Neighbourhood: Sendable {
        public let units: [UInt16]
        /// Where the line begins inside `units`.
        public let lineStart: Int

        public init(units: [UInt16], lineStart: Int) {
            self.units = units
            self.lineStart = lineStart
        }
    }

    /// How much text either side a `Neighbourhood` has to carry: the widest
    /// raw span `IgnoreKey.window` ever folds.
    public static let context = IgnoreKey.radius * 4

    /// Marks within one line, in line-relative UTF-16 offsets, advancing the
    /// caller's container state (§6.2).
    public static func ranges(
        line text: String, container: inout RepairLexer.ContainerState, inFrontMatter: Bool,
        rules: TypographyRules, ignores: [IgnoredSubstitution] = [],
        neighbourhood: Neighbourhood? = nil
    ) -> [NSRange] {
        let lineStart = neighbourhood?.lineStart ?? 0
        // The state is advanced first and unconditionally: a blank line closes
        // a blockquote, and returning early on one would leave the quote open
        // for the rest of the document.
        let spans = RepairLexer.spans(line: text, container: &container,
                                      inFrontMatter: inFrontMatter, start: lineStart)
        let lineLength = text.utf16.count
        guard lineLength > 0 else { return [] }
        let units = neighbourhood?.units ?? Array(text.utf16)
        let map = ContextMap(spans: spans, length: units.count)
        // The same engine the command uses, over one line — so a mark and a
        // suggestion cannot disagree about what would change.
        let found = TypographyEngine.dashes(units, map: map, rules: rules, ignores: ignores)
            + TypographyEngine.quotes(units, map: map, rules: rules, ignores: ignores)
        return found.compactMap { substitution in
            // Anything the padding turned up belongs to a neighbouring line.
            guard substitution.range.lowerBound >= lineStart,
                  substitution.range.upperBound <= lineStart + lineLength
            else { return nil }
            return NSRange(location: substitution.range.lowerBound - lineStart,
                           length: substitution.range.count)
        }
    }

    /// The same, for a caller that carries no container state across lines.
    public static func ranges(
        line text: String, state: BlockState, inFrontMatter: Bool, paragraphOpen: Bool = false,
        rules: TypographyRules, ignores: [IgnoredSubstitution] = [],
        neighbourhood: Neighbourhood? = nil
    ) -> [NSRange] {
        var container = RepairLexer.ContainerState(root: state, paragraphOpen: paragraphOpen)
        return ranges(line: text, container: &container, inFrontMatter: inFrontMatter,
                      rules: rules, ignores: ignores, neighbourhood: neighbourhood)
    }
}
