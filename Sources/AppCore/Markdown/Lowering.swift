import Foundation
import Markdown

/// Lowers swift-markdown's AST into the render tree (§3.3).
///
/// Placeholders are recovered by scanning for filler runs in document order,
/// not by mapping source offsets onto `Text.string`: cmark decodes escapes and
/// entities before a `Text` node exists, so its string is shorter than the
/// source it came from and a source offset cannot index it. The filler byte
/// survives decoding untouched, which makes the run itself the anchor.
struct Lowering {
    private let spans: [InlineSpan]
    private let definitions: [FootnoteDefinition]
    private var spanIndex = 0
    private var footnoteNumbers: [String: Int] = [:]
    private(set) var warnings: [String] = []

    init(spans: [InlineSpan], definitions: [FootnoteDefinition]) {
        // A span with an empty interior leaves no filler run to find, which
        // would desynchronise the queue below.
        self.spans = spans.filter { !$0.interior.isEmpty }
        self.definitions = definitions
    }

    mutating func lower(_ document: Markdown.Document) -> [Block] {
        document.children.compactMap { lowerBlock($0) }
    }

    // MARK: - Blocks

    private mutating func lowerBlock(_ markup: Markup) -> Block? {
        let line = markup.range?.lowerBound.line ?? 0
        switch markup {
        case let heading as Markdown.Heading:
            return .heading(level: heading.level, inlines: lowerInlines(heading), line: line)

        case let paragraph as Markdown.Paragraph:
            return .paragraph(inlines: lowerInlines(paragraph), line: line)

        case let code as Markdown.CodeBlock:
            let language = code.language.flatMap { $0.isEmpty ? nil : $0 }
            return .codeBlock(language: language, code: code.code, line: line)

        case let list as Markdown.UnorderedList:
            return .list(ordered: false, start: 1, tight: isTight(list),
                         items: lowerItems(Array(list.listItems)), line: line)

        case let list as Markdown.OrderedList:
            return .list(ordered: true, start: Int(list.startIndex), tight: isTight(list),
                         items: lowerItems(Array(list.listItems)), line: line)

        case let quote as Markdown.BlockQuote:
            return .blockQuote(blocks: quote.children.compactMap { lowerBlock($0) }, line: line)

        case let table as Markdown.Table:
            return lowerTable(table, line: line)

        case is Markdown.ThematicBreak:
            return .thematicBreak(line: line)

        case let html as Markdown.HTMLBlock:
            return .htmlBlock(html.rawHTML, line: line)

        default:
            // Anything unhandled still contributes its text rather than vanishing.
            if let container = markup as? BlockMarkup {
                let children = container.children.compactMap { lowerBlock($0) }
                return children.isEmpty ? nil : .blockQuote(blocks: children, line: line)
            }
            return nil
        }
    }

    /// A list is tight when no item contains more than one block-level child.
    private func isTight(_ list: some ListItemContainer) -> Bool {
        list.listItems.allSatisfy { $0.childCount <= 1 }
    }

    private mutating func lowerItems(_ items: [Markdown.ListItem]) -> [ListItem] {
        items.map { item in
            let checkbox: ListItem.Checkbox? = switch item.checkbox {
            case .checked: .checked
            case .unchecked: .unchecked
            case nil: nil
            }
            return ListItem(checkbox: checkbox, blocks: item.children.compactMap { lowerBlock($0) })
        }
    }

    private mutating func lowerTable(_ table: Markdown.Table, line: Int) -> Block {
        let alignments = table.columnAlignments.map { alignment -> ColumnAlignment in
            switch alignment {
            case .left: .left
            case .center: .center
            case .right: .right
            case nil: .none
            }
        }
        let head = Array(table.head.cells).map { lowerInlines($0) }
        let rows = Array(table.body.rows).map { row in Array(row.cells).map { lowerInlines($0) } }
        return .table(alignments: alignments, head: head, rows: rows, line: line)
    }

    // MARK: - Inlines

    private mutating func lowerInlines(_ container: some Markup) -> [Inline] {
        container.children.flatMap { lowerInline($0) }
    }

    private mutating func lowerInline(_ markup: Markup) -> [Inline] {
        switch markup {
        case let text as Markdown.Text:      return restorePlaceholders(in: text.string)
        case let emphasis as Markdown.Emphasis:      return [.emphasis(lowerInlines(emphasis))]
        case let strong as Markdown.Strong:          return [.strong(lowerInlines(strong))]
        case let strike as Markdown.Strikethrough:   return [.strikethrough(lowerInlines(strike))]
        case let code as Markdown.InlineCode:        return [.code(code.code)]
        case let link as Markdown.Link:
            return [.link(destination: link.destination ?? "", title: link.title,
                          label: lowerInlines(link))]
        case let image as Markdown.Image:
            return [.image(source: image.source ?? "", title: image.title,
                           alt: lowerInlines(image))]
        case let html as Markdown.InlineHTML:        return [.inlineHTML(html.rawHTML)]
        case is Markdown.SoftBreak:                  return [.softBreak]
        case is Markdown.LineBreak:                  return [.lineBreak]
        default:
            if let container = markup as? InlineContainer { return lowerInlines(container) }
            return [.text(markup.format())]
        }
    }

    /// Splits a decoded string on filler runs, consuming recorded spans in
    /// document order and re-expanding each to include its literal delimiters.
    private mutating func restorePlaceholders(in string: String) -> [Inline] {
        let bytes = Array(string.utf8)
        guard bytes.contains(Preprocessor.filler) else { return [.text(string)] }

        var result: [Inline] = []
        var literalStart = 0
        var index = 0

        while index < bytes.count {
            guard bytes[index] == Preprocessor.filler else { index += 1; continue }
            var runEnd = index
            while runEnd < bytes.count, bytes[runEnd] == Preprocessor.filler { runEnd += 1 }

            guard spanIndex < spans.count else { index = runEnd; continue }
            let span = spans[spanIndex]
            spanIndex += 1

            let open = span.interior.lowerBound - span.columns.lowerBound
            let close = span.columns.upperBound - span.interior.upperBound
            let start = max(literalStart, index - open)
            let end = min(bytes.count, runEnd + close)

            if start > literalStart {
                result.append(.text(String(decoding: bytes[literalStart..<start], as: UTF8.self)))
            }
            result.append(inline(for: span))
            literalStart = end
            index = end
        }

        if literalStart < bytes.count {
            result.append(.text(String(decoding: bytes[literalStart...], as: UTF8.self)))
        }
        return result
    }

    private mutating func inline(for span: InlineSpan) -> Inline {
        switch span.kind {
        case .mathInline, .mathDisplay:
            return .mathInline(tex: span.payload)
        case .wikiLink:
            return .wikiLink(target: span.payload, label: span.label, resolved: false)
        case .footnoteReference:
            let id = span.payload
            guard definitions.contains(where: { $0.id == id }) else {
                warnings.append("Footnote [^\(id)] has no definition.")
                return .text("[^\(id)]")
            }
            // Numbering is by order of first appearance (§3.3).
            let number = footnoteNumbers[id] ?? (footnoteNumbers.count + 1)
            footnoteNumbers[id] = number
            return .footnoteReference(id: id, number: number)
        }
    }
}
