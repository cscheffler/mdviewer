import Foundation
import Markdown

/// Lowers swift-markdown's AST into the render tree (§3.3).
///
/// Each recorded span is matched by the source range of the node that contains
/// it, never by the position of a filler run in the document: two adjacent
/// spans would be indistinguishable, and a span stranded on a line cmark
/// swallowed would shunt every later span onto the wrong placeholder. Within
/// one node the runs and the node's own spans are paired in order — cmark
/// decodes escapes and entities before a `Text` node exists, so a source offset
/// cannot index further into `Text.string` than its range.
struct Lowering {
    private let spans: [InlineSpan]
    private let definitions: [FootnoteDefinition]
    private let displayMath: [Int: DisplayMathBlock]      // keyed by opening line
    private let blankLines: Set<Int>
    /// Added to every emitted line, so a footnote body parsed as its own
    /// sub-document reports the lines it occupies in the real file (§3.3).
    private let lineOffset: Int
    /// §9.4: whether a `[[Target]]` names a file that exists. Carried as a
    /// closure because lowering runs off the main actor (§3.6) and must not
    /// reach back into the vault index itself.
    private let wiki: WikiResolver

    private var spanIndex = 0
    private(set) var footnoteNumbers: [String: Int] = [:]
    /// How many references each note has had so far. §3.5 gives every
    /// occurrence its own `fnref-…` id and its own back-link, so the count has
    /// to be threaded through the footnote bodies' own sub-lowerings too.
    private(set) var footnoteOccurrences: [String: Int] = [:]
    private(set) var warnings: [String] = []

    init(
        _ preprocessed: PreprocessResult,
        definitions: [FootnoteDefinition]? = nil,
        lineOffset: Int = 0,
        footnoteNumbers: [String: Int] = [:],
        footnoteOccurrences: [String: Int] = [:],
        wiki: WikiResolver = .none
    ) {
        // A span with an empty interior leaves no filler run to pair with.
        self.spans = preprocessed.inlineSpans.filter { !$0.interior.isEmpty }
        self.definitions = definitions ?? preprocessed.footnoteDefinitions
        self.displayMath = Dictionary(
            preprocessed.displayMath.map { ($0.startLine, $0) }, uniquingKeysWith: { first, _ in first }
        )
        self.blankLines = preprocessed.blankLines
        self.lineOffset = lineOffset
        self.footnoteNumbers = footnoteNumbers
        self.footnoteOccurrences = footnoteOccurrences
        self.wiki = wiki
    }

    mutating func lower(_ document: Markdown.Document) -> [Block] {
        var blocks: [Block] = []
        for child in document.children {
            if let block = lowerBlock(child) { blocks.append(block) }
        }
        return blocks
    }

    // MARK: - Blocks

    private mutating func lowerBlock(_ markup: Markup) -> Block? {
        switch markup {
        case let heading as Markdown.Heading:
            return .heading(level: heading.level, inlines: lowerInlines(heading),
                            lines: span(markup))

        case let paragraph as Markdown.Paragraph:
            return lowerParagraph(paragraph)

        case let code as Markdown.CodeBlock:
            let language = code.language.flatMap { $0.isEmpty ? nil : $0 }
            return .codeBlock(language: language, code: code.code, lines: span(markup))

        case let list as Markdown.UnorderedList:
            return .list(ordered: false, start: 1, tight: isTight(list),
                         items: lowerItems(Array(list.listItems)), lines: span(markup))

        case let list as Markdown.OrderedList:
            return .list(ordered: true, start: Int(list.startIndex), tight: isTight(list),
                         items: lowerItems(Array(list.listItems)), lines: span(markup))

        case let quote as Markdown.BlockQuote:
            let quoted = quote.children.compactMap { lowerBlock($0) }
            return callout(from: quoted, lines: span(markup))
                ?? .blockQuote(blocks: quoted, lines: span(markup))

        case let table as Markdown.Table:
            return lowerTable(table, lines: span(markup))

        case is Markdown.ThematicBreak:
            return .thematicBreak(lines: span(markup))

        case let html as Markdown.HTMLBlock:
            return .htmlBlock(html.rawHTML, lines: span(markup))

        default:
            // Anything unhandled still contributes its text rather than vanishing.
            if let container = markup as? BlockMarkup {
                let children = container.children.compactMap { lowerBlock($0) }
                return children.isEmpty ? nil : .blockQuote(blocks: children, lines: span(markup))
            }
            return nil
        }
    }

    /// A display span alone in its paragraph is a block, not an inline: §3.4
    /// emits `<div class="math-display">` for it, and M2's KaTeX needs the
    /// distinction to typeset it in display style.
    private mutating func lowerParagraph(_ paragraph: Markdown.Paragraph) -> Block {
        let lines = span(paragraph)
        if let start = paragraph.range?.lowerBound.line, let block = displayMath[start] {
            // The multi-line form: everything but the opening delimiter was
            // blanked, so the paragraph is the placeholder for the whole block.
            _ = lowerInlines(paragraph)
            return .mathDisplay(
                tex: block.tex,
                lines: LineSpan(block.startLine + lineOffset, block.endLine + lineOffset)
            )
        }
        let candidates = peekSpans(in: paragraph.range)
        let inlines = lowerInlines(paragraph)
        if candidates.count == 1, candidates[0].kind == .mathDisplay,
           let tex = soleMath(inlines) {
            return .mathDisplay(tex: tex, lines: lines)
        }
        return .paragraph(inlines: inlines, lines: lines)
    }

    private func soleMath(_ inlines: [Inline]) -> String? {
        var tex: String?
        for inline in inlines {
            switch inline {
            case .mathInline(let found) where tex == nil: tex = found
            case .text(let text) where text.trimmingCharacters(in: .whitespaces).isEmpty: continue
            case .softBreak: continue
            default: return nil
            }
        }
        return tex
    }

    /// swift-markdown exposes no looseness flag, and child counts answer the
    /// wrong question — `- a\n  - b` has two children per item and is tight,
    /// `- a\n\n- b` has one and is loose. Looseness is a property of the source:
    /// a blank line inside the list, between two items or between an item's own
    /// blocks (§3.3).
    private func isTight(_ list: Markup) -> Bool {
        guard let range = list.range else { return true }
        let start = range.lowerBound.line
        let end = min(range.upperBound.line, lastContentLine(list))
        guard end > start + 1 else { return true }
        for line in (start + 1)..<end where blankLines.contains(line) { return false }
        return true
    }

    /// The list's range runs to wherever the next block begins, which can be
    /// several blank lines below its last item.
    private func lastContentLine(_ markup: Markup) -> Int {
        if let last = Array(markup.children).last { return lastContentLine(last) }
        return markup.range?.upperBound.line ?? 0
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

    private mutating func lowerTable(_ table: Markdown.Table, lines: LineSpan) -> Block {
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
        return .table(alignments: alignments, head: head, rows: rows, lines: lines)
    }

    /// cmark's upper bound is exclusive: a block that ends with its last line
    /// reports the *next* line at column 1.
    private func span(_ markup: Markup) -> LineSpan {
        guard let range = markup.range else { return LineSpan(lineOffset, lineOffset) }
        let start = range.lowerBound.line
        var end = range.upperBound.line
        if range.upperBound.column <= 1, end > start { end -= 1 }
        return LineSpan(start + lineOffset, end + lineOffset)
    }


    // MARK: - Callouts

    /// A blockquote whose first paragraph opens with `[!TYPE]` is a callout
    /// (§3.3). An optional title follows on the same line; `-` and `+` mark it
    /// collapsed or expanded. An unrecognised type stays a plain blockquote —
    /// the way the syntax degrades in every other renderer.
    private func callout(from blocks: [Block], lines: LineSpan) -> Block? {
        guard case .paragraph(let inlines, let paragraphLines)? = blocks.first,
              case .text(let leading)? = inlines.first,
              let marker = CalloutMarker(leading)
        else { return nil }

        // The title is everything up to the first soft break — the whole of the
        // marker's own line, markup included. Taking only the leading `.text`
        // truncated `[!TIP] A *fancy* title` to "A" and quietly relocated the
        // rest into the body.
        var remaining = Array(inlines.dropFirst())
        var title: [Inline] = marker.trailing.isEmpty ? [] : [.text(marker.trailing)]
        if let brk = remaining.firstIndex(where: { if case .softBreak = $0 { true } else { false } }) {
            title += remaining[..<brk]
            remaining = Array(remaining[(brk + 1)...])
        } else {
            title += remaining
            remaining = []
        }
        if case .text(let tail)? = title.last {
            let trimmed = String(tail.reversed().drop { $0 == " " || $0 == "\t" }.reversed())
            title[title.count - 1] = .text(trimmed)
            if trimmed.isEmpty { title.removeLast() }
        }

        var body = Array(blocks.dropFirst())
        if !remaining.isEmpty {
            // The title consumed the paragraph's first line.
            let rest = LineSpan(min(paragraphLines.start + 1, paragraphLines.end), paragraphLines.end)
            body.insert(.paragraph(inlines: remaining, lines: rest), at: 0)
        }
        return .callout(
            kind: marker.kind,
            title: title.isEmpty ? nil : title,
            collapsed: marker.collapsed,
            blocks: body,
            lines: lines
        )
    }

    // MARK: - Inlines

    private mutating func lowerInlines(_ container: some Markup) -> [Inline] {
        container.children.flatMap { lowerInline($0) }
    }

    private mutating func lowerInline(_ markup: Markup) -> [Inline] {
        switch markup {
        case let text as Markdown.Text:
            return restorePlaceholders(in: text.string, spans: takeSpans(in: text.range))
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

    /// Splits a decoded string on filler runs and re-expands each to include the
    /// literal delimiters that were kept around it.
    private mutating func restorePlaceholders(in string: String, spans taken: [InlineSpan]) -> [Inline] {
        let bytes = Array(string.utf8)
        guard bytes.contains(Preprocessor.filler) else { return [.text(string)] }

        var result: [Inline] = []
        var literalStart = 0
        var index = 0
        var next = 0

        while index < bytes.count {
            guard bytes[index] == Preprocessor.filler else { index += 1; continue }
            var runEnd = index
            while runEnd < bytes.count, bytes[runEnd] == Preprocessor.filler { runEnd += 1 }

            guard next < taken.count else {
                // A run this node has no span for. Dropping the filler is the
                // one thing that must happen: a 0x11 byte reaching §3.4 is a
                // recovery bug, and §13 walks the tree for one.
                if index > literalStart {
                    result.append(.text(String(decoding: bytes[literalStart..<index], as: UTF8.self)))
                }
                literalStart = runEnd
                index = runEnd
                continue
            }
            let span = taken[next]
            next += 1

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
            return .wikiLink(target: span.payload, label: span.label,
                             resolved: wiki.exists(span.payload))
        case .footnoteReference:
            let id = span.payload
            guard definitions.contains(where: { $0.id == id }) else {
                warnings.append("Footnote [^\(id)] has no definition.")
                return .text("[^\(id)]")
            }
            // Numbering is by order of first appearance (§3.3); occurrences
            // are counted separately so each reference gets its own anchor.
            let number = footnoteNumbers[id] ?? (footnoteNumbers.count + 1)
            footnoteNumbers[id] = number
            let occurrence = (footnoteOccurrences[id] ?? 0) + 1
            footnoteOccurrences[id] = occurrence
            return .footnoteReference(id: id, number: number, occurrence: occurrence)
        }
    }

    // MARK: - Span lookup

    /// Consumes the spans that begin inside `range`, discarding any left behind
    /// by an earlier node — their line was swallowed by a construct that
    /// produced no `Text` at all.
    private mutating func takeSpans(in range: SourceRange?) -> [InlineSpan] {
        guard let range else { return [] }
        while spanIndex < spans.count, precedes(spans[spanIndex], range.lowerBound) {
            spanIndex += 1
        }
        var taken: [InlineSpan] = []
        while spanIndex < spans.count, precedes(spans[spanIndex], range.upperBound) {
            taken.append(spans[spanIndex])
            spanIndex += 1
        }
        return taken
    }

    private func peekSpans(in range: SourceRange?) -> [InlineSpan] {
        guard let range else { return [] }
        var index = spanIndex
        while index < spans.count, precedes(spans[index], range.lowerBound) { index += 1 }
        var found: [InlineSpan] = []
        while index < spans.count, precedes(spans[index], range.upperBound) {
            found.append(spans[index])
            index += 1
        }
        return found
    }

    /// Columns are 1-indexed in cmark and 0-indexed in `InlineSpan`.
    private func precedes(_ span: InlineSpan, _ location: SourceLocation) -> Bool {
        (span.line, span.columns.lowerBound + 1) < (location.line, location.column)
    }
}


/// Parses a callout opener: `[!TYPE]`, `[!TYPE]-`, `[!TYPE]+ Title`.
private struct CalloutMarker {
    let kind: CalloutKind
    let collapsed: Bool?
    let trailing: String

    init?(_ text: String) {
        guard text.hasPrefix("[!"), let close = text.firstIndex(of: "]") else { return nil }
        let name = text[text.index(text.startIndex, offsetBy: 2)..<close].lowercased()
        guard let kind = CalloutKind(rawValue: name) else { return nil }
        self.kind = kind

        var rest = text[text.index(after: close)...]
        switch rest.first {
        case "-": collapsed = true; rest = rest.dropFirst()
        case "+": collapsed = false; rest = rest.dropFirst()
        default: collapsed = nil
        }
        // Leading whitespace only: the trailing space belongs to the title,
        // which may continue into an emphasis or code node after this one.
        trailing = String(rest.drop { $0 == " " || $0 == "\t" })
    }
}
