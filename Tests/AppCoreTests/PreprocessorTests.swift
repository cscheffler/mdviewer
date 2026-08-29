import Markdown
import Testing
@testable import AppCore

@Suite("Preprocessor offset preservation")
struct PreprocessorTests {
    /// The invariant everything downstream rests on (§3.1): the text handed to
    /// the parser is aligned with the original line-for-line AND
    /// column-for-column, where columns are UTF-8 bytes.
    ///
    /// Both documents are walked and every node's range compared. Comparing
    /// per-line byte lengths instead is not the invariant §13 asks for: a line
    /// wrongly blanked has the same shape as one deliberately blanked, so that
    /// check accepts exactly the bug it exists to catch.
    private func assertOffsetsPreserved(
        _ source: String,
        _ comment: Comment? = nil,
        sourceLocation: Testing.SourceLocation = #_sourceLocation
    ) {
        let processed = Preprocessor.run(source).text
        #expect(
            nodeRanges(of: processed) == nodeRanges(of: source),
            comment,
            sourceLocation: sourceLocation
        )
    }

    /// Every node's type and reported range, in document order.
    private func nodeRanges(of text: String) -> [String] {
        var out: [String] = []
        func walk(_ markup: Markup) {
            let range = markup.range.map {
                "\($0.lowerBound.line):\($0.lowerBound.column)-\($0.upperBound.line):\($0.upperBound.column)"
            } ?? "nil"
            out.append("\(type(of: markup)) \(range)")
            for child in markup.children { walk(child) }
        }
        for child in Document(parsing: text, options: .disableSmartOpts).children { walk(child) }
        return out
    }

    /// For whole-line extractions the two documents *cannot* have matching
    /// ASTs — that is the point of blanking the lines — so the weaker shape
    /// check is all that applies: same line count, and every line either
    /// blanked or byte-length identical.
    private func assertLineShapePreserved(
        _ source: String,
        sourceLocation: Testing.SourceLocation = #_sourceLocation
    ) {
        let result = Preprocessor.run(source)
        let original = source.split(separator: "\n", omittingEmptySubsequences: false)
        let produced = result.text.split(separator: "\n", omittingEmptySubsequences: false)

        #expect(original.count == produced.count, "line count changed", sourceLocation: sourceLocation)
        for (index, pair) in zip(original, produced).enumerated() {
            let (before, after) = pair
            let ok = after.isEmpty || before.utf8.count == after.utf8.count
            #expect(
                ok,
                "line \(index + 1) changed byte length: \(before.debugDescription) -> \(after.debugDescription)",
                sourceLocation: sourceLocation
            )
        }
    }

    @Test("Plain prose is untouched")
    func prosePreserved() {
        assertOffsetsPreserved("# Title\n\nSome text with **bold**.\n")
    }

    @Test("Maths spans keep byte length, including non-ASCII interiors")
    func mathsPreservesBytes() {
        assertOffsetsPreserved("Let $x^2$ and $\\alpha\\beta$ hold.\n")
        assertOffsetsPreserved("Unicode maths $αβγ$ inline.\n")
        assertOffsetsPreserved("Display $$\\sum_{i=0}^{n} i$$ here.\n")
        assertOffsetsPreserved("Léger $x^2$ après *em* ici.\n")
    }

    @Test("Front matter is blanked, line count preserved")
    func frontMatterBlanked() {
        let source = "---\ntitle: Hello\nauthor: Carl\n---\n\n# Body\n"
        let result = Preprocessor.run(source)
        assertLineShapePreserved(source)

        #expect(result.frontMatterValue("title") == "Hello")
        #expect(result.frontMatterValue("author") == "Carl")
        // The parser must see no thematic break and no setext heading.
        let doc = Document(parsing: result.text, options: .disableSmartOpts)
        #expect(!doc.children.contains { $0 is ThematicBreak })
        #expect(doc.children.compactMap { $0 as? Heading }.allSatisfy { $0.level == 1 })
    }

    /// §13: `---` that is a genuine thematic break, not front matter. Claiming
    /// the block on the opening fence alone deleted everything down to the next
    /// `---` in the file, silently.
    @Test("A leading --- that is not front matter keeps the document")
    func leadingThematicBreak() {
        let source = "---\n\nA paragraph that must not vanish.\n\n---\n\nMore text.\n"
        let result = Preprocessor.run(source)

        #expect(result.frontMatter.isEmpty)
        #expect(result.text == source, "nothing may be blanked")
        assertOffsetsPreserved(source)
    }

    @Test("An unclosed --- leaves every line extractable")
    func unclosedFrontMatter() {
        let result = Preprocessor.run("---\ntitle: x\n\nBody $a$ here.\n")
        #expect(result.frontMatter.isEmpty)
        #expect(result.inlineSpans.count == 1, "the rest of the file must still be scanned")
    }

    /// The reason placeholders keep their delimiters: letter-like filler
    /// changes delimiter-run flanking and kills adjacent emphasis (§3.1).
    @Test("Maths adjacent to emphasis still parses as emphasis")
    func emphasisSurvivesAdjacentMaths() {
        let result = Preprocessor.run("a $x$_em_ b\n")
        let doc = Document(parsing: result.text, options: .disableSmartOpts)
        let paragraph = doc.children.compactMap { $0 as? Paragraph }.first
        #expect(paragraph?.children.contains { $0 is Emphasis } == true)
    }

    @Test("cmark reports identical ranges before and after substitution")
    func rangesMatchOriginal() {
        // Compare the processed text against the ORIGINAL, which is the
        // invariant itself — not against a hand-counted stand-in.
        let source = "aa $x^2$ bb *em* cc\n\nSecond *para* here.\n"
        let processed = Preprocessor.run(source).text

        func emphasisPositions(_ text: String) -> [String] {
            Document(parsing: text, options: .disableSmartOpts)
                .children.compactMap { $0 as? Paragraph }
                .flatMap { $0.children }
                .compactMap { $0 as? Emphasis }
                .map { "\($0.range!.lowerBound.line):\($0.range!.lowerBound.column)" }
        }
        #expect(emphasisPositions(processed) == emphasisPositions(source))
        #expect(emphasisPositions(processed) == ["1:13", "3:8"])
    }

    @Test("Escaped delimiters are literal")
    func escapesAreLiteral() {
        let result = Preprocessor.run("Costs \\$5 and $10 today.\n")
        #expect(result.inlineSpans.isEmpty)
    }

    @Test("Currency is not mistaken for maths")
    func currencyStaysProse() {
        #expect(Preprocessor.run("It costs $5 and $10.\n").inlineSpans.isEmpty)
        #expect(Preprocessor.run("Tickets cost $5-$10 each.\n").inlineSpans.isEmpty)
        #expect(Preprocessor.run("US$5 and CA$10 today.\n").inlineSpans.isEmpty)
        #expect(Preprocessor.run("Between $1,000-$2,000 total.\n").inlineSpans.isEmpty)
        // …without swallowing maths that legitimately starts with a digit.
        #expect(Preprocessor.run("Take $2x^2$ next.\n").inlineSpans.count == 1)
    }

    @Test("Unclosed delimiters extract nothing")
    func unclosedDelimiters() {
        let result = Preprocessor.run("an unclosed $x and [[y and \\(z\n")
        #expect(result.inlineSpans.isEmpty)
        #expect(result.text == "an unclosed $x and [[y and \\(z\n")
    }

    @Test("Nothing is extracted from inside a fenced block")
    func fencesAreRespected() {
        let source = "```\n[^1]: not a footnote\n---\n$x$ not maths\n$$\nx\n$$\n```\n"
        let result = Preprocessor.run(source)
        #expect(result.footnoteDefinitions.isEmpty)
        #expect(result.inlineSpans.isEmpty)
        #expect(result.displayMath.isEmpty)
        #expect(result.text == source, "a fenced block must reach the parser byte for byte")
    }

    /// §3.1: indented code is a block state of its own. Without it the filler
    /// lands in the code block *and* every later span on the page takes the
    /// wrong payload.
    @Test("Nothing is extracted from indented code")
    func indentedCodeIsRespected() {
        let source = "para\n\n    code $x$ here\n    [^1]: nor here\n\nreal $y$ text\n"
        let result = Preprocessor.run(source)

        #expect(result.footnoteDefinitions.isEmpty)
        #expect(result.inlineSpans.map(\.payload) == ["y"])
        #expect(result.text.contains("    code $x$ here"))
    }

    @Test("An indented line under a paragraph is a lazy continuation, not code")
    func lazyContinuationIsNotCode() {
        let states = LineScanner.scan("a paragraph\n    still the paragraph $x$\n").map(\.state)
        #expect(states.allSatisfy { $0.isNone })
        #expect(Preprocessor.run("a paragraph\n    still it $x$\n").inlineSpans.count == 1)
    }

    @Test("Indented content inside a list item is not code")
    func listContinuationIsNotCode() {
        let source = "- item\n\n  continued $x$ here\n\n      actually $y$ code\n"
        let result = Preprocessor.run(source)
        #expect(result.inlineSpans.map(\.payload) == ["x"])
    }

    /// §3.1's skip list names reference definitions: cmark consumes them whole
    /// before inline parsing, so a placeholder inside one corrupts the URL.
    @Test("Maths inside a reference definition is left alone")
    func referenceDefinitionsSkipped() {
        let result = Preprocessor.run("[x]: http://e.com/$a$/z\n\nSee [x].\n")
        #expect(result.inlineSpans.isEmpty)
        #expect(result.text.contains("http://e.com/$a$/z"))
    }

    @Test("Maths inside a link destination is left alone")
    func linkDestinationsSkipped() {
        #expect(Preprocessor.run("see [a](http://x/$y$/z) end\n").inlineSpans.isEmpty)
    }

    @Test("Maths inside a code span is left alone")
    func codeSpansSkipped() {
        #expect(Preprocessor.run("use `$x$` literally\n").inlineSpans.isEmpty)
    }

    /// A paragraph beginning with an inline tag is not an HTML block, and
    /// mislabelling it silenced every extraction down to the next blank line.
    @Test("An inline tag does not open an HTML block")
    func inlineTagsDoNotOpenBlocks() {
        let result = Preprocessor.run("<kbd>x</kbd> and $a$\nmore $b$ here\n")
        #expect(result.inlineSpans.map(\.payload) == ["a", "b"])

        // …while a real block tag still shields its contents.
        let block = Preprocessor.run("<div>\n$a$ inside\n</div>\n")
        #expect(block.inlineSpans.isEmpty)
    }

    @Test("Footnote definitions are captured with their origin line")
    func footnoteDefinitionsCaptured() {
        let source = "Body text.[^a]\n\n[^a]: The note.\n"
        let result = Preprocessor.run(source)
        #expect(result.footnoteDefinitions.count == 1)
        #expect(result.footnoteDefinitions.first?.id == "a")
        #expect(result.footnoteDefinitions.first?.originLine == 3)
        #expect(result.inlineSpans.contains { $0.kind == .footnoteReference && $0.payload == "a" })
    }

    @Test("Wiki-links are captured with an optional label")
    func wikiLinksCaptured() {
        let spans = Preprocessor.run("See [[Target|Label]] and [[Other]].\n").inlineSpans
        #expect(spans.count == 2)
        #expect(spans.first?.payload == "Target")
        #expect(spans.first?.label == "Label")
        #expect(spans.last?.label == nil)
    }

    /// §3.1: display maths spanning lines is a line-range extraction — the
    /// interior is blanked and the record carries the range.
    @Test("Display maths spanning lines is extracted as a range")
    func displayMathBlocks() {
        let source = "Before\n\n$$\n\\sum_{i=0}^n i\n$$\n\nAfter\n"
        let result = Preprocessor.run(source)

        #expect(result.displayMath.count == 1)
        #expect(result.displayMath.first?.startLine == 3)
        #expect(result.displayMath.first?.endLine == 5)
        #expect(result.displayMath.first?.tex == "\\sum_{i=0}^n i")
        assertLineShapePreserved(source)
    }

    @Test("An unclosed $$ block is left as prose")
    func unclosedDisplayMath() {
        let result = Preprocessor.run("$$\n\\sum i\n\nAfter\n")
        #expect(result.displayMath.isEmpty)
    }

    /// Filling a `|` would move the row's cell boundaries, and every range
    /// downstream is measured against the original (§3.1).
    @Test("A span crossing a table cell boundary is left alone")
    func tableCellBoundariesSurvive() {
        let source = "| a | b |\n|---|---|\n| $a|b$ | y |\n"
        let result = Preprocessor.run(source)
        #expect(result.inlineSpans.isEmpty)
        #expect(result.text == source)
        assertOffsetsPreserved(source)

        // A span *within* one cell is still extracted.
        #expect(Preprocessor.run("| a | b |\n|---|---|\n| $x^2$ | y |\n").inlineSpans.count == 1)
    }

    @Test("CRLF input preserves offsets after normalisation")
    func crlfPreserved() {
        let file = TextFile(text: TextFile.normaliseToLF("a $x$ b\r\n\r\n*em* here\r\n"))
        assertOffsetsPreserved(file.text)
    }

    /// `TextFile` normalises on load, but pasted text and `Document.text` are
    /// raw; cmark breaks on a lone CR too.
    @Test("The line scanner splits on CR, LF and CRLF alike")
    func lineTerminators() {
        #expect(LineScanner.scan("a\rb\r\nc\nd").map(\.text) == ["a", "b", "c", "d"])
        let result = Preprocessor.run("a $x$ b\rnext $y$ line\r")
        #expect(result.inlineSpans.map(\.payload) == ["x", "y"])
    }

    /// A literal U+0011 in the source is the filler byte: left in place it
    /// takes a recorded span's payload and misplaces every later one.
    @Test("A literal filler byte in the source cannot steal a span")
    func literalFillerByte() {
        let result = Preprocessor.run("before \u{11} after and $x$\n")
        #expect(!result.text.utf8.contains(0x11 as UInt8) || result.inlineSpans.count == 1)
        #expect(result.text.count == "before \u{11} after and $x$\n".count)
        let html = MarkdownPipeline.render("before \u{11} after and $x$\n").html
        #expect(html.contains("<span class=\"math-inline\">x</span>"))
    }
}
