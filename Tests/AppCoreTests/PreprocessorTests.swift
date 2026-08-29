import Markdown
import Testing
@testable import AppCore

@Suite("Preprocessor offset preservation")
struct PreprocessorTests {
    /// The invariant everything downstream rests on (§3.1): the text handed to
    /// the parser is aligned with the original line-for-line AND
    /// column-for-column, where columns are UTF-8 bytes.
    private func assertOffsetsPreserved(_ source: String, _ comment: Comment? = nil) {
        let result = Preprocessor.run(source)
        let original = source.split(separator: "\n", omittingEmptySubsequences: false)
        let produced = result.text.split(separator: "\n", omittingEmptySubsequences: false)

        #expect(original.count == produced.count, "line count changed")
        for (index, pair) in zip(original, produced).enumerated() {
            let (before, after) = pair
            // A line is either untouched, blanked wholesale, or byte-length equal.
            let ok = after.isEmpty || before.utf8.count == after.utf8.count
            #expect(ok, "line \(index + 1) changed byte length: \(before.debugDescription) -> \(after.debugDescription)")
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
    }

    @Test("Front matter is blanked, line count preserved")
    func frontMatterBlanked() {
        let source = "---\ntitle: Hello\nauthor: Carl\n---\n\n# Body\n"
        let result = Preprocessor.run(source)
        assertOffsetsPreserved(source)

        #expect(result.frontMatterValue("title") == "Hello")
        #expect(result.frontMatterValue("author") == "Carl")
        // The parser must see no thematic break and no setext heading.
        let doc = Document(parsing: result.text, options: .disableSmartOpts)
        #expect(!doc.children.contains { $0 is ThematicBreak })
        #expect(doc.children.compactMap { $0 as? Heading }.allSatisfy { $0.level == 1 })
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
    }

    @Test("Nothing is extracted from inside a fenced block")
    func fencesAreRespected() {
        let source = "```\n[^1]: not a footnote\n---\n$x$ not maths\n```\n"
        let result = Preprocessor.run(source)
        #expect(result.footnoteDefinitions.isEmpty)
        #expect(result.inlineSpans.isEmpty)
        #expect(result.text == source.trimmingCharacters(in: .newlines) + "\n" || result.text.contains("[^1]: not a footnote"))
    }

    @Test("Maths inside a link destination is left alone")
    func linkDestinationsSkipped() {
        #expect(Preprocessor.run("see [a](http://x/$y$/z) end\n").inlineSpans.isEmpty)
    }

    @Test("Maths inside a code span is left alone")
    func codeSpansSkipped() {
        #expect(Preprocessor.run("use `$x$` literally\n").inlineSpans.isEmpty)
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

    @Test("CRLF input preserves offsets after normalisation")
    func crlfPreserved() {
        let file = TextFile(text: TextFile.normaliseToLF("a $x$ b\r\n\r\n*em* here\r\n"))
        assertOffsetsPreserved(file.text)
    }
}
