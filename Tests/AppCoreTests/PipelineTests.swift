import Testing
@testable import AppCore

@Suite("Markdown pipeline")
struct PipelineTests {
    private func html(_ source: String) -> String {
        MarkdownPipeline.render(source).html
    }

    /// Walks every block and inline for the filler byte.
    private func fillerCount(_ blocks: [Block]) -> Int {
        func inString(_ text: String) -> Int { text.utf8.filter { $0 == 0x11 }.count }
        func inInlines(_ inlines: [Inline]) -> Int {
            inlines.reduce(0) { total, inline in
                switch inline {
                case .text(let s), .code(let s), .mathInline(let s), .inlineHTML(let s):
                    total + inString(s)
                case .emphasis(let c), .strong(let c), .strikethrough(let c):
                    total + inInlines(c)
                case .link(let d, _, let c): total + inString(d) + inInlines(c)
                case .image(let d, _, let c): total + inString(d) + inInlines(c)
                case .wikiLink(let target, let label, _):
                    total + inString(target) + inString(label ?? "")
                case .footnoteReference(let id, _): total + inString(id)
                case .softBreak, .lineBreak: total
                }
            }
        }
        return blocks.reduce(0) { total, block in
            switch block {
            case .heading(_, let i, _), .paragraph(let i, _): total + inInlines(i)
            case .codeBlock(_, let code, _): total + inString(code)
            case .htmlBlock(let raw, _): total + inString(raw)
            case .mathDisplay(let tex, _): total + inString(tex)
            case .list(_, _, _, let items, _):
                total + items.reduce(0) { $0 + fillerCount($1.blocks) }
            case .table(_, let head, let rows, _):
                total + head.reduce(0) { $0 + inInlines($1) }
                      + rows.reduce(0) { sum, row in sum + row.reduce(0) { $0 + inInlines($1) } }
            case .blockQuote(let blocks, _), .callout(_, _, _, let blocks, _),
                 .footnoteDefinition(_, let blocks, _):
                total + fillerCount(blocks)
            case .thematicBreak: total
            }
        }
    }

    @Test("Headings, emphasis and paragraphs render")
    func commonMark() {
        let out = html("# Title\n\nSome **bold** and *italic* text.\n")
        #expect(out.contains("<h1 data-src-line=\"1\" data-src-end=\"1\">Title</h1>"))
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
        let out = html("- [x] done\n\n- [ ] todo\n")
        #expect(out.contains(
            "<p data-src-line=\"1\" data-src-end=\"1\"><input type=\"checkbox\" checked disabled> done</p>"
        ))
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
        #expect(result.html.contains("<h1 data-src-line=\"5\" data-src-end=\"5\">Body</h1>"))
    }

    // MARK: - Callouts (§3.3)

    @Test("A recognised callout type becomes a callout, not a blockquote")
    func calloutRecognised() {
        let out = html("> [!NOTE] Worth knowing\n> Body text.\n")
        #expect(out.contains("class=\"callout callout-note\""))
        #expect(out.contains("<summary>Worth knowing</summary>"))
        #expect(out.contains("Body text."))
        #expect(!out.contains("<blockquote"))
    }

    @Test("An untitled callout falls back to its kind as the heading")
    func calloutUntitled() {
        let out = html("> [!warning]\n> Careful.\n")
        #expect(out.contains("callout-warning"))
        #expect(out.contains("<summary>Warning</summary>"))
    }

    @Test("A collapse marker sets the details state")
    func calloutCollapsed() {
        #expect(html("> [!TIP]- Hidden\n> Body.\n").contains("<details><summary>"))
        #expect(html("> [!TIP]+ Shown\n> Body.\n").contains("<details open>"))
    }

    /// The syntax degrades to a plain blockquote everywhere else, so an
    /// unrecognised type must not be swallowed.
    @Test("An unrecognised type stays a blockquote with its text intact")
    func calloutUnknownKind() {
        let out = html("> [!NONSENSE] Title\n> Body.\n")
        #expect(out.contains("<blockquote"))
        #expect(out.contains("[!NONSENSE]"))
        #expect(!out.contains("callout"))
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

    /// SPEC 3.4: display maths is a block, not an inline. M2's KaTeX needs the
    /// distinction to typeset in display style.
    @Test("Display maths alone in its paragraph becomes a block")
    func displayMathsIsABlock() {
        #expect(html("$$E=mc^2$$\n").contains("<div class=\"math-display\" data-src-line=\"1\" data-src-end=\"1\">E=mc^2</div>"))

        // …and spanning lines, with the range the record carries.
        let multiline = html("Before\n\n$$\n\\sum_{i=0}^n i\n$$\n\nAfter\n")
        #expect(multiline.contains("<div class=\"math-display\" data-src-line=\"3\" data-src-end=\"5\">\\sum_{i=0}^n i</div>"))
        #expect(!multiline.contains("$$"))

        // A display span mid-sentence stays inline.
        #expect(html("Nearly $$x$$ inline.\n").contains("<span class=\"math-inline\">x</span>"))
    }

    /// SPEC 3.3: swift-markdown exposes no looseness flag, and the child count
    /// answers the wrong question — it is wrong in both directions.
    @Test("List tightness comes from the source, not the child count")
    func listTightness() {
        #expect(html("- a\n  - b\n").contains("class=\"tight\""))
        #expect(!html("- a\n  - b\n").contains("<p"))

        let loose = html("- a\n\n- b\n")
        #expect(!loose.contains("class=\"tight\""))
        #expect(loose.contains("<li><p data-src-line=\"1\" data-src-end=\"1\">a</p></li>"))

        // A blank line *after* the list does not make it loose.
        #expect(html("- a\n- b\n\nPara\n").contains("class=\"tight\""))
    }

    /// SPEC 3.1/3.3: the definition is parsed as its own sub-document and every
    /// line in it rebased by the origin line, then emitted at its `afterBlock`
    /// position. Placement modes are M2; the aside existing at all is M1.
    @Test("A footnote definition renders as an aside after the referring block")
    func footnoteDefinitions() {
        let out = html("Ref[^a]\n\nAfter.\n\n[^a]: The **body** text.\n")
        #expect(out.contains("<a href=\"#fn-a\" id=\"fnref-a\">1</a>"))
        // The aside carries no `id`: §3.5 shows the definition inline, in a
        // trailing section, or in the margin, and only the copy on screen may
        // own `fn-a`. The bridge assigns it after placement.
        #expect(out.contains("<aside class=\"footnote\" data-footnote=\"a\""))
        #expect(!out.contains("id=\"fn-a\""))
        #expect(out.contains("The <strong>body</strong> text."))

        // The aside sits directly after the block that referred to it.
        let asideAt = out.range(of: "<aside")!.lowerBound
        #expect(out.range(of: "After.")!.lowerBound > asideAt)
    }

    @Test("A multi-paragraph footnote body keeps both paragraphs, rebased")
    func multiParagraphFootnote() {
        let result = MarkdownPipeline.render(
            "Ref[^a]\n\n[^a]: First para.\n\n    Second para with $x$.\n"
        )
        #expect(result.html.contains("First para."))
        #expect(result.html.contains("<span class=\"math-inline\">x</span>"))
        // §3.3: body lines are rebased by the definition's origin line, so the
        // anchor array §7.1 builds stays monotonic.
        #expect(result.html.contains("<p data-src-line=\"3\" data-src-end=\"3\">First para.</p>"))
        #expect(result.html.contains("<p data-src-line=\"5\" data-src-end=\"5\">Second para"))
    }

    /// SPEC 13: any filler byte reaching §3.4 is a recovery bug, so the tree
    /// and the HTML are both walked for one.
    @Test("No placeholder ever survives into the render tree or the HTML")
    func noFillerSurvives() {
        let fixtures = [
            "para\n\n    code $STOLEN$ here\n\nreal $WANTED$ text\n",
            "[x]: http://e.com/$a$/z\n\nSee [x] and $y$.\n",
            "---\n\nA paragraph that must not vanish.\n\n---\n\nMore $t$ text.\n",
            "<kbd>k</kbd> and $a$\nmore $b$ here\n",
            "before \u{11} after and $x$\n",
            "$a$$b$ and [[W]][[X]] and [^a]\n\n[^a]: note $n$\n",
            "```\n$x$\n```\n\n$y$ after a fence\n",
            "| a | b |\n|---|---|\n| $a|b$ | $y$ |\n",
            "$$\n\\int_0^1 x\n$$\n\ntrailing $z$\n",
        ]
        for fixture in fixtures {
            let result = MarkdownPipeline.render(fixture)
            #expect(!result.html.utf8.contains(0x11), "filler in HTML for \(fixture.debugDescription)")
            #expect(
                fillerCount(result.tree) == 0,
                "filler in the render tree for \(fixture.debugDescription)"
            )
        }
    }

    /// The one the review verified: a stranded span used to shift every later
    /// span onto the wrong payload for the rest of the document.
    @Test("A span the parser swallowed does not misplace the next one")
    func strandedSpansDoNotShift() {
        let out = html("para\n\n    code $STOLEN$ here\n\nreal $WANTED$ text\n")
        #expect(out.contains("<code>code $STOLEN$ here\n</code>"))
        #expect(out.contains("<span class=\"math-inline\">WANTED</span>"))
    }

    /// SPEC 13: two adjacent spans must be recovered by position, not by
    /// counting filler runs — they are indistinguishable by run alone.
    @Test("Adjacent spans are recovered in order")
    func adjacentSpans() {
        let out = html("$a$$b$ and [[W]][[X]] here.\n")
        #expect(out.contains(
            "<span class=\"math-inline\">a</span><span class=\"math-inline\">b</span>"
        ))
        #expect(out.contains("data-target=\"W\">W</a><a class=\"wikilink broken\" data-target=\"X\">X</a>"))
    }

    /// SPEC 13: `&dollar;` decodes to `$` inside `Text.string`, so scanning the
    /// decoded string for delimiters would take the wrong span.
    @Test("An escaped dollar beside real maths is left alone")
    func escapedDollarBesideMaths() {
        let out = html("&dollar;9 and \\$5 and $x^2$ real.\n")
        #expect(out.contains("<span class=\"math-inline\">x^2</span>"))
        #expect(out.contains("$9 and $5 and"))
    }

    @Test("Unclosed delimiters render literally")
    func unclosedDelimiters() {
        let out = html("an unclosed $x and [[y and \\(z end\n")
        #expect(out.contains("$x"))
        #expect(out.contains("[[y"))
        #expect(!out.contains("math-inline"))
        #expect(!out.contains("wikilink"))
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
    ///
    /// The race is forced. Without the injected delay both renders return
    /// immediately and the newer one lands last on its own, so the assertion
    /// holds with the generation guard deleted — the test proves nothing.
    @Test("A superseded render is dropped, and the newest one wins")
    func staleGenerationDropped() async {
        let document = Document(file: TextFile(text: "# One\n"))
        let tab = TabModel(document: document)
        let gate = Gate()
        tab.renderDelay = { generation in
            if generation == 1 { await gate.wait() }
        }

        tab.scheduleRender(debounce: .zero)
        let stale = tab.renderGeneration

        document.replaceText("# Two\n")
        tab.scheduleRender(debounce: .zero)

        #expect(tab.renderGeneration > stale)
        #expect(!tab.isCurrent(generation: stale))
        #expect(tab.isCurrent(generation: tab.renderGeneration))

        // The newer render lands first…
        #expect(await waitForRender(tab, containing: "Two"))
        // …and only then is the older one allowed to finish.
        await gate.open()
        for _ in 0..<40 where tab.rendered?.html.contains("One") == false {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(tab.rendered?.html.contains("Two") == true, "the stale render must be dropped")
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

/// Holds a render until the test lets it through. A cancelled `Task.sleep`
/// returns immediately, which is exactly what the ordering test must not do.
private actor Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false

    func wait() async {
        if opened { return }
        await withCheckedContinuation { self.continuation = $0 }
    }

    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}
