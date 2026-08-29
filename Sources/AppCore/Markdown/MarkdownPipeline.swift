import Foundation
import Markdown

/// Source to HTML, off the main actor.
///
/// The AST is built, used and discarded inside one `nonisolated` function:
/// `Document` and every `Markup` type are non-Sendable under Swift 6, so no
/// node may cross an actor boundary (§3.6). Only `RenderResult` comes back.
public enum MarkdownPipeline {
    public nonisolated static func render(_ source: String) -> RenderResult {
        let pre = Preprocessor.run(source)

        // `.disableSmartOpts` is not optional: cmark's SMART is ON by default
        // and would turn straight quotes, `--` and `...` into typographic forms
        // before anything else ran — silently rewriting the author's text on
        // export, and making §6's whole flow invisible (§3.2).
        let document = Markdown.Document(parsing: pre.text, options: .disableSmartOpts)

        var lowering = Lowering(pre)
        var blocks = lowering.lower(document)
        var warnings = lowering.warnings

        blocks = withFootnotes(blocks, lowering: lowering, pre: pre, warnings: &warnings)

        let renderer = HTMLRenderer()
        let rendered = renderer.render(blocks)

        return RenderResult(
            html: rendered.map(\.html).joined(),
            blocks: rendered,
            tree: blocks,
            frontMatter: pre.frontMatter,
            warnings: warnings
        )
    }

    /// §3.1 step 2 parses each definition body as its own sub-document; §3.3
    /// rebases every line in it by the definition's origin line, so the anchor
    /// array §7.1 builds stays monotonic. The aside is emitted at its
    /// `afterBlock` position — directly after the block holding the first
    /// reference — which is where M2's other two placement modes hoist from.
    private nonisolated static func withFootnotes(
        _ blocks: [Block],
        lowering: Lowering,
        pre: PreprocessResult,
        warnings: inout [String]
    ) -> [Block] {
        guard !lowering.footnotePositions.isEmpty else { return blocks }

        var numbers = lowering.footnoteNumbers
        var bodies: [String: [Block]] = [:]
        for definition in pre.footnoteDefinitions where numbers[definition.id] != nil {
            let sub = Preprocessor.run(definition.body)
            let subDocument = Markdown.Document(parsing: sub.text, options: .disableSmartOpts)
            var subLowering = Lowering(
                sub,
                definitions: pre.footnoteDefinitions,
                lineOffset: definition.originLine - 1,
                footnoteNumbers: numbers
            )
            bodies[definition.id] = subLowering.lower(subDocument)
            numbers = subLowering.footnoteNumbers
            warnings += subLowering.warnings
        }

        var out = blocks
        // Back to front, so an index computed against the original array stays
        // valid; two notes in one block keep their reference order.
        for (index, id) in lowering.footnotePositions.reversed() {
            guard let body = bodies[id],
                  let definition = pre.footnoteDefinitions.first(where: { $0.id == id })
            else { continue }
            let end = body.last?.lines.end ?? definition.originLine
            out.insert(
                .footnoteDefinition(
                    id: id, blocks: body, lines: LineSpan(definition.originLine, end)
                ),
                at: min(index + 1, out.count)
            )
        }
        return out
    }
}
