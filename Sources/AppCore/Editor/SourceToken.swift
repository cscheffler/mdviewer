import Foundation

/// What the source pane paints (§5.1).
///
/// Deliberately not a markdown AST: the highlighter runs synchronously on every
/// keystroke, and waiting for the debounced parse would make typing feel laggy
/// (§5.2). These are the distinctions the eye needs, nothing more.
///
/// `Hashable` so the theme can memoise one attribute dictionary per kind:
/// building fonts and colours afresh for every token on every line is a
/// measurable share of the keystroke budget (§12).
public enum TokenKind: Hashable, Sendable {
    case headingMarker, heading
    case emphasisMarker
    case strong, emphasis, strongEmphasis
    case strikethrough
    case inlineCode
    case fenceMarker, fenceInfo, codeBody
    case linkMarker, linkLabel, linkURL
    case wikiMarker, wikiLink
    case listMarker
    /// The checkbox state is coloured, not just the box (§5.1).
    case taskBox(checked: Bool)
    case quoteMarker
    case callout(CalloutKind)
    case tableStructure
    case mathDelimiter, math
    case footnote
    case frontMatter
    case hardBreak
}

/// A span within one line, in UTF-16 units — the unit `NSTextStorage` indexes.
public struct SourceToken: Hashable, Sendable {
    public let kind: TokenKind
    public let range: NSRange

    public init(_ kind: TokenKind, _ location: Int, _ length: Int) {
        self.kind = kind
        self.range = NSRange(location: location, length: length)
    }
}
