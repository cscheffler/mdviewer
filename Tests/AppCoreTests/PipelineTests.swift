import Testing
@testable import AppCore

@Suite("Markdown pipeline")
struct PipelineTests {
    private func html(_ source: String) -> String {
        MarkdownPipeline.render(source).html
    }

    @Test("Headings, emphasis and paragraphs render")
    func commonMark() {
        let out = html("# Title\n\nSome **bold** and *italic* text.\n")
        #expect(out.contains("<h1 data-src-line=\"1\">Title</h1>"))
        #expect(out.contains("<strong>bold</strong>"))
        #expect(out.contains("<em>italic</em>"))
    }

    @Test("Tables render with alignment")
    func tables() {
        let out = html("| a | b |\n|:--|--:|\n| 1 | 2 |\n")
        #expect(out.contains("<table"))
        #expect(out.contains("<th style=\"text-align:left\">a</th>"))
        #expect(out.contains("<th style=\"text-align:right\">b</th>"))
        #expect(out.contains("<td style=\"text-align:left\">1</td>"))
    }

    @Test("Strikethrough renders")
    func strikethrough() {
        #expect(html("~~gone~~\n").contains("<del>gone</del>"))
    }

    @Test("Task lists render as checkboxes")
    func taskLists() {
        let out = html("- [ ] todo\n- [x] done\n")
        #expect(out.contains("<input type=\"checkbox\" disabled> todo"))
        #expect(out.contains("<input type=\"checkbox\" checked disabled> done"))
    }

    /// A loose list wraps items in `<p>`; a checkbox emitted outside that block
    /// renders on its own line above the text.
    @Test("Task checkboxes sit inside the paragraph in a loose list too")
    func looseTaskLists() {
        let out = html("- [x] done\n- [ ] todo\n- has a child\n  - nested\n")
        #expect(out.contains("<p data-src-line=\"1\"><input type=\"checkbox\" checked disabled> done</p>"))
        #expect(!out.contains("checked disabled> <p"))
    }

    @Test("Fenced code keeps its language and is escaped")
    func codeBlocks() {
        let out = html("```swift\nlet x = \"<b>\"\n```\n")
        #expect(out.contains("<code class=\"language-swift\">"))
        #expect(out.contains("&lt;b&gt;"))
    }

    /// SPEC 3.2: cmark's SMART option is on by default and would rewrite the
    /// author's punctuation before anything else ran.
    @Test("Straight quotes, dashes and ellipses survive into the HTML")
    func smartPunctuationDisabled() {
        let out = html("He said \"hello\" -- really --- ok...\n")
        #expect(out.contains("&quot;hello&quot;"))
        #expect(out.contains("--"))
        #expect(out.contains("..."))
        #expect(!out.contains("\u{201C}"))   // no curly quote
        #expect(!out.contains("\u{2014}"))   // no em dash
        #expect(!out.contains("\u{2026}"))   // no ellipsis
    }

    @Test("Every top-level block carries data-src-line")
    func blocksCarryLines() {
        let result = MarkdownPipeline.render("# One\n\nTwo\n\n- three\n")
        #expect(result.blocks.map(\.line) == [1, 3, 5])
        #expect(result.blocks.allSatisfy { $0.html.contains("data-src-line") })
    }

    @Test("Front matter is captured and never rendered as content")
    func frontMatter() {
        let result = MarkdownPipeline.render("---\ntitle: Hi\n---\n\n# Body\n")
        #expect(result.frontMatter.first?.key == "title")
        #expect(!result.html.contains("<hr"))
        #expect(!result.html.contains("Hi"))
        #expect(result.html.contains("<h1 data-src-line=\"5\">Body</h1>"))
    }

    @Test("Maths and wiki-links survive as their own nodes")
    func inlineExtensions() {
        let out = html("Let $x^2$ be [[Target|label]].\n")
        #expect(out.contains("<span class=\"math-inline\">x^2</span>"))
        #expect(out.contains("data-target=\"Target\">label</a>"))
    }

    @Test("A footnote reference without a definition renders literally and warns")
    func danglingFootnote() {
        let result = MarkdownPipeline.render("Text.[^missing]\n")
        #expect(result.html.contains("[^missing]"))
        #expect(result.warnings.count == 1)
    }

    /// SPEC 4.2: identity is the content hash, never the line — otherwise
    /// pressing Return re-keys every block below the caret.
    @Test("Inserting a line at the top changes no block's key")
    func morphKeysSurviveLineInsertion() {
        let body = (1...200).map { "Paragraph \($0).\n\n" }.joined()
        let before = MarkdownPipeline.render(body).blocks
        let after = MarkdownPipeline.render("\n" + body).blocks

        #expect(before.count == 200)
        #expect(before.map(\.key) == after.map(\.key), "content hashes must not depend on line numbers")
        #expect(before.map(\.line) != after.map(\.line), "lines should have shifted")
    }
}

@MainActor
@Suite("Render scheduling")
struct RenderSchedulingTests {
    private func waitForRender(_ tab: TabModel, containing needle: String) async -> Bool {
        for _ in 0..<200 {
            if tab.rendered?.html.contains(needle) == true { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// SPEC 3.6: a slow render of an older revision must not land after a fast
    /// render of a newer one and morph the DOM backwards.
    @Test("A superseded render is dropped, and the newest one wins")
    func staleGenerationDropped() async {
        let document = Document(file: TextFile(text: "# One\n"))
        let tab = TabModel(document: document)

        tab.scheduleRender(debounce: .zero)
        let stale = tab.renderGeneration

        document.replaceText("# Two\n")
        tab.scheduleRender(debounce: .zero)

        #expect(tab.renderGeneration > stale)
        #expect(!tab.isCurrent(generation: stale))
        #expect(tab.isCurrent(generation: tab.renderGeneration))

        #expect(await waitForRender(tab, containing: "Two"))
        #expect(tab.rendered?.html.contains("One") == false)
    }

    @Test("Rendering runs off the main actor and returns a Sendable result")
    func rendersOffMainActor() async {
        let tab = TabModel(document: Document(file: TextFile(text: "# Hello\n\nBody.\n")))
        tab.scheduleRender(debounce: .zero)
        #expect(await waitForRender(tab, containing: "Hello"))
        #expect(tab.rendered?.blocks.count == 2)
    }
}
