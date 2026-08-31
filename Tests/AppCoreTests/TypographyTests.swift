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

    /// §6.2's inviolable row, behind a container prefix.
    ///
    /// The lexer classified a line once, from its raw text: the whole-line
    /// predicates ran before the `>` or the bullet was stripped and were never
    /// re-applied to the remainder. `- ---` and `> ---` happened to survive —
    /// `isThematicBreak` accepts an all-hyphen line, and a `>` makes it reject
    /// the line outright — but `* ---`, `+ ---` and `1. ---` each became an em
    /// dash and took the rule with them (verified on HEAD 7b79214). The mixed
    /// markers are the ones to keep in this list; the homogeneous ones prove
    /// nothing on their own.
    @Test("`---` inside a container is still structural")
    func structuralDashesInContainers() {
        let cases = [
            "* ---\n", "+ ---\n", "1. ---\n", "- ---\n", "1) ---\n",
            "> ---\n", "> > ---\n", "> * ---\n", "* > ---\n",
            "  * ---\n", "> - [ ] x\n> * ---\n",
        ]
        for text in cases {
            let map = RepairLexer.map(text)
            let units = Array(text.utf16)
            for index in units.indices where units[index] == 0x2D && index >= 2 {
                #expect(map[index] == .structural,
                        "\(text.debugDescription): dash at \(index) was \(map[index])")
            }
            #expect(TypographyEngine.applyAutomatic(to: text) == text,
                    "\(text.debugDescription) was rewritten")
        }
    }

    /// The two whole-line shapes that a bare `--` can be mistaken for.
    ///
    /// `isTableDelimiter` accepted a line of nothing but dashes, and
    /// `isSetextUnderline` is a shape no line-local pass can judge on its own —
    /// so `* --`, an ordinary list item, counted as structural and kept a
    /// hyphen pair cmark reads as prose. Both are now narrowed: a delimiter row
    /// needs a pipe, and an underline needs a paragraph above it.
    @Test("A bare `--` is prose unless it underlines something")
    func bareDashPair() {
        #expect(TypographyEngine.applyAutomatic(to: "* --\n") == "* \u{2013}\n")
        #expect(TypographyEngine.applyAutomatic(to: "Alone.\n\n--\n") == "Alone.\n\n\u{2013}\n")
        // …but under a paragraph it is a setext heading, and inviolable.
        #expect(TypographyEngine.applyAutomatic(to: "Title\n--\n\nBody.\n") == "Title\n--\n\nBody.\n")
        // …and a real delimiter row still is one.
        #expect(TypographyEngine.applyAutomatic(to: "| a |\n| -- |\n| 1 |\n") == "| a |\n| -- |\n| 1 |\n")
    }

    /// §6.2's code row, behind a container prefix.
    ///
    /// `spans` fed the *unstripped* line to `LineScanner.step`, so `> ``` `
    /// never opened a fence and the lines under it were rewritten under the
    /// **prose** rule — which meant setting `codeDash` or `codeQuote` to `.off`
    /// gave no protection at all, because neither rule was the one running.
    @Test("A fence inside a container opens, and its body is code")
    func fencesInContainers() async {
        let cases: [(String, String)] = [
            ("blockquote", "> ```\n> let a = b -- c\n> ```\n"),
            ("blockquote, tildes", "> ~~~\n> let a = b -- c\n> ~~~\n"),
            ("nested quote", "> > ```\n> > let a = b -- c\n> > ```\n"),
            ("list item", "- item\n\n    ```\n    let a = b -- c\n    ```\n"),
        ]
        for (name, text) in cases {
            #expect(await context(of: "b -- c", in: text) == .code, "\(name): not code")
            #expect(TypographyEngine.applyAutomatic(to: text) == text, "\(name) was rewritten")
            // …and the candidate that *is* offered is the code rule's, not
            // prose's, so turning the code rules off really does silence it.
            let offered = TypographyEngine.substitutions(in: text)
            #expect(!offered.contains { $0.rule == .proseDash }, "\(name): offered as prose")
            #expect(TypographyEngine.applyAutomatic(
                to: text,
                rules: TypographyRules(actions: [.codeDash: .auto, .proseDash: .auto])) == text,
                "\(name): code dash was rewritten with the code rule on auto")
        }
    }

    /// Indented code inside a list item, which is code no fence marks.
    @Test("Indented code inside a list item is code")
    func indentedCodeInList() async {
        let text = "- item\n\n      let a = b -- c\n"
        #expect(await context(of: "b -- c", in: text) == .code)
        #expect(TypographyEngine.applyAutomatic(to: text) == text)
    }

    /// §6.2 has no row for an HTML comment because it is not prose, and the
    /// lexer had no branch for one either: `<` fell through to prose unless it
    /// opened an autolink or a tag, so `!--` was an ordinary two-hyphen run.
    /// `<!-- TODO -- fix later -->` became `<!– TODO – fix later –>`, which
    /// destroys the `htmlBlock` and publishes the hidden text — and the result
    /// was idempotent, so a second run did not repair it.
    @Test("An HTML comment keeps its own delimiters")
    func htmlComments() {
        let cases = [
            "<!-- TODO -- fix later -->\n",
            "Text.\n\n<!-- prettier-ignore -->\n| a | b |\n| --- | --- |\n| 1 | 2 |\n",
            "<!--\nA comment -- spanning lines\n-->\n",
            "Prose with an <!-- inline -- comment --> in it.\n",
            "<?php echo \"x -- y\"; ?>\n",
            "<!DOCTYPE html>\n",
        ]
        for text in cases {
            #expect(TypographyEngine.applyAutomatic(to: text) == text, "\(text.debugDescription)")
        }
        // …and a stray `<!` in prose is not an excuse to stop repairing the
        // rest of the line.
        #expect(TypographyEngine.applyAutomatic(to: "What <! a -- b\n") == "What <! a \u{2013} b\n")
    }

    /// §6.2 leaves URLs untouched. An unmatched quote made `inlineLink` abandon
    /// the whole construct, so the destination fell through to prose and the
    /// apostrophe in it was curled — a broken href, shipped silently.
    @Test("An apostrophe in a link destination is left alone")
    func linkDestinations() async {
        #expect(TypographyEngine.applyAutomatic(to: "See [d](https://x.test/O'Brien) now.\n")
                == "See [d](https://x.test/O'Brien) now.\n")
        #expect(TypographyEngine.applyAutomatic(to: "![i](pics/it's.png)\n") == "![i](pics/it's.png)\n")
        // A single-quoted title is still a title…
        #expect(await context(of: "t'", in: "a [l](u 't') b\n") == .linkTitle)
        // …even when the destination has an apostrophe of its own.
        #expect(await context(of: "title", in: "a [l](u/O'Brien \"title\") b\n") == .linkTitle)
        #expect(await context(of: "O'Brien", in: "a [l](u/O'Brien \"title\") b\n") == .address)
    }

    /// An HTML block's attribute values are §6.2's own context wherever the tag
    /// sits on the line, not only where the tag ends it.
    @Test("An indented tag inside an HTML block has its attributes repaired")
    func htmlBlockAttributes() async {
        let text = "<div>\n  <span title=\u{201C}attr\u{201D}>x</span>\n</div>\n"
        #expect(await context(of: "attr", in: text) == .htmlAttribute)
        #expect(TypographyEngine.applyAutomatic(to: text)
                == "<div>\n  <span title=\"attr\">x</span>\n</div>\n")
    }

    /// A reference definition is a *block* form. Treated as one wherever the
    /// shape appeared, a paragraph continuation beginning `[x]:` had the
    /// author's own curly quotes straightened and its real repairs skipped —
    /// the guard `Preprocessor` has carried since §3.1.
    @Test("A paragraph continuation beginning `[x]:` is prose")
    func referenceDefinitionNeedsABlockStart() async {
        let text = "Some prose here\n[x]: not a definition \u{201C}really\u{201D} -- see\n"
        #expect(await context(of: "really", in: text) == .prose)
        // The curly quotes are the author's and stay (normalise is off), and
        // the line's own dash repair now runs.
        #expect(TypographyEngine.applyAutomatic(to: text)
                == "Some prose here\n[x]: not a definition \u{201C}really\u{201D} \u{2013} see\n")
        // …while a real definition, at a block start, is still one.
        #expect(await context(of: "really", in: "\n[x]: u \u{201C}really\u{201D}\n") == .referenceTitle)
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

    /// Canonically equivalent text has to classify the same way.
    ///
    /// In NFD, `café's` puts a combining acute immediately before the
    /// apostrophe. Read as punctuation it hit §6.3's "punctuation before,
    /// letter after" row and produced an **opening** quote at high confidence,
    /// applied automatically, where the composed and ASCII spellings both give
    /// `’` (verified on HEAD 7b79214).
    @Test("A combining mark belongs to the letter it sits on")
    func combiningMarks() {
        let decomposed = "the cafe\u{301}'s menu\n"
        #expect(TypographyEngine.applyAutomatic(to: decomposed)
                == "the cafe\u{301}\u{2019}s menu\n")
        // The same sentence, composed and in plain ASCII, for comparison.
        #expect(TypographyEngine.applyAutomatic(to: "the caf\u{E9}'s menu\n")
                == "the caf\u{E9}\u{2019}s menu\n")
        #expect(TypographyEngine.applyAutomatic(to: "the cafe's menu\n")
                == "the cafe\u{2019}s menu\n")
        // …and the verdict itself, not just its output.
        let units = Array(decomposed.utf16)
        let quote = units.firstIndex(of: 0x27)!
        #expect(QuoteClassifier.classify(units, at: quote).form == .apostrophe)
    }
}

// MARK: - §6.5 Ignore keys

@Suite("Ignore keys (§6.5, §9.1)")
struct IgnoreKeyTests {
    /// §6.5 fixes the window at 16 characters either side. It is a *persisted*
    /// shape — every key already in a §9.1 record was folded at this radius —
    /// so changing it silently expires every ignore the reader ever made.
    @Test("The window is 16 folded characters either side")
    func radius() {
        #expect(IgnoreKey.radius == 16)
        let units = Array((String(repeating: "a", count: 40) + "\""
                           + String(repeating: "b", count: 40)).utf16)
        let window = IgnoreKey.window(units, at: 40)
        #expect(window.count == IgnoreKey.radius * 2)
        #expect(window.hasPrefix(String(repeating: "a", count: 16)))
        #expect(window.hasSuffix(String(repeating: "b", count: 15)))
    }

    /// The occurrence has to sit in the middle of its own window.
    ///
    /// `target` was assigned only where the fold advanced one unit at a time,
    /// so any dash but the *first* of its run was stepped straight over and the
    /// key came from the start of the folded text instead. Every ignore of such
    /// an occurrence keyed the wrong string, which is `apply(apply(x)) !=
    /// apply(x)` with a non-empty list — the one thing M8's done-when names.
    @Test("Every dash in a run keys the same centred window")
    func anchorsInsideADashRun() {
        let text = "a long prefix here -- and a long suffix here too"
        let units = Array(text.utf16)
        let first = units.firstIndex(of: 0x2D)!
        #expect(IgnoreKey.window(units, at: first) == IgnoreKey.window(units, at: first + 1))
        // Centred, not taken from the start of the text.
        for index in [first, first + 1] {
            let window = IgnoreKey.window(units, at: index)
            #expect(window.contains(IgnoreKey.dashSentinel),
                    "the window at \(index) does not contain its own occurrence: \(window)")
        }
    }

    /// The fold is over characters, not UTF-16 units: decoding a lone surrogate
    /// yields U+FFFD, so every astral scalar folded to the same pair of
    /// replacement characters and two unrelated emoji shared one key.
    @Test("Astral characters do not share an ignore key")
    func astralCharacters() {
        let one = Array("say \u{1F600} \"hi\" now".utf16)
        let other = Array("say \u{1F680} \"hi\" now".utf16)
        let quoteOne = one.firstIndex(of: 0x22)!
        let quoteOther = other.firstIndex(of: 0x22)!
        #expect(IgnoreKey.window(one, at: quoteOne) != IgnoreKey.window(other, at: quoteOther))
        #expect(!IgnoreKey.window(one, at: quoteOne).unicodeScalars.contains("\u{FFFD}"))
    }

    /// §9.1 stores the character, and `matches` has to use it: the window folds
    /// every quote to one sentinel, so without it ignoring a `'` also silenced
    /// the `"` that could stand in the same place.
    @Test("The character and the rule are both part of the key")
    func characterAndRule() {
        let single = Array("he said 'this' now".utf16)
        let double = Array("he said \"this\" now".utf16)
        let index = single.firstIndex(of: 0x27)!
        let ignore = IgnoreKey.make(rule: .proseQuote, character: "'", in: single, at: index)

        #expect(IgnoreKey.matches(ignore, rule: .proseQuote, character: "'",
                                  in: single, at: index))
        #expect(!IgnoreKey.matches(ignore, rule: .proseQuote, character: "\"",
                                   in: double, at: double.firstIndex(of: 0x22)!),
                "ignoring a single quote also ignored a double one")
        #expect(!IgnoreKey.matches(ignore, rule: .codeQuote, character: "'",
                                   in: single, at: index),
                "the rule is not part of the key")
    }

    /// End to end, through the engine: the ignored occurrence stays and its
    /// neighbour does not.
    @Test("An ignore silences one occurrence and no other")
    func throughTheEngine() {
        let text = "He said \"this\" and later on he said \"that\" too.\n"
        let units = Array(text.utf16)
        let first = units.firstIndex(of: 0x22)!
        let ignores = [IgnoreKey.make(rule: .proseQuote, character: "\"", in: units, at: first)]
        let out = TypographyEngine.applyAutomatic(to: text, ignores: ignores)
        #expect(out.contains("said \"this"), "the ignored quote was rewritten: \(out)")
        #expect(out.contains("\u{201C}that"), "an unrelated quote was silenced too: \(out)")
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

    /// The other half of §6.4's scope rule, which the test above does not
    /// reach: the filter itself. Classification is global; what comes back is
    /// only what falls inside the selection.
    @Test("A selection keeps out everything outside it")
    func scopeFilters() {
        let text = "Before -- here.\n\nInside \"this\" one.\n\nAfter -- there.\n"
        let all = TypographyEngine.substitutions(in: text)
        #expect(all.count == 4, "the fixture stopped covering all three paragraphs")

        let middle = text.range(of: "Inside \"this\" one.")!
        let lower = text.utf16.distance(from: text.utf16.startIndex,
                                        to: middle.lowerBound.samePosition(in: text.utf16)!)
        let upper = text.utf16.distance(from: text.utf16.startIndex,
                                        to: middle.upperBound.samePosition(in: text.utf16)!)
        let scoped = TypographyEngine.substitutions(in: text, scope: lower..<upper)
        #expect(scoped.count == 2, "the scope let \(scoped.count) substitutions through")
        #expect(scoped.allSatisfy { $0.range.lowerBound >= lower && $0.range.upperBound <= upper })
        // A substitution straddling the boundary is out: applying half of a
        // dash run is not a substitution at all.
        let straddling = TypographyEngine.substitutions(in: text, scope: 0..<8)
        #expect(straddling.isEmpty, "a dash run straddling the boundary was let through")
    }

    /// §6.2's defaults are the grid, and four of them survived mutation with
    /// the suite green. They are also a persisted format — `SettingsStore`
    /// falls back to them for any key the reader has never touched — so a
    /// changed default silently changes what every existing installation does.
    @Test("§6.2's default action for every rule")
    func ruleDefaults() {
        let expected: [TypographyRule: RuleAction] = [
            .proseQuote: .auto, .proseDash: .auto,
            .titleQuote: .auto, .referenceQuote: .auto, .attributeQuote: .auto,
            // Code is confirm, not auto: a string literal may legitimately hold
            // a typographic dash.
            .codeQuote: .confirm, .codeDash: .confirm,
            .frontMatterQuote: .confirm,
            // Off, so the tool never fights a deliberate choice.
            .normaliseCurly: .off,
        ]
        #expect(Set(TypographyRule.allCases) == Set(expected.keys))
        let rules = TypographyRules()
        for (rule, action) in expected {
            #expect(rules.action(for: rule) == action, "\(rule.rawValue) defaulted to \(rules.action(for: rule))")
        }
        // Maths and addresses have no rule at all, in either direction (§6.2).
        for context in [TypographyContext.maths, .address, .structural] {
            #expect(TypographyRules.quoteRule(for: context) == nil, "\(context) gained a quote rule")
            #expect(TypographyRules.dashRule(for: context) == nil, "\(context) gained a dash rule")
        }
        // Only prose wants curly quotes; everything else wants what markdown
        // and embedded languages parse.
        for context in TypographyContext.allCases {
            #expect(TypographyRules.wantsCurlyQuotes(context) == (context == .prose))
        }
    }

    /// §6.3's optional pass. Off by default, and it is the *only* thing that
    /// rewrites an already-curly quote.
    @Test("Normalising existing curly quotes is opt-in and then it works")
    func normaliseCurly() {
        // A closing quote where an opening one belongs.
        let text = "He said \u{201D}hello\u{201D} loudly.\n"
        #expect(TypographyEngine.applyAutomatic(to: text) == text, "the tool fought a deliberate choice")
        var actions = TypographyRules.defaults
        actions[.normaliseCurly] = .auto
        #expect(TypographyEngine.applyAutomatic(to: text, rules: TypographyRules(actions: actions))
                == "He said \u{201C}hello\u{201D} loudly.\n")
    }
}

// MARK: - The structure guard

@Suite("Structure guard")
struct StructureGuardTests {
    /// Both of M8's block-destroying bugs, forced past a now-correct lexer.
    ///
    /// The engine no longer proposes either of these, which is exactly why the
    /// guard is worth having: it is the check that would have caught them
    /// before the review did, and it is what catches the next one.
    @Test("A substitution that destroys a block is held back")
    func destructionIsBlocked() {
        let cases: [(String, String, String)] = [
            // `* ---` → `* —`: the rule inside the list item.
            ("thematic break in a list", "Above.\n\n* ---\n\nBelow.\n", "\u{2014}"),
            // `<!-- x -- y -->` → `<!– x – y –>`: the HTML block itself.
            ("html comment", "Text.\n\n<!-- TODO -- fix -->\n\nMore.\n", "\u{2013}"),
            // A table's delimiter row.
            ("table delimiter", "| a | b |\n| --- | --- |\n| 1 | 2 |\n", "\u{2014}"),
        ]
        for (name, text, replacement) in cases {
            let units = Array(text.utf16)
            let start = units.firstIndex(of: 0x2D)!
            var run = 0
            while start + run < units.count, units[start + run] == 0x2D { run += 1 }
            let damage = Substitution(
                range: start..<(start + run), replacement: replacement,
                original: String(decoding: units[start..<(start + run)], as: UTF16.self),
                rule: .proseDash, context: .prose, confidence: .high)
            let verdict = StructureGuard.filter([damage], in: text)
            #expect(verdict.kept.isEmpty && verdict.blocked.count == 1,
                    "\(name): the guard let it through")
        }
    }

    /// §6.6: a repair may legitimately *add* structure, and may absorb a
    /// paragraph doing it — a smart-quoted reference definition is a paragraph
    /// before the repair and no block at all after. The guard must not call
    /// that damage.
    @Test("A repair that only adds structure is allowed")
    func repairsAreAllowed() {
        let cases = [
            "[ref]: https://example.com \u{201C}title\u{201D}\n",
            "See [docs](https://example.com \u{201C}Title\u{201D}).\n",
            "He said \"hello\" -- then left.\n",
            "- item one -- dashed\n- item \"two\"\n",
            "> A \"callout\" body -- with a dash.\n",
        ]
        for text in cases {
            let automatic = TypographyEngine.substitutions(in: text).filter {
                $0.confidence == .high && TypographyRules().action(for: $0.rule) == .auto
            }
            let verdict = StructureGuard.filter(automatic, in: text)
            #expect(verdict.blocked.isEmpty,
                    "\(text.debugDescription): \(verdict.blocked.count) legitimate repairs blocked")
            #expect(verdict.kept.count == automatic.count)
        }
    }

    /// One bad substitution must not take the good ones with it: the guard
    /// bisects, and re-tests the accepted set at each step so what it returns
    /// is safe *together*.
    @Test("A single offender is isolated from the rest")
    func bisects() {
        let text = "One \"quote\" here -- yes.\n\n* ---\n\nTwo \"more\" -- also.\n"
        var candidates = TypographyEngine.substitutions(in: text).filter {
            $0.confidence == .high && TypographyRules().action(for: $0.rule) == .auto
        }
        #expect(candidates.count == 6, "the fixture stopped offering six substitutions")
        // Force the corruption the fixed lexer no longer proposes.
        let star = text.range(of: "* ---")!
        let dash = text.utf16.distance(from: text.utf16.startIndex,
                                       to: star.lowerBound.samePosition(in: text.utf16)!) + 2
        candidates.append(Substitution(range: dash..<(dash + 3), replacement: "\u{2014}",
                                       original: "---", rule: .proseDash, context: .prose,
                                       confidence: .high))
        candidates.sort { $0.range.lowerBound < $1.range.lowerBound }

        let verdict = StructureGuard.filter(candidates, in: text)
        #expect(verdict.blocked.count == 1)
        #expect(verdict.blocked.first?.original == "---")
        #expect(verdict.kept.count == 6, "good substitutions were thrown away with the bad one")
    }

    /// Regions are cut only where slicing cannot change how the text parses:
    /// at a blank line `LineScanner` reports at `.none`. A blank line inside a
    /// fence, an HTML block or front matter is not one.
    @Test("A region boundary never cuts a fence or front matter open")
    func regionsRespectBlockState() {
        let text = "---\ntitle: x\n\nkey: y\n---\n\nProse.\n\n```\ncode\n\nmore code\n```\n\nEnd.\n"
        let regions = StructureGuard.regions(of: text)
        let units = Array(text.utf16)
        #expect(regions.first?.lowerBound == 0)
        #expect(regions.last?.upperBound == units.count)
        for region in regions {
            let slice = String(decoding: units[region], as: UTF16.self)
            let fences = slice.components(separatedBy: "```").count - 1
            #expect(fences % 2 == 0, "a region cut a fence in half: \(slice.debugDescription)")
        }
        // …and the regions tile the document with no gaps.
        var cursor = 0
        for region in regions {
            #expect(region.lowerBound == cursor)
            cursor = region.upperBound
        }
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
        switch next() % 14 {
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
        // The three shapes the corpus had none of, which is exactly why it
        // missed the three worst bugs in the milestone.
        //
        // A structural line behind a container prefix: `* ---` became `* —`
        // and destroyed the rule.
        case 8: return "\(pick(["*", "+", "-", "1.", ">", "- >"])) ---"
        // An HTML comment, whose own delimiters were read as a dash run.
        case 9: return "<!-- \(pick(["TODO", "TODO -- later", "prettier-ignore"])) -->"
        // An HTML block with attributes, indented past the first column.
        case 10:
            let attribute = damaged ? pick(["\"a\"", "\u{201C}a\u{201D}"]) : "\"a\""
            return "<div class=\(attribute)>\n  <span title=\(attribute)>\(sentence())</span>\n</div>"
        // Indented code — code that no fence marks.
        case 11: return "    let a = \(pick(["\"x\"", "b -- c", "\u{201C}y\u{201D}"]))"
        // A fence inside a container, which never opened at all.
        case 12: return "> ```\n> let a = \(pick(["b -- c", "\"x\"", "\u{201C}y\u{201D}"]))\n> ```"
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
