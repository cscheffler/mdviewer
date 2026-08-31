import Foundation

/// The source lines a block occupies, 1-indexed and inclusive.
///
/// Both ends are carried because §3.4 emits `data-src-line` *and*
/// `data-src-end` on every block; §7's interpolation needs the extent, not just
/// the start.
public struct LineSpan: Sendable, Equatable {
    public let start: Int
    public let end: Int

    public init(_ start: Int, _ end: Int) {
        self.start = start
        self.end = max(start, end)
    }
}

/// The renderer walks this, not the AST.
///
/// `Markup` carries an internal `_data` requirement, so no custom node type can
/// be declared outside swift-markdown — verified: `struct Callout: BlockMarkup {}`
/// does not compile. Lowering to a plain value type is what makes callouts,
/// maths and wiki-links representable at all, and it is `Sendable`, so unlike
/// the AST it may cross the concurrency boundary of §3.6.
public indirect enum Block: Sendable, Equatable {
    case heading(level: Int, inlines: [Inline], lines: LineSpan)
    case paragraph(inlines: [Inline], lines: LineSpan)
    case codeBlock(language: String?, code: String, lines: LineSpan)
    case list(ordered: Bool, start: Int, tight: Bool, items: [ListItem], lines: LineSpan)
    case table(alignments: [ColumnAlignment], head: [[Inline]], rows: [[[Inline]]], lines: LineSpan)
    case blockQuote(blocks: [Block], lines: LineSpan)
    case callout(kind: CalloutKind, title: [Inline]?, collapsed: Bool?, blocks: [Block], lines: LineSpan)
    case mathDisplay(tex: String, lines: LineSpan)
    /// `number` is the note's own, by order of first reference (§3.3). Only
    /// `endOfDocument` gets its numbering from the `<ol>` it builds; the other
    /// two modes have to carry it on the aside, or nothing ties a note body to
    /// the superscript citing it (§3.5).
    case footnoteDefinition(id: String, number: Int, blocks: [Block], lines: LineSpan)
    case thematicBreak(lines: LineSpan)
    case htmlBlock(String, lines: LineSpan)

    public var lines: LineSpan {
        switch self {
        case .heading(_, _, let s), .paragraph(_, let s), .codeBlock(_, _, let s),
             .list(_, _, _, _, let s), .table(_, _, _, let s), .blockQuote(_, let s),
             .callout(_, _, _, _, let s), .mathDisplay(_, let s),
             .footnoteDefinition(_, _, _, let s), .thematicBreak(let s), .htmlBlock(_, let s):
            s
        }
    }

    public var line: Int { lines.start }
}

public struct ListItem: Sendable, Equatable {
    public enum Checkbox: Sendable, Equatable { case checked, unchecked }
    public let checkbox: Checkbox?
    public let blocks: [Block]
}

public enum ColumnAlignment: String, Sendable, Equatable {
    case none, left, center, right
}

public enum CalloutKind: String, Sendable, Hashable, CaseIterable {
    case note, tip, important, warning, caution
}

public indirect enum Inline: Sendable, Equatable {
    case text(String)
    case emphasis([Inline])
    case strong([Inline])
    case strikethrough([Inline])
    case code(String)
    case link(destination: String, title: String?, label: [Inline])
    case image(source: String, title: String?, alt: [Inline])
    /// `path` is where the target resolved, relative to the linking document
    /// (§4.4) — nil when nothing resolved, which is also what makes the link
    /// `broken`. The target as *written* is not enough: `[[Deep]]` may name
    /// `notes/Deep.md`, and §10's export has to emit an href that finds it.
    case wikiLink(target: String, label: String?, path: String?)
    /// `occurrence` numbers the references to one note from 1, so each gets
    /// its own `fnref-…` id and its own back-link (§3.5). Two references
    /// sharing one id is invalid HTML, and the back-link from the second one
    /// jumps to the first.
    case footnoteReference(id: String, number: Int, occurrence: Int)
    case mathInline(tex: String)
    case inlineHTML(String)
    case softBreak
    case lineBreak
}

/// What crosses back to the main actor (§3.6). The AST does not: `Document` and
/// every `Markup` type are non-Sendable under Swift 6.
public struct RenderResult: Sendable {
    public let html: String
    public let blocks: [RenderedBlock]
    /// The render tree itself, which §3.6 has cross the boundary because M7's
    /// export re-walks it rather than re-parsing, and §13 walks it for stray
    /// filler bytes.
    public let tree: [Block]
    public let frontMatter: [(key: String, value: String)]
    public let warnings: [String]

    /// §3.4: a recognised `title` key names the tab, the exported `<title>` and
    /// the print header. No other key carries meaning in v1, and a key with no
    /// value is no title at all.
    public var title: String? {
        let value = frontMatter.first { $0.key.lowercased() == "title" }?.value
        let trimmed = value?.trimmingCharacters(in: .whitespaces) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    public init(
        html: String,
        blocks: [RenderedBlock],
        tree: [Block] = [],
        frontMatter: [(key: String, value: String)] = [],
        warnings: [String] = []
    ) {
        self.html = html
        self.blocks = blocks
        self.tree = tree
        self.frontMatter = frontMatter
        self.warnings = warnings
    }
}

/// One top-level block, with the content hash the keyed morph diffs on (§4.2).
/// Identity is the hash alone — never the line, which shifts for every block
/// below the caret the moment you press Return.
public struct RenderedBlock: Sendable, Equatable, Codable {
    public let key: String
    public let line: Int
    public let html: String
}
