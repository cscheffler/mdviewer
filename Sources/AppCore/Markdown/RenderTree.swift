import Foundation

/// The renderer walks this, not the AST.
///
/// `Markup` carries an internal `_data` requirement, so no custom node type can
/// be declared outside swift-markdown — verified: `struct Callout: BlockMarkup {}`
/// does not compile. Lowering to a plain value type is what makes callouts,
/// maths and wiki-links representable at all, and it is `Sendable`, so unlike
/// the AST it may cross the concurrency boundary of §3.6.
public indirect enum Block: Sendable, Equatable {
    case heading(level: Int, inlines: [Inline], line: Int)
    case paragraph(inlines: [Inline], line: Int)
    case codeBlock(language: String?, code: String, line: Int)
    case list(ordered: Bool, start: Int, tight: Bool, items: [ListItem], line: Int)
    case table(alignments: [ColumnAlignment], head: [[Inline]], rows: [[[Inline]]], line: Int)
    case blockQuote(blocks: [Block], line: Int)
    case callout(kind: CalloutKind, title: String?, collapsed: Bool?, blocks: [Block], line: Int)
    case mathDisplay(tex: String, line: Int)
    case footnoteDefinition(id: String, blocks: [Block], line: Int)
    case thematicBreak(line: Int)
    case htmlBlock(String, line: Int)

    public var line: Int {
        switch self {
        case .heading(_, _, let l), .paragraph(_, let l), .codeBlock(_, _, let l),
             .list(_, _, _, _, let l), .table(_, _, _, let l), .blockQuote(_, let l),
             .callout(_, _, _, _, let l), .mathDisplay(_, let l),
             .footnoteDefinition(_, _, let l), .thematicBreak(let l), .htmlBlock(_, let l):
            l
        }
    }
}

public struct ListItem: Sendable, Equatable {
    public enum Checkbox: Sendable, Equatable { case checked, unchecked }
    public let checkbox: Checkbox?
    public let blocks: [Block]
}

public enum ColumnAlignment: String, Sendable, Equatable {
    case none, left, center, right
}

public enum CalloutKind: String, Sendable, Equatable, CaseIterable {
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
    case wikiLink(target: String, label: String?, resolved: Bool)
    case footnoteReference(id: String, number: Int)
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
    public let frontMatter: [(key: String, value: String)]
    public let warnings: [String]

    public init(
        html: String,
        blocks: [RenderedBlock],
        frontMatter: [(key: String, value: String)] = [],
        warnings: [String] = []
    ) {
        self.html = html
        self.blocks = blocks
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
