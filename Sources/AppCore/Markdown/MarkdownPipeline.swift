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

        var lowering = Lowering(spans: pre.inlineSpans, definitions: pre.footnoteDefinitions)
        let blocks = lowering.lower(document)

        let renderer = HTMLRenderer()
        let rendered = renderer.render(blocks)

        return RenderResult(
            html: rendered.map(\.html).joined(),
            blocks: rendered,
            frontMatter: pre.frontMatter,
            warnings: lowering.warnings
        )
    }
}
