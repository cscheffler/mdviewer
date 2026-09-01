import Foundation
import Markdown

/// Source to HTML, off the main actor.
///
/// The AST is built, used and discarded inside one `nonisolated` function:
/// `Document` and every `Markup` type are non-Sendable under Swift 6, so no
/// node may cross an actor boundary (§3.6). Only `RenderResult` comes back.
public enum MarkdownPipeline {
    public nonisolated static func render(
        _ source: String,
        options: RenderOptions = RenderOptions(),
        wiki: WikiResolver = .none
    ) -> RenderResult {
        let pre = Preprocessor.run(source)

        // `.disableSmartOpts` is not optional: cmark's SMART is ON by default
        // and would turn straight quotes, `--` and `...` into typographic forms
        // before anything else ran — silently rewriting the author's text on
        // export, and making §6's whole flow invisible (§3.2).
        let document = Markdown.Document(parsing: pre.text, options: .disableSmartOpts)

        var lowering = Lowering(pre, source: source, wiki: wiki)
        var blocks = lowering.lower(document)
        var warnings = lowering.warnings

        blocks = withFootnotes(blocks, wiki: wiki, lowering: lowering, pre: pre,
                               warnings: &warnings)

        let renderer = HTMLRenderer(options: options)
        var rendered = renderer.render(blocks)

        // §8.3 Page → Front Matter. Prepended as its own keyed block so §4.2's
        // morph adds or removes just this one node when the setting changes,
        // instead of re-keying the document behind it.
        if options.showFrontMatter, !pre.frontMatter.isEmpty {
            rendered.insert(
                frontMatterBlock(pre.frontMatter, end: pre.frontMatterEnd, renderer), at: 0)
        }

        return RenderResult(
            html: rendered.map(\.html).joined(),
            blocks: rendered,
            tree: blocks,
            frontMatter: pre.frontMatter,
            warnings: warnings
        )
    }

    /// The front-matter keys as a definition list (§8.3). Line 1 is its
    /// anchor: it is emitted above the first block, so §7's map must not see it
    /// claiming a line further down the file.
    ///
    /// The extent runs to the closing fence, not to line 1. §7.1 builds a knot
    /// at `line` and another at `end + 1`, so a one-line extent over a block
    /// that occupies the whole of the front matter drove the preview past the
    /// metadata box and into the first heading while the source was still
    /// scrolling through the keys.
    private nonisolated static func frontMatterBlock(
        _ entries: [(key: String, value: String)], end: Int, _ renderer: HTMLRenderer
    ) -> RenderedBlock {
        let rows = entries.map { entry in
            "<dt>\(renderer.escape(entry.key))</dt><dd>\(renderer.escape(entry.value))</dd>"
        }.joined()
        // §10 wants a `<header>` in the export, and the export serialises this
        // very element — so it is emitted as one here rather than rewritten on
        // the way out, which would be a second place for the two to disagree.
        let html = "<header id=\"front-matter\" data-src-line=\"1\" data-src-end=\"\(max(1, end))\">"
            + "<dl>\(rows)</dl></header>"
        return RenderedBlock(key: HTMLRenderer.contentKey(html), line: 1, html: html)
    }

    // MARK: - Footnote placement (§3.5)

    /// One step from a top-level block down towards the reference that a note
    /// belongs to. `afterBlock` needs the whole path, not just the top-level
    /// index: §3.5 puts the aside at the end of the containing `<li>` or
    /// `<blockquote>`, and the other two modes hoist *from* that position.
    private enum BlockStep: Equatable {
        case child(Int)                 // into a blockquote, callout or aside
        case item(Int, block: Int)      // into one block of one list item
    }

    /// The first reference to one note, and where in the tree it sits.
    private struct Reference {
        let id: String
        let top: Int                    // index of the enclosing top-level block
        let path: [BlockStep]           // from that block down to the referring one
        let lines: LineSpan             // the referring block's own span
    }

    /// §3.1 step 2 parses each definition body as its own sub-document; §3.3
    /// rebases every line in it by the definition's origin line. The aside is
    /// then inserted at its `afterBlock` position — the end of the list item,
    /// blockquote or note holding the first reference, or immediately after the
    /// top-level block when nothing encloses it — which is where M2's other two
    /// placement modes hoist from.
    private nonisolated static func withFootnotes(
        _ blocks: [Block],
        wiki: WikiResolver,
        lowering: Lowering,
        pre: PreprocessResult,
        warnings: inout [String]
    ) -> [Block] {
        guard !lowering.footnoteNumbers.isEmpty else { return blocks }

        var numbers = lowering.footnoteNumbers
        var occurrences = lowering.footnoteOccurrences
        var bodies: [String: [Block]] = [:]

        // Lowering a body can turn up a note nobody had referenced yet, so the
        // pass repeats until it discovers nothing new (§3.3). A body that
        // refers to itself terminates on the `bodies[id] == nil` guard.
        var discovered = true
        while discovered {
            discovered = false
            for definition in pre.footnoteDefinitions
            where numbers[definition.id] != nil && bodies[definition.id] == nil {
                let sub = Preprocessor.run(definition.body)
                let subDocument = Markdown.Document(parsing: sub.text, options: .disableSmartOpts)
                var subLowering = Lowering(
                    sub,
                    source: definition.body,
                    definitions: pre.footnoteDefinitions,
                    lineOffset: definition.originLine - 1,
                    footnoteNumbers: numbers,
                    footnoteOccurrences: occurrences,
                    wiki: wiki
                )
                bodies[definition.id] = subLowering.lower(subDocument)
                numbers = subLowering.footnoteNumbers
                occurrences = subLowering.footnoteOccurrences
                warnings += subLowering.warnings
                discovered = true
            }
        }

        // Positions are read off the finished tree rather than recorded while
        // lowering: a callout restructures the blocks it was built from, so an
        // index noted on the way down would point at the wrong child.
        var out = blocks
        var placed = Set<String>()
        for pass in 0...pre.footnoteDefinitions.count {
            let pending = firstReferences(in: out).filter { !placed.contains($0.id) }
            guard !pending.isEmpty else { break }
            // §3.5 puts a note's aside inside the block that cites it, so a
            // chain of notes each citing the next nests one level per link —
            // and everything downstream descends this tree: `HTMLRenderer`,
            // `scan`, `inject`, and the tree's own deallocation. Measured on the
            // release build: 1,500 chained notes, a 72 KB file, died on the
            // cooperative pool's 536 KB stack (§3.6). Past the same cap
            // `Lowering` uses, the rest are placed flat at the end of the
            // document — which is where §3.5's `endOfDocument` mode puts every
            // note anyway, so nothing is lost but the position.
            guard pass < Lowering.maximumDepth else {
                for definition in pre.footnoteDefinitions where !placed.contains(definition.id) {
                    guard let body = bodies[definition.id] else { continue }
                    placed.insert(definition.id)
                    out.append(.footnoteDefinition(
                        id: definition.id, number: numbers[definition.id] ?? 0, blocks: body,
                        lines: LineSpan(definition.originLine, definition.originLine)))
                }
                warnings.append(
                    "Footnotes nested more than \(Lowering.maximumDepth) deep were placed at the end.")
                break
            }
            var asides: [Int: [(path: ArraySlice<BlockStep>, aside: Block)]] = [:]
            for reference in pending {
                guard let body = bodies[reference.id] else { continue }
                placed.insert(reference.id)
                // §3.4: the aside's own anchor is where it *sits*, not where it
                // was defined — an aside carrying a definition line from the
                // foot of the file made the anchor array run backwards. The
                // definition's real line survives on `data-footnote-line`.
                let aside = Block.footnoteDefinition(
                    id: reference.id, number: numbers[reference.id] ?? 0,
                    blocks: body, lines: reference.lines
                )
                asides[reference.top, default: []].append((reference.path[...], aside))
            }
            guard !asides.isEmpty else { break }

            var next: [Block] = []
            next.reserveCapacity(out.count + asides.count)
            for (index, block) in out.enumerated() {
                let (rebuilt, trailing) = inject(block, asides[index] ?? [])
                next.append(rebuilt)
                next += trailing            // after the top-level block (§3.5)
            }
            out = next
        }
        return out
    }

    /// Every note's first reference, in document order.
    private nonisolated static func firstReferences(in blocks: [Block]) -> [Reference] {
        var found: [Reference] = []
        var seen = Set<String>()
        for (index, block) in blocks.enumerated() {
            scan(block, top: index, path: [], into: &found, seen: &seen)
        }
        return found
    }

    private nonisolated static func scan(
        _ block: Block, top: Int, path: [BlockStep],
        into found: inout [Reference], seen: inout Set<String>
    ) {
        func note(_ inlines: [Inline], lines: LineSpan) {
            for id in footnoteIDs(in: inlines) where !seen.contains(id) {
                seen.insert(id)
                found.append(Reference(id: id, top: top, path: path, lines: lines))
            }
        }
        func descend(_ children: [Block]) {
            for (index, child) in children.enumerated() {
                scan(child, top: top, path: path + [.child(index)], into: &found, seen: &seen)
            }
        }

        switch block {
        case .heading(_, let inlines, let lines), .paragraph(let inlines, let lines):
            note(inlines, lines: lines)
        case .table(_, let head, let rows, let lines):
            // §3.5: an aside cannot sit between `<tr>`s, so a reference
            // anywhere in a table places after the whole table — the path stops
            // here.
            note(head.flatMap { $0 }, lines: lines)
            for row in rows { note(row.flatMap { $0 }, lines: lines) }
        case .blockQuote(let blocks, _), .footnoteDefinition(_, _, let blocks, _):
            descend(blocks)
        case .callout(_, let title, _, let blocks, let lines):
            if let title { note(title, lines: lines) }
            descend(blocks)
        case .list(_, _, _, let items, _):
            for (itemIndex, item) in items.enumerated() {
                for (blockIndex, child) in item.blocks.enumerated() {
                    scan(child, top: top, path: path + [.item(itemIndex, block: blockIndex)],
                         into: &found, seen: &seen)
                }
            }
        case .codeBlock, .mathDisplay, .thematicBreak, .htmlBlock:
            break
        }
    }

    private nonisolated static func footnoteIDs(in inlines: [Inline]) -> [String] {
        inlines.flatMap { inline -> [String] in
            switch inline {
            case .footnoteReference(let id, _, _): [id]
            case .emphasis(let c), .strong(let c), .strikethrough(let c): footnoteIDs(in: c)
            case .link(_, _, let c), .image(_, _, let c): footnoteIDs(in: c)
            default: []
            }
        }
    }

    private typealias Placement = (path: ArraySlice<BlockStep>, aside: Block)

    /// Puts each aside inside the deepest container that can hold one, and
    /// hands back the ones no container claimed for the caller to place after
    /// this block (§3.5).
    private nonisolated static func inject(_ block: Block, _ items: [Placement]) -> (Block, [Block]) {
        guard !items.isEmpty else { return (block, []) }
        let unclaimed = items.filter { $0.path.isEmpty }.map(\.aside)
        let descending = items.filter { !$0.path.isEmpty }

        switch block {
        case .blockQuote(let blocks, let lines):
            let (rebuilt, trailing) = injectChildren(blocks, descending)
            // At the end of the `<blockquote>` (§3.5).
            return (.blockQuote(blocks: rebuilt + trailing, lines: lines), unclaimed)

        case .callout(let kind, let title, let collapsed, let blocks, let lines):
            // A callout is a blockquote, so a reference in its title belongs
            // inside it too rather than after the whole thing (§3.5).
            let (rebuilt, trailing) = injectChildren(blocks, descending)
            return (.callout(kind: kind, title: title, collapsed: collapsed,
                             blocks: rebuilt + trailing + unclaimed, lines: lines), [])

        case .footnoteDefinition(let id, let number, let blocks, let lines):
            let (rebuilt, trailing) = injectChildren(blocks, descending)
            return (.footnoteDefinition(id: id, number: number,
                                        blocks: rebuilt + trailing, lines: lines), unclaimed)

        case .list(let ordered, let start, let tight, let items, let lines):
            var listItems = items
            var grouped: [Int: [Placement]] = [:]
            var stray: [Block] = []
            for item in descending {
                guard case .item(let index, let child) = item.path.first, index < listItems.count
                else { stray.append(item.aside); continue }
                let rest: [BlockStep] = [.child(child)] + item.path.dropFirst()
                grouped[index, default: []].append((rest[...], item.aside))
            }
            for index in grouped.keys.sorted() {
                let item = listItems[index]
                let (rebuilt, trailing) = injectChildren(item.blocks, grouped[index] ?? [])
                // At the end of the containing `<li>`: a bare `<aside>` between
                // two `<li>`s is not valid inside a list (§3.5).
                listItems[index] = ListItem(checkbox: item.checkbox, blocks: rebuilt + trailing)
            }
            return (.list(ordered: ordered, start: start, tight: tight,
                          items: listItems, lines: lines), unclaimed + stray)

        default:
            // A leaf: nothing below it can hold an aside.
            return (block, unclaimed + descending.map(\.aside))
        }
    }

    /// Distributes `items` — each keyed by a `.child` step — into `blocks`,
    /// returning whatever bubbled back up out of them.
    private nonisolated static func injectChildren(
        _ blocks: [Block], _ items: [Placement]
    ) -> ([Block], [Block]) {
        var out = blocks
        var grouped: [Int: [Placement]] = [:]
        var bubbled: [Block] = []
        for item in items {
            guard case .child(let index) = item.path.first, index < out.count
            else { bubbled.append(item.aside); continue }
            grouped[index, default: []].append((item.path.dropFirst(), item.aside))
        }
        // Ascending, so asides bubbling out of several children keep their
        // document order.
        for index in grouped.keys.sorted() {
            let (rebuilt, up) = inject(out[index], grouped[index] ?? [])
            out[index] = rebuilt
            bubbled += up
        }
        return (out, bubbled)
    }
}
