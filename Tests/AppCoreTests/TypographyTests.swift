import Foundation
import Testing
@testable import AppCore

/// The context at the first occurrence of `needle` in `text`.
@MainActor
private func context(of needle: String, in text: String) -> TypographyContext? {
    guard let range = text.range(of: needle) else { return nil }
    let offset = text.utf16.distance(from: text.utf16.startIndex,
                                     to: range.lowerBound.samePosition(in: text.utf16)!)
    return RepairLexer.map(text)[offset]
}

@Suite("Repair-lexer contexts (§6.1, §6.2)")
struct ContextTests {
    /// The case §6.1 is written around, and M8's stated done-when. A link whose
    /// title has been smart-quoted does not parse as a link — the AST reports a
    /// paragraph of literal text — so an AST-driven classifier concludes the
    /// curly quotes belong there and leaves the damage in place.
    @Test("A smart-quoted link title is a title, not prose")
    func smartQuotedLinkTitle() async {
        let text = "See [the docs](https://example.com \u{201C}Title\u{201D}) for more."
        let map = RepairLexer.map(text)
        let opening = Array(text.utf16).firstIndex(of: 0x201C)!
        let closing = Array(text.utf16).firstIndex(of: 0x201D)!
        #expect(map[opening] == .linkTitle, "the damaged link was read as prose")
        #expect(map[closing] == .linkTitle)
        // …while the label beside it is prose, and the URL is not.
        #expect(await context(of: "the docs", in: text) == .prose)
        #expect(await context(of: "https", in: text) == .address)
    }

    @Test("Every §6.2 context is reachable and classified")
    func everyContext() async {
        let text = """
        ---
        title: Front matter
        ---

        # Heading with prose

        A paragraph with `code span` and $x^2$ maths and <span class="attr">html</span>
        and a [link](url "title") and an ![image](pic.png "caption") and [[Wiki|label]]
        and a footnote[^a] and <https://autolink.example> here.

        > [!NOTE]
        > A callout body.

        ```swift
        let code = "in a fence"
        ```

        | a | b |
        | --- | --- |
        | cell | cell |

        ---

        [ref]: https://example.com "reference title"

        [^a]: The note body.
        """
        #expect(await context(of: "Front matter", in: text) == .frontMatter)
        #expect(await context(of: "Heading with prose", in: text) == .prose)
        #expect(await context(of: "code span", in: text) == .code)
        #expect(await context(of: "x^2", in: text) == .maths)
        #expect(await context(of: "attr", in: text) == .htmlAttribute)
        #expect(await context(of: "title\")", in: text) == .linkTitle)
        #expect(await context(of: "caption", in: text) == .linkTitle)
        #expect(await context(of: "Wiki", in: text) == .address)
        #expect(await context(of: "label", in: text) == .prose)
        #expect(await context(of: "[^a]", in: text) == .address)
        #expect(await context(of: "autolink", in: text) == .address)
        #expect(await context(of: "[!NOTE]", in: text) == .address)
        #expect(await context(of: "A callout body", in: text) == .prose)
        #expect(await context(of: "in a fence", in: text) == .code)
        #expect(await context(of: "reference title", in: text) == .referenceTitle)
        #expect(await context(of: "The note body", in: text) == .prose)
    }

    /// §6.2's inviolable row. A `---` turned into an em dash silently destroys
    /// the block — the corruption §3.1 exists to avoid.
    @Test("`---` is structural in every position it can occupy")
    func structuralDashes() async {
        let cases: [(String, String)] = [
            ("front-matter fence", "---\ntitle: x\n---\n\nBody.\n"),
            ("thematic break", "Above.\n\n---\n\nBelow.\n"),
            ("setext underline", "Title\n---\n\nBody.\n"),
            ("table delimiter", "| a | b |\n| --- | --- |\n| 1 | 2 |\n"),
        ]
        for (name, text) in cases {
            let units = Array(text.utf16)
            let map = RepairLexer.map(text)
            for index in units.indices where units[index] == 0x2D {
                // A list marker's dash is structural too, but these fixtures
                // have none; every dash here belongs to the block itself.
                #expect(map[index] == .structural, "\(name): dash at \(index) was \(map[index])")
            }
            // And nothing proposes to touch them.
            #expect(TypographyEngine.applyAutomatic(to: text) == text, "\(name) was rewritten")
        }
    }

    @Test("A list marker's dash is never a candidate")
    func listMarkers() {
        let text = "- first\n- second\n\n1. numbered\n"
        #expect(TypographyEngine.applyAutomatic(to: text) == text)
    }
}

@Suite("Quote classification (§6.3)")
struct QuoteClassificationTests {
    private func form(_ text: String, at index: Int) -> QuoteClassifier.Verdict {
        QuoteClassifier.classify(Array(text.utf16), at: index)
    }

    @Test("The §6.3 table, row by row")
    func table() {
        // don't — quote between two letters.
        #expect(form("don't", at: 3).form == .apostrophe)
        #expect(form("don't", at: 3).confidence == .high)
        // whitespace before, letter after.
        #expect(form("say \"hello", at: 4).form == .opening)
        #expect(form("say \"hello", at: 4).confidence == .high)
        // letter before, whitespace after.
        #expect(form("hello\" said", at: 5).form == .closing)
        #expect(form("hello\" said", at: 5).confidence == .high)
        // a 30" monitor — digit before: a prime, left straight.
        #expect(form("a 30\" monitor", at: 4).form == .prime)
        #expect(form("a 30\" monitor", at: 4).confidence == .high)
        // punctuation before, letter after.
        #expect(form("said--\"hello", at: 6).form == .opening)
        #expect(form("said--\"hello", at: 6).confidence == .high)
        // punctuation before, whitespace after.
        #expect(form("end.\" Next", at: 4).form == .closing)
        #expect(form("end.\" Next", at: 4).confidence == .high)
        // '90s — elision against opening single quote, genuinely ambiguous.
        #expect(form("the '90s", at: 4).form == .closing)
        #expect(form("the '90s", at: 4).confidence == .low)
    }

    /// Automatic mode applies high-confidence substitutions only (§6.3).
    @Test("A low-confidence quote is not applied automatically")
    func lowConfidenceHeldBack() {
        let text = "Back in the '90s.\n"
        #expect(TypographyEngine.applyAutomatic(to: text) == text)
        // …but it is still offered.
        let offered = TypographyEngine.substitutions(in: text)
        #expect(offered.contains { $0.confidence == .low })
    }

    @Test("A prime is left straight in prose")
    func primes() {
        let text = "He is 5'6\" and owns a 30\" monitor.\n"
        #expect(TypographyEngine.applyAutomatic(to: text) == text)
    }
}

@Suite("Substitution behaviour (§6.2, §6.4)")
struct SubstitutionTests {
    @Test("Prose gains curly quotes and real dashes")
    func prose() {
        let out = TypographyEngine.applyAutomatic(to: "He said \"hello\" -- then left.\n")
        #expect(out == "He said \u{201C}hello\u{201D} \u{2013} then left.\n")
    }

    @Test("An em dash needs three hyphens, an en dash two")
    func dashLengths() {
        #expect(TypographyEngine.applyAutomatic(to: "a -- b\n") == "a \u{2013} b\n")
        #expect(TypographyEngine.applyAutomatic(to: "a --- b\n") == "a \u{2014} b\n")
        // A single hyphen is a hyphen.
        #expect(TypographyEngine.applyAutomatic(to: "well-known\n") == "well-known\n")
    }

    /// The repair the whole feature exists for.
    @Test("A smart-quoted link title is straightened")
    func repairsLinkTitle() {
        let text = "See [docs](https://example.com \u{201C}Title\u{201D}).\n"
        #expect(TypographyEngine.applyAutomatic(to: text)
                == "See [docs](https://example.com \"Title\").\n")
    }

    @Test("Maths is untouched")
    func maths() {
        let text = "Consider $a'b$ and $$c--d$$ here.\n"
        #expect(TypographyEngine.applyAutomatic(to: text) == text)
    }

    /// §6.2: code is confirm, not auto — a string literal may legitimately hold
    /// a typographic dash, so show it rather than silently rewriting it.
    @Test("Code is offered but not applied automatically")
    func codeIsConfirm() {
        let text = "Run `echo \u{201C}hi\u{201D}` now.\n"
        #expect(TypographyEngine.applyAutomatic(to: text) == text)
        let offered = TypographyEngine.substitutions(in: text)
        #expect(offered.contains { $0.context == .code && $0.rule == .codeQuote })
    }

    @Test("Front matter is offered but not applied automatically")
    func frontMatterIsConfirm() {
        let text = "---\ntitle: \u{201C}Quoted\u{201D}\n---\n\nBody.\n"
        #expect(TypographyEngine.applyAutomatic(to: text) == text)
        #expect(TypographyEngine.substitutions(in: text).contains { $0.context == .frontMatter })
    }

    @Test("A selection scopes the changes but not the classification")
    func scoped() {
        // The fence opens above the selection; a naive per-selection classifier
        // would read the second line as prose and curl its quotes.
        let text = "```\nlet a = \"x\" -- y\n```\n"
        let start = text.utf16.count - 20
        let scoped = TypographyEngine.substitutions(in: text, scope: start..<text.utf16.count)
        #expect(!scoped.contains { $0.context == .prose })
    }
}

// MARK: - §6.6 Idempotence

@Suite("Idempotence (§6.6)")
struct IdempotenceTests {
    /// The property, stated once and reused everywhere.
    private func isIdempotent(
        _ text: String, ignores: [IgnoredSubstitution] = [], label: String = ""
    ) -> Bool {
        let once = TypographyEngine.applyAutomatic(to: text, ignores: ignores)
        let twice = TypographyEngine.applyAutomatic(to: once, ignores: ignores)
        if once != twice {
            Issue.record("not idempotent \(label): \(once.debugDescription) -> \(twice.debugDescription)")
            return false
        }
        return true
    }

    @Test("Every fixture is idempotent")
    func fixtures() {
        let fixtures: [String] = [
            "He said \"hello\" -- then left.\n",
            "See [docs](https://example.com \u{201C}Title\u{201D}).\n",
            "Back in the '90s, it's 5'6\" and a 30\" monitor.\n",
            "---\ntitle: \u{201C}x\u{201D}\n---\n\nBody with \"quotes\".\n",
            "```\ncode \u{201C}here\u{201D} -- and there\n```\n",
            "| a | b |\n| --- | --- |\n| \"x\" | y |\n",
            "Title\n---\n\nBody.\n",
            "> [!NOTE]\n> A \"callout\" body -- with a dash.\n",
            "A footnote[^a] here.\n\n[^a]: The \"note\" body -- indeed.\n",
            "[[Wiki|a \"label\"]] and <span title=\u{201C}attr\u{201D}>x</span>\n",
            "Maths $a'b$ and $$c--d$$ stay put.\n",
            "[ref]: https://example.com \u{201C}reference title\u{201D}\n",
            "- item one -- dashed\n- item \"two\"\n",
        ]
        for fixture in fixtures { _ = isIdempotent(fixture, label: fixture.debugDescription) }
    }

    /// §6.6 premise 3, and the reason §6.3 carries two punctuation rows: a dash
    /// substitution changes the character immediately before a quote, so a
    /// dash-adjacent quote must classify identically before and after.
    @Test("Dashes abutting quotes on either side")
    func dashesAbuttingQuotes() {
        let fixtures = [
            "He said--\"hello\"--and left.\n",
            "He said---\"hello\"---and left.\n",
            "A \"quote\"--then a dash.\n",
            "A dash--\"then a quote.\n",
            "--\"leading\"--\n",
            "x--'y'--z\n",
        ]
        for fixture in fixtures {
            _ = isIdempotent(fixture, label: fixture.debugDescription)
            // And the quote either side of a dash really is classified, not
            // left unhandled — the failure premise 3 exists to prevent.
            let once = TypographyEngine.applyAutomatic(to: fixture)
            #expect(!once.contains("\""), "a quote beside a dash went unclassified: \(once.debugDescription)")
        }
    }

    /// §6.6 asserts the invariant with a **non-empty ignore list**, because
    /// ignores are part of the function's input. §6.5's class-folding is what
    /// keeps a window invariant under the tool's own output.
    @Test("Idempotent with a non-empty ignore list")
    func withIgnores() {
        let text = "He said \"hello\" -- then \"goodbye\" -- and left.\n"
        let units = Array(text.utf16)
        // Ignore the first quote, then apply. The applied dash substitution
        // rewrites that quote's window; without class-folding the ignore would
        // stop matching and the quote would be re-proposed on the second pass.
        let firstQuote = units.firstIndex(of: 0x22)!
        let ignores = [IgnoreKey.make(rule: .proseQuote, character: "\"", in: units, at: firstQuote)]

        let once = TypographyEngine.applyAutomatic(to: text, ignores: ignores)
        #expect(once.contains("\"hello"), "the ignored quote was rewritten anyway")
        #expect(once.contains("\u{2013}"), "the dash beside it was not applied")
        _ = isIdempotent(text, ignores: ignores, label: "with ignores")
    }

    /// The window has to survive the substitution of a *neighbouring* dash,
    /// which is the case §6.5 says class-folding exists for.
    @Test("An ignore window is invariant under the tool's own output")
    func windowFolding() {
        let before = Array("said -- \"hello\" world".utf16)
        let after = Array("said \u{2013} \"hello\" world".utf16)
        let quoteBefore = before.firstIndex(of: 0x22)!
        let quoteAfter = after.firstIndex(of: 0x22)!
        #expect(IgnoreKey.window(before, at: quoteBefore) == IgnoreKey.window(after, at: quoteAfter),
                "the ignore key changed when a neighbouring dash was substituted")
    }

    /// §6.6: one case legitimately changes classification between passes. A
    /// smart-quoted link is prose on the first pass and a `Link` on the second.
    /// It must converge, not oscillate.
    @Test("A repair converges on the second pass")
    func repairConverges() {
        let text = "See [docs](u \u{201C}Title\u{201D}) and say \"hi\".\n"
        let once = TypographyEngine.applyAutomatic(to: text)
        // The link is repaired and the prose is curled, in one pass.
        #expect(once == "See [docs](u \"Title\") and say \u{201C}hi\u{201D}.\n")
        // The second pass now sees a real link, and proposes nothing at all.
        #expect(TypographyEngine.substitutions(in: once).filter {
            $0.confidence == .high && TypographyRules().action(for: $0.rule) == .auto
        }.isEmpty)
        _ = isIdempotent(text, label: "repair")
    }

    /// §13's property test: generated documents mixing prose, code, links,
    /// maths and front matter.
    @Test("Property: idempotent over a generated corpus, with and without ignores")
    func generatedCorpus() {
        var generator = SeededGenerator(seed: 0x5EED_0008)
        for iteration in 0..<400 {
            let document = generator.document()
            _ = isIdempotent(document, label: "corpus #\(iteration)")

            // …and again with an ignore drawn from the document itself, so the
            // list is non-empty and genuinely matches something.
            let units = Array(document.utf16)
            if let quote = units.firstIndex(where: { RepairLexer.isQuote($0) }) {
                let ignores = [IgnoreKey.make(rule: .proseQuote, character: "\"",
                                              in: units, at: quote)]
                _ = isIdempotent(document, ignores: ignores, label: "corpus #\(iteration) with ignore")
            }
        }
    }

    /// §13: for documents that already parse cleanly, applying the tool leaves
    /// the AST structurally identical — repairs only ever *add* structure.
    @Test("A clean document keeps its structure")
    func structurePreserved() {
        var generator = SeededGenerator(seed: 0xC1EA_2)
        // §13 states this property over documents that *already parse
        // cleanly*: a repair legitimately changes the tree, because a
        // smart-quoted reference definition was never a definition to begin
        // with. It converges rather than oscillating, which is what the
        // idempotence tests above assert.
        generator.damaged = false
        for _ in 0..<120 {
            let document = generator.document()
            let before = MarkdownPipeline.render(document).tree
            let after = MarkdownPipeline.render(TypographyEngine.applyAutomatic(to: document)).tree
            #expect(shape(before) == shape(after),
                    "structure changed: \(document.debugDescription)")
        }
    }

    /// Block kinds and nesting, with the text thrown away — the tool is
    /// *supposed* to change the text.
    private func shape(_ blocks: [Block]) -> [String] {
        blocks.map { block in
            switch block {
            case .heading(let level, _, _): "h\(level)"
            case .paragraph: "p"
            case .codeBlock: "code"
            case .list(let ordered, _, _, let items, _): "list(\(ordered),\(items.count))"
            case .table(_, _, let rows, _): "table(\(rows.count))"
            case .blockQuote(let children, _): "quote[\(shape(children).joined(separator: ","))]"
            case .callout(let kind, _, _, let children, _): "callout(\(kind))[\(shape(children).joined(separator: ","))]"
            case .thematicBreak: "hr"
            case .htmlBlock: "html"
            case .mathDisplay: "math"
            case .footnoteDefinition(_, _, let children, _):
                "note[\(shape(children).joined(separator: ","))]"
            }
        }
    }
}

/// Deterministic, so a failure can be reproduced from the seed alone.
struct SeededGenerator {
    var state: UInt64
    /// When false, every construct is written correctly, so the tool has
    /// nothing structural to repair and may only touch prose. §13's
    /// structure-preservation property is stated over exactly these.
    var damaged = true
    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9 : seed }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
    mutating func pick<T>(_ options: [T]) -> T { options[Int(next() % UInt64(options.count))] }

    mutating func document() -> String {
        var lines: [String] = []
        if next() % 3 == 0 {
            let title = damaged ? pick(["Plain", "\u{201C}Quoted\u{201D}", "It's here"])
                                : pick(["Plain", "\"Quoted\"", "It's here"])
            lines += ["---", "title: \(title)", "---", ""]
        }
        for _ in 0..<(2 + Int(next() % 6)) {
            lines.append(block())
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    mutating func block() -> String {
        switch next() % 9 {
        case 0: return "# \(sentence())"
        case 1: return "```swift\nlet a = \(pick(["\"x\"", "\u{201C}y\u{201D}", "a -- b"]))\n```"
        case 2: return "| a | b |\n| --- | --- |\n| \(sentence()) | \(sentence()) |"
        case 3: return "> \(sentence())"
        case 4: return "- \(sentence())\n- \(sentence())"
        case 5: return "---"
        case 6: return "$$\n\(pick(["a'b", "c--d", "x^2"]))\n$$"
        case 7:
            let title = damaged ? pick(["\"t\"", "\u{201C}t\u{201D}"]) : "\"t\""
            return "[ref\(next() % 9)]: https://example.com \(title)"
        default: return sentence()
        }
    }

    mutating func sentence() -> String {
        var parts: [String] = []
        let damagedForms = damaged ? ["[link](u \u{201C}t\u{201D})", "\u{201C}curly\u{201D}"] : []
        for _ in 0..<(1 + Int(next() % 5)) {
            parts.append(pick(damagedForms + [
                "plain words", "don't stop", "the '90s", "5'6\" tall", "a 30\" screen",
                "\"quoted\"", "dash -- here", "long --- dash",
                "`code \"span\"`", "$a'b$", "[link](u \"t\")",
                "![img](p.png \"c\")", "[[Wiki|label]]", "text[^a]", "<https://x.example>",
                "<span title=\"attr\">x</span>", "said--\"then\"", "well-known",
            ]))
        }
        return parts.joined(separator: " ") + "."
    }
}

// MARK: - §6.5 Live marks

@Suite("Live marks (§6.5)")
struct LiveMarkTests {
    private func marks(_ line: String, state: BlockState = .none, inFrontMatter: Bool = false) -> [NSRange] {
        LiveMarks.ranges(line: line, state: state, inFrontMatter: inFrontMatter,
                         rules: TypographyRules())
    }

    @Test("Marks land on what the command would change")
    func marksMatchTheCommand() {
        #expect(!marks("He said \"hello\" -- then left.").isEmpty)
        // …and on nothing the command would leave alone.
        #expect(marks("A 30\" screen and 5'6\" tall.").isEmpty)
        #expect(marks("$a'b$ stays put.").isEmpty)
    }

    /// The row §6.2 makes inviolable. A mark here would invite a reader to
    /// destroy a thematic break with one keystroke.
    @Test("No mark ever lands on a structural dash")
    func structuralDashesAreNeverMarked() {
        #expect(marks("---").isEmpty)
        #expect(marks("***").isEmpty)
        #expect(marks("| --- | --- |").isEmpty)
        #expect(marks("- a list item").isEmpty)
        #expect(marks("---", inFrontMatter: true).isEmpty)
    }

    /// §6.5: the marks ride §5.2's per-line entry state. Without it a quote
    /// inside a fence would be marked as prose and curled.
    @Test("A quote inside a fence is marked as code, not prose")
    func fenceStateRespected() {
        let inFence = marks("let a = \"x\" -- y", state: .fence(marker: "`", length: 3, indent: 0))
        let asProse = marks("let a = \"x\" -- y")
        // In a fence the straight quotes are already right, so only the dash
        // is a candidate — and only under the confirm rule.
        #expect(inFence.count < asProse.count,
                "the fence's entry state was ignored")
    }
}
