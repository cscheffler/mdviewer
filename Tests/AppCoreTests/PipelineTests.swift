import Foundation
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
                case .footnoteReference(let id, _, _): total + inString(id)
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
            case .blockQuote(let blocks, _), .footnoteDefinition(_, _, let blocks, _):
                total + fillerCount(blocks)
            case .callout(_, let title, _, let blocks, _):
                total + inInlines(title ?? []) + fillerCount(blocks)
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

    /// §7.1 interpolates over a block's *extent*, and the front-matter box is
    /// the one block whose span the AST cannot supply. Claiming `data-src-end="1"`
    /// for a block that occupies the whole of the front matter drove the preview
    /// past the metadata and into the first heading while the source pane was
    /// still scrolling through the keys.
    @Test("The front-matter block spans the front matter, not one line")
    func frontMatterExtent() {
        let source = "---\ntitle: Hi\nauthor: Carl\ntags: a, b\n---\n\n# Body\n"
        let shown = MarkdownPipeline.render(source, options: RenderOptions(showFrontMatter: true))
        let block = shown.blocks.first
        #expect(block?.line == 1)
        #expect(block?.html.contains("data-src-line=\"1\" data-src-end=\"5\"") == true,
                "\(block?.html ?? "no block")")
        #expect(Preprocessor.run(source).frontMatterEnd == 5)
        // No front matter is no extent to claim.
        #expect(Preprocessor.run("# Body\n").frontMatterEnd == 0)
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

    /// SPEC 3.3: the title is everything up to the first soft break. Taking
    /// only the leading `.text` truncated it at the first markup and quietly
    /// relocated the rest into the prose.
    @Test("A callout title keeps its markup instead of being cut at the first span")
    func calloutTitleKeepsMarkup() {
        let out = html("> [!TIP] A *fancy* title\n> Body text.\n")
        #expect(out.contains("<summary>A <em>fancy</em> title</summary>"))

        // …and none of it was demoted into the body.
        let summaryEnd = out.range(of: "</summary>")!.upperBound
        let body = String(out[summaryEnd...])
        #expect(!body.contains("fancy"))
        #expect(!body.contains("title"))
        #expect(body.contains("Body text."))
    }

    /// A trailing space before the markup belongs to the title; trimming it
    /// glued "A" onto the emphasis.
    @Test("A callout title that is only markup still renders")
    func calloutTitleAllMarkup() {
        #expect(html("> [!NOTE] `code`\n> Body.\n").contains("<summary><code>code</code></summary>"))
        #expect(html("> [!NOTE] plain\n> Body.\n").contains("<summary>plain</summary>"))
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
        #expect(out.contains("<a href=\"#fn-a\" id=\"fnref-a\" data-footnote-ref=\"a\">1</a>"))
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

    /// SPEC 3.5/10: `fnref-<id>-2` for a note named `a` is the same string as
    /// the first citation of a note named `a-2`, so this exact document emitted
    /// the id twice. Two elements sharing one id is invalid HTML, and it
    /// reaches the export, where a back-link then returns to the wrong
    /// citation.
    @Test("A note named like a repeat citation gets its own reference id")
    func referenceIDsNeverCollide() {
        let out = html("A[^a] B[^a] C[^a-2]\n\n[^a]: one.\n[^a-2]: two.\n")
        let ids = out.components(separatedBy: " id=\"").dropFirst().map { String($0.prefix { $0 != "\"" }) }
        #expect(ids.count == 3)
        #expect(Set(ids).count == ids.count, "duplicate ids in one document: \(ids)")
        // The first citation of each note keeps the id anything else links to.
        #expect(ids.contains("fnref-a"))
        #expect(ids.contains("fnref-a-2"))
    }

    /// SPEC 3.5: `endOfDocument` numbers its notes from the `<ol>` it builds,
    /// so the other two modes had nothing at all — with several notes under one
    /// block, no way to tell which body belonged to which superscript.
    @Test("Every aside carries its own number, for the modes with no list")
    func asidesCarryTheirNumber() {
        let out = html("One[^a] two[^b].\n\n[^a]: First.\n[^b]: Second.\n")
        #expect(out.contains("data-footnote=\"a\" data-footnote-number=\"1\""))
        #expect(out.contains("data-footnote=\"b\" data-footnote-number=\"2\""))
        // The number is the note's, by first reference — not the order the
        // definitions happen to be written in (§3.3).
        let reversed = html("One[^b] two[^a].\n\n[^a]: First.\n[^b]: Second.\n")
        #expect(reversed.contains("data-footnote=\"b\" data-footnote-number=\"1\""))
        #expect(reversed.contains("data-footnote=\"a\" data-footnote-number=\"2\""))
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

    // MARK: - Footnote placement (§3.5)

    /// SPEC 3.5: an aside cannot sit between two `<li>`s, so a reference in a
    /// list item places at the end of that item. Every aside used to be
    /// inserted at top-level index + 1, which put it after the whole list —
    /// `li aside.footnote` matched nothing.
    @Test("A note referenced from a list item is placed inside that item")
    func footnoteInListItem() {
        let out = html("- one\n- two[^a]\n- three\n\n[^a]: Body.\n")
        let item = try! #require(out.range(of: "two"))
        let aside = try! #require(out.range(of: "<aside"))
        let closeItem = try! #require(out.range(of: "</li>", range: aside.upperBound..<out.endIndex))
        #expect(aside.lowerBound > item.lowerBound)
        // Inside the item: the next `</li>` closes it, and the list closes
        // after that.
        #expect(out.range(of: "</ul>")!.lowerBound > closeItem.lowerBound)
        #expect(!out.contains("</ul><aside"))
    }

    /// SPEC 3.5: at the *end* of the blockquote, not after it.
    @Test("A note referenced from a blockquote is placed at the end of it")
    func footnoteInBlockQuote() {
        let out = html("> quoted[^a]\n\nAfter.\n\n[^a]: Body.\n")
        let aside = try! #require(out.range(of: "<aside"))
        #expect(out.range(of: "</blockquote>")!.lowerBound > aside.lowerBound)
    }

    /// …and the same for a callout, which is a blockquote (§3.3).
    @Test("A note referenced from a callout is placed inside the callout")
    func footnoteInCallout() {
        let out = html("> [!NOTE] Title\n> quoted[^a]\n\n[^a]: Body.\n")
        let aside = try! #require(out.range(of: "<aside"))
        #expect(out.range(of: "</details>")!.lowerBound > aside.lowerBound)
    }

    /// SPEC 3.5: an `<aside>` cannot sit between `<tr>`s, so a table is the one
    /// container a reference escapes from entirely.
    @Test("A note referenced from a table is placed after the whole table")
    func footnoteInTable() {
        let out = html("| a | b |\n|---|---|\n| x[^a] | y |\n\n[^a]: Body.\n")
        #expect(out.contains("</table><aside"))
    }

    /// SPEC 3.5: two citations, two anchors, two back-links. One shared
    /// `fnref-a` is invalid HTML and sends the reader to the wrong place.
    @Test("A note cited twice gets one anchor per citation")
    func footnoteCitedTwice() {
        let out = html("First[^a] and second[^a].\n\n[^a]: Body.\n")
        #expect(out.contains("id=\"fnref-a\" data-footnote-ref=\"a\""))
        #expect(out.contains("id=\"fnref-a-2\" data-footnote-ref=\"a\""))
        // Both citations carry the same number, and only one aside is emitted.
        #expect(out.components(separatedBy: "class=\"footnote-ref\"").count == 3)
        #expect(out.components(separatedBy: "<aside").count == 2)
    }

    /// SPEC 3.3: a note first referenced only inside another note's body still
    /// needs an aside; the sub-lowering's positions used to be discarded, so it
    /// got a number and a live link that pointed at nothing.
    @Test("A note referenced only from another note's body still gets an aside")
    func nestedFootnote() {
        let out = html("Ref[^a]\n\n[^a]: Outer, see [^b].\n[^b]: Inner body.\n")
        #expect(out.contains("data-footnote=\"a\""))
        #expect(out.contains("data-footnote=\"b\""))
        #expect(out.contains("Inner body."))
        // The inner note lands inside the note that cites it.
        let inner = try! #require(out.range(of: "data-footnote=\"b\""))
        #expect(out.range(of: "</aside></aside>")!.lowerBound > inner.lowerBound)
    }

    /// A body that cites itself must not loop the fixed-point pass.
    @Test("A self-referencing note terminates")
    func selfReferencingFootnote() {
        let out = html("Ref[^a]\n\n[^a]: See [^a] again.\n")
        #expect(out.components(separatedBy: "<aside").count == 2)
    }

    /// SPEC 3.4/7.1 and SPEC 13: the anchor sequence must never run backwards.
    /// Each aside used to carry its *definition's* line, which normally sits at
    /// the foot of the file, so an ordinary two-note document produced
    /// [1, 5, 3, 6].
    @Test("Block lines never run backwards on a footnote-heavy document")
    func anchorMonotonicity() {
        let result = MarkdownPipeline.render(
            "Para one[^a]\n\nPara two[^b]\n\n[^a]: A body\n[^b]: B body\n"
        )
        let lines = result.blocks.map(\.line)
        #expect(lines == [1, 1, 3, 3])
        #expect(zip(lines, lines.dropFirst()).allSatisfy { $0 <= $1 })

        // The definition's real line is kept, just not as the anchor (§3.4).
        #expect(result.html.contains("data-footnote-line=\"5\""))
        #expect(result.html.contains("data-footnote-line=\"6\""))
    }

    // MARK: - Destinations (§3.4/§4.1)

    /// SPEC 3.4: nothing produced a `mdviewer://doc` URL, so `![](pic.png)`
    /// resolved against the shell's origin and 404'd inside the app bundle.
    @Test("Relative images and links resolve against the document's directory")
    func relativeDestinations() {
        let out = html("![alt](pic.png)\n\n[text](notes/other.md)\n")
        #expect(out.contains("src=\"mdviewer://doc/pic.png\""))
        #expect(out.contains("href=\"mdviewer://doc/notes/other.md\""))
    }

    @Test("Absolute, schemed and in-page destinations are left to resolve themselves")
    func otherDestinations() {
        #expect(html("[x](https://example.com/a)\n").contains("href=\"https://example.com/a\""))
        #expect(html("[x](mailto:a@b.c)\n").contains("href=\"mailto:a@b.c\""))
        #expect(html("[x](#anchor)\n").contains("href=\"#anchor\""))
        // §4.1's third host: an absolute path is the author's own, not a
        // relative reference climbing out of the doc root.
        #expect(html("![](/Users/x/pic.png)\n").contains("src=\"mdviewer://file/Users/x/pic.png\""))
        #expect(html("![](file:///Users/x/pic.png)\n").contains("src=\"mdviewer://file/Users/x/pic.png\""))
        // A space is the one thing authors leave unencoded.
        #expect(html("![](<my pic.png>)\n").contains("src=\"mdviewer://doc/my%20pic.png\""))
    }

    /// SPEC 4.1/4.4: §3.3 preserves a document's raw HTML, and the CSP has no
    /// say over a meta refresh — it navigates with no script and no click
    /// behind it, which is one `NSWorkspace.open` away from a markdown file
    /// opening any URL in the user's browser.
    @Test("A meta refresh never reaches the page")
    func metaRefreshIsDropped() {
        let block = html("<meta http-equiv=\"refresh\" content=\"0; url=https://example.com/pwned\">\n")
        #expect(!block.lowercased().contains("http-equiv"))
        #expect(!block.contains("example.com"))

        let inline = html("Text with <meta http-equiv=REFRESH content='0;url=https://evil.test/'> in it.\n")
        #expect(!inline.lowercased().contains("http-equiv"))
        #expect(!inline.contains("evil.test"))
        #expect(inline.contains("Text with"), "only the tag goes")

        // Every other raw tag is still the author's to write (§3.3).
        #expect(html("<meta charset=\"utf-8\">\n").contains("<meta charset=\"utf-8\">"))
        #expect(html("Text <metadata x> here.\n").contains("<metadata x>"))
    }

    // MARK: - Depth (§3.3, §3.6)

    /// How deep the render tree goes. Safe to recurse on precisely because the
    /// thing under test bounds it.
    private func depth(of blocks: [Block]) -> Int {
        blocks.reduce(0) { deepest, block in
            let below: Int = switch block {
            case .blockQuote(let children, _), .callout(_, _, _, let children, _),
                 .footnoteDefinition(_, _, let children, _):
                depth(of: children)
            case .list(_, _, _, let items, _):
                items.reduce(0) { max($0, depth(of: $1.blocks)) }
            default:
                0
            }
            return max(deepest, below + 1)
        }
    }

    /// A 2 KB file of legal markdown killed the app outright, and then killed
    /// it again on every relaunch, because §9.3 restored the tab that had done
    /// it. The render runs on a `Task.detached` (§3.6) whose stack is 536 KB
    /// against the main thread's 8 MB; measured on the release build,
    /// `"> " × 960` died on SIGBUS and a 600-deep list died with it.
    ///
    /// Asserted as a *bound* rather than by rendering something deep enough to
    /// crash: a stack overflow takes the whole test process with it, and a test
    /// that cannot fail without also cancelling the run is not much of a test.
    /// 1,000 levels is deep enough to make the bound meaningful and shallow
    /// enough to survive the main thread's stack while it is being measured.
    @Test("Nesting is bounded, and what is past the bound is kept")
    func deepNestingIsBounded() {
        let inner = "the innermost line of all"
        let result = MarkdownPipeline.render(String(repeating: "> ", count: 1000) + inner + "\n")

        #expect(depth(of: result.tree) <= Lowering.maximumDepth + 2,
                "the tree went \(depth(of: result.tree)) deep")
        // Not merely bounded: the author's text is still there, as source.
        #expect(result.html.contains(inner), "the content past the cap was dropped")
        #expect(result.warnings.contains { $0.contains("Nesting deeper") })
    }

    /// The other shape of the same crash, and the one the reviewer reproduced:
    /// an indented list. Every item has to survive, at every level.
    @Test("A list nested past the cap keeps every item")
    func deepListKeepsItsItems() {
        let source = (0..<300).map { String(repeating: " ", count: $0 * 2) + "- item \($0)" }
            .joined(separator: "\n") + "\n"
        let result = MarkdownPipeline.render(source)

        #expect(depth(of: result.tree) <= Lowering.maximumDepth + 2)
        for item in ["item 0", "item 40", "item 299"] {
            #expect(result.html.contains(item), "\(item) was lost")
        }
    }

    /// The bound has to hold where the crash actually happened — on the
    /// cooperative pool, not the main thread (§3.6). This is `scheduleRender`'s
    /// own shape, and without the cap it does not fail: it kills the process.
    @Test("A deeply nested document renders on the render task's own stack")
    func deepNestingSurvivesOffMainActor() async {
        let source = String(repeating: "> ", count: 1000) + "text\n"
        let result = await Task.detached(priority: .userInitiated) {
            MarkdownPipeline.render(source)
        }.value
        #expect(!result.blocks.isEmpty)
    }

    /// §3.5 nests a note's aside inside the block citing it, so notes that cite
    /// each other in a chain nest one level per link — the same crash by a
    /// different door, at 1,500 links in a 72 KB file.
    @Test("Footnotes chained past the cap are placed at the end, not lost")
    func chainedFootnotesArePlacedFlat() {
        var source = "Start[^0]\n\n"
        for i in 0..<200 { source += "[^\(i)]: note \(i) continues in [^\(i + 1)]\n\n" }
        source += "[^200]: the last note\n"
        let result = MarkdownPipeline.render(source)

        #expect(depth(of: result.tree) <= Lowering.maximumDepth + 2,
                "the tree went \(depth(of: result.tree)) deep")
        #expect(result.html.contains("the last note"), "the tail of the chain was dropped")
        #expect(result.html.contains("note 100 continues in"))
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

    /// SPEC 3.4: a recognised `title` key sets the tab label. The preprocessor
    /// has always parsed it and `RenderResult` has always carried it; nothing
    /// read it, so a document that named itself was still shown as its filename.
    @Test("Front matter's title names the tab, and the filename stays for the tooltip")
    func frontMatterTitleNamesTheTab() async {
        let tab = TabModel(document: Document(
            file: TextFile(text: "---\ntitle: Field Notes\n---\n\n# Body\n"),
            url: URL(fileURLWithPath: "/tmp/notes.md")
        ))
        #expect(tab.title == "notes.md", "before the first render there is nothing else to go on")

        tab.scheduleRender(debounce: .zero)
        #expect(await waitForRender(tab, containing: "Body"))

        #expect(tab.title == "Field Notes")
        #expect(tab.fileName == "notes.md")
    }

    @Test("A document with no usable title keeps its filename")
    func noTitleKeepsTheFilename() async {
        for source in ["# Body\n", "---\ntitle:\n---\n\n# Body\n", "---\nauthor: C\n---\n\n# Body\n"] {
            let tab = TabModel(document: Document(
                file: TextFile(text: source), url: URL(fileURLWithPath: "/tmp/notes.md")
            ))
            tab.scheduleRender(debounce: .zero)
            #expect(await waitForRender(tab, containing: "Body"))
            #expect(tab.title == "notes.md", "\(source) is not a title")
        }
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
