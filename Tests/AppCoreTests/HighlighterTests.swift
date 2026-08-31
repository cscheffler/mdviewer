import AppKit
import Testing
@testable import AppCore

/// Thread CPU time, in milliseconds. The suite runs its tests in parallel, so
/// a pass descheduled while another test paints a 40,000-line document is not
/// a slow pass: §12's budgets are about the work done, and all of it is on one
/// thread.
private func cpuMilliseconds(_ body: () -> Void) -> Double {
    func now() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) * 1_000 + Double(time.tv_nsec) / 1_000_000
    }
    let start = now()
    body()
    return now() - start
}

@MainActor
@Suite("Source tokenizer (§5.1)")
struct TokenizerTests {
    private func kinds(
        _ line: String, state: BlockState = .none, paragraphOpen: Bool = false
    ) -> [TokenKind] {
        MarkdownTokenizer.tokens(for: line, state: state, paragraphOpen: paragraphOpen).map(\.kind)
    }

    private func text(_ line: String, _ kind: TokenKind, state: BlockState = .none) -> String? {
        guard let token = MarkdownTokenizer.tokens(for: line, state: state)
            .first(where: { $0.kind == kind })
        else { return nil }
        return (line as NSString).substring(with: token.range)
    }

    @Test("Headings mark the hashes separately from the text")
    func headings() {
        #expect(kinds("## Title").contains(.headingMarker))
        #expect(text("## Title", .heading) == "Title")
        // A bare run of hashes with no space is not a heading.
        #expect(!kinds("###Title").contains(.headingMarker))
    }

    @Test("Emphasis runs are distinguished, markers dimmed")
    func emphasis() {
        #expect(kinds("a **b** c").contains(.strong))
        #expect(kinds("a *b* c").contains(.emphasis))
        #expect(kinds("a ***b*** c").contains(.strongEmphasis))
        #expect(kinds("a _b_ c").contains(.emphasis))
        #expect(kinds("a ~~b~~ c").contains(.strikethrough))
        #expect(text("a **b** c", .strong) == "b")
        #expect(kinds("a **b** c").filter { $0 == .emphasisMarker }.count == 2)
    }

    @Test("Code spans swallow their contents")
    func codeSpans() {
        #expect(text("use `**not bold**` here", .inlineCode) == "`**not bold**`")
        #expect(!kinds("use `**not bold**` here").contains(.strong))
    }

    @Test("Links separate the label from the dimmed URL")
    func links() {
        #expect(text("see [label](http://x) end", .linkLabel) == "label")
        #expect(text("see [label](http://x) end", .linkURL) == "(http://x)")
        #expect(kinds("![alt](p.png)").contains(.linkLabel))
    }

    @Test("Wiki-links, footnotes and maths each get their own colour")
    func extensions() {
        #expect(text("a [[Target|Label]] b", .wikiLink) == "Target|Label")
        #expect(text("a[^note] b", .footnote) == "[^note]")
        #expect(text("[^note]: body", .footnote) == "[^note]:")
        #expect(text("a $x^2$ b", .math) == "x^2")
        #expect(kinds("a $x^2$ b").filter { $0 == .mathDelimiter }.count == 2)
        // Currency must stay prose, as in the pipeline (§3.1).
        #expect(!kinds("costs $5 and $10").contains(.math))
    }

    @Test("Lists, tasks, quotes and callouts")
    func blocks() {
        #expect(kinds("- item").contains(.listMarker))
        #expect(kinds("3. item").contains(.listMarker))
        #expect(kinds("- [x] done").contains(.taskBox(checked: true)))
        #expect(kinds("> quoted").contains(.quoteMarker))
        #expect(kinds("> [!WARNING] careful").contains(.callout(.warning)))
        #expect(!kinds("> [!NONSENSE] x").contains(where: { if case .callout = $0 { true } else { false } }))
    }

    @Test("Table structure is dimmed, delimiter rows entirely")
    func tables() {
        #expect(kinds("| a | b |").contains(.tableStructure))
        #expect(kinds("|---|:--|") == [.tableStructure])
    }

    @Test("Block state decides the line, not its text")
    func blockStates() {
        #expect(kinds("anything **here**", state: .fence(marker: "`", length: 3, indent: 0)) == [.codeBody])
        #expect(kinds("title: x", state: .frontMatter) == [.frontMatter])
        #expect(kinds("    code", state: .indentedCode) == [.codeBody])
        // A closing fence still reads as a marker rather than as code.
        #expect(kinds("```", state: .fence(marker: "`", length: 3, indent: 0)) == [.fenceMarker])
    }

    @Test("An opening fence tints its info string")
    func fenceInfo() {
        #expect(text("```swift", .fenceInfo) == "swift")
        #expect(kinds("```swift").contains(.fenceMarker))
    }

    @Test("Trailing spaces are marked, since a hard break is otherwise invisible")
    func hardBreak() {
        #expect(kinds("line with break  ").contains(.hardBreak))
        #expect(!kinds("no break ").contains(.hardBreak))
    }

    /// SPEC 5.1's first row is "ATX/setext headings", and a setext underline is
    /// invisible line-locally: only the open paragraph above it distinguishes
    /// `---` the heading underline from `---` the thematic break.
    @Test("A setext underline is a heading marker, not a thematic break")
    func setextUnderline() {
        #expect(kinds("===", paragraphOpen: true) == [.headingMarker])
        #expect(kinds("---", paragraphOpen: true) == [.headingMarker])
        #expect(kinds("---", paragraphOpen: false) == [.listMarker])
        #expect(kinds("===", paragraphOpen: false) == [])
        // The title itself, which only the highlighter can identify.
        #expect(MarkdownTokenizer.setextTitleTokens(for: "A *fancy* title")
            .map(\.kind).first == .heading)
    }

    /// CommonMark treats an unpaired backtick as literal text. Painting to the
    /// end of the line instead flashes a whole line of code colour while the
    /// first backtick of a pair is being typed.
    @Test("An unpaired backtick colours nothing")
    func unpairedBacktick() {
        #expect(!kinds("a ` b").contains(.inlineCode))
        #expect(!kinds("``a `b`").isEmpty)
        #expect(text("``a `b` c``", .inlineCode) == "``a `b` c``")
    }

    /// The file's own rule: code spans are consumed whole. Only the code-span
    /// branch enforced it, so emphasis and maths scanned straight through one.
    @Test("Emphasis and maths do not close inside a code span")
    func codeSpansAreOpaque() {
        #expect(text("a *b `c* d` e*", .emphasis) == "b `c* d` e")
        #expect(text("a $x `$` y$ b", .math) == "x `$` y")
    }

    /// The pane may not draw a fence boundary the state machine does not
    /// honour: a backtick fence's info string may not contain a backtick.
    @Test("Fence lines are the scanner's, not a second opinion")
    func fencePredicates() {
        #expect(!kinds("```js `x`").contains(.fenceMarker))
        #expect(kinds("```js").contains(.fenceMarker))
        // Inside a fence, only the opening marker at its own length closes it.
        let inside = BlockState.fence(marker: "`", length: 4, indent: 0)
        #expect(kinds("~~~", state: inside) == [.codeBody])
        #expect(kinds("```", state: inside) == [.codeBody])
        #expect(kinds("````", state: inside) == [.fenceMarker])
    }

    /// The line that opens an HTML block belongs to the block, like a fence's
    /// opening line — otherwise the block starts one line late.
    @Test("An HTML block starts on the line that opens it")
    func htmlBlockOpener() {
        #expect(kinds("<div>") == [.codeBody])
        // Type 7 cannot interrupt a paragraph, so the same line is prose there.
        #expect(kinds("<kbd>") == [.codeBody])
        #expect(!kinds("<kbd>", paragraphOpen: true).contains(.codeBody))
    }

    @Test("Checked and unchecked boxes are coloured differently")
    func taskBoxState() {
        #expect(kinds("- [ ] todo").contains(.taskBox(checked: false)))
        #expect(kinds("- [X] done").contains(.taskBox(checked: true)))
        #expect(SourceTheme.attributes(for: .taskBox(checked: true))[.foregroundColor] as? NSColor
                != SourceTheme.attributes(for: .taskBox(checked: false))[.foregroundColor] as? NSColor)
    }

    /// SPEC 12: the budget is per keystroke, and this line is re-tokenized on
    /// every one of them. Each of these was quadratic — 4,631 ms at 20,000
    /// asterisks, 1,451 ms at 8,000 unmatched brackets.
    @Test("Unmatched delimiter runs cost linear time, not quadratic")
    func delimiterRunsAreLinear() {
        let cases = [
            "asterisks": "x " + String(repeating: "*", count: 3_000),
            "dollars": String(repeating: "$a ", count: 1_000),
            "brackets": String(repeating: "[", count: 3_000),
            "backticks": String(repeating: "`a ", count: 1_000),
        ]
        for (name, line) in cases {
            let elapsed = cpuMilliseconds { _ = MarkdownTokenizer.tokens(for: line, state: .none) }
            #expect(elapsed < 16.0, "\(name) took \(String(format: "%.1f", elapsed)) ms")
        }
        // Past the guard a line keeps its block-level treatment and drops the
        // inline pass, which is the only unbounded part.
        let huge = "# " + String(repeating: "a *b* ", count: 1_000)
        let kinds = MarkdownTokenizer.tokens(for: huge, state: .none).map(\.kind)
        #expect(kinds.contains(.headingMarker) && kinds.contains(.heading))
        #expect(!kinds.contains(.emphasis))
    }
}

@MainActor
@Suite("Source theme (§5.1)")
struct SourceThemeTests {
    /// The brief is explicit: the right pane stays a monospace grid, so nothing
    /// may change size or family — only colour, weight, italic, underline and
    /// strikethrough.
    @Test("No token changes the font size or leaves the monospace family")
    func gridIntact() {
        let kinds: [TokenKind] = [
            .heading, .headingMarker, .emphasisMarker, .strong, .emphasis, .strongEmphasis,
            .strikethrough, .inlineCode, .fenceMarker, .fenceInfo, .codeBody,
            .linkMarker, .linkLabel, .linkURL, .wikiMarker, .wikiLink,
            .listMarker, .taskBox(checked: true), .taskBox(checked: false), .quoteMarker, .callout(.note), .tableStructure,
            .mathDelimiter, .math, .footnote, .frontMatter, .hardBreak,
        ]
        for kind in kinds {
            guard let font = SourceTheme.attributes(for: kind)[.font] as? NSFont else { continue }
            #expect(font.pointSize == Editor.baseFont.pointSize, "\(kind) changed the size")
            #expect(font.isFixedPitch, "\(kind) left the monospace family")
        }
    }
}

@MainActor
@Suite("Incremental highlighting (§5.2)")
struct SourceHighlighterTests {
    private func document(_ text: String) -> Document {
        Document(file: TextFile(text: text))
    }

    private func colour(_ storage: NSTextStorage, at index: Int) -> NSColor? {
        storage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
    }

    private func hasCodeBackground(_ storage: NSTextStorage, line: Int) -> Bool {
        let ns = storage.string as NSString
        let starts = SourceHighlighter.lineStarts(in: ns)
        guard line < starts.count else { return false }
        return storage.attribute(.backgroundColor, at: starts[line], effectiveRange: nil) != nil
    }

    private let wide = NSRange(location: 0, length: Int.max / 2)

    /// Every character must carry the base attributes at least: text with no
    /// `.foregroundColor` draws black, and with no `.font` falls back to
    /// 12-point Helvetica, which also changes the line's height (§5, §11).
    private func expectFullyAttributed(
        _ storage: NSTextStorage, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        var covered = 0
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) {
            attributes, range, _ in
            guard attributes[.foregroundColor] != nil, attributes[.font] != nil else { return }
            covered += range.length
        }
        #expect(covered == storage.length, comment ?? "unattributed characters remain",
                sourceLocation: sourceLocation)
    }

    /// Lets the off-screen settle pass run to completion (§5.2).
    private func drain(_ document: Document, spins: Int = 20_000) async {
        var turns = 0
        while document.highlighter.hasPendingLines, turns < spins {
            await Task.yield()
            turns += 1
        }
        #expect(!document.highlighter.hasPendingLines, "the settle pass never finished")
    }

    @Test("A full pass colours the document")
    func fullPass() {
        let doc = document("# Title\n\nSome **bold** text.\n")
        doc.highlighter.rebuild(doc.storage, visible: wide)
        #expect(colour(doc.storage, at: 0) != nil)
        #expect(colour(doc.storage, at: 2) == SourceTheme.heading)
    }

    /// SPEC 5.2: opening a fence at the top changes the class of every line
    /// beneath it, and with no carried state the rest keeps stale colouring.
    @Test("Opening a fence at the top recolours every line below it")
    func fenceToggleInvalidatesBelow() {
        // "gamma" is line 4 here, and line 5 once a line is inserted above it.
        let doc = document("alpha\n\nbeta\n\ngamma\n")
        doc.highlighter.rebuild(doc.storage, visible: wide)
        #expect(!hasCodeBackground(doc.storage, line: 4))

        doc.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "```\n")
        doc.highlighter.edited(doc.storage, range: NSRange(location: 0, length: 4),
                               changeInLength: 4, visible: wide)

        #expect(hasCodeBackground(doc.storage, line: 5), "lines below the fence must become code")

        // …and closing it again must put them back.
        doc.storage.replaceCharacters(in: NSRange(location: 0, length: 4), with: "")
        doc.highlighter.edited(doc.storage, range: NSRange(location: 0, length: 0),
                               changeInLength: -4, visible: wide)
        #expect(!hasCodeBackground(doc.storage, line: 4))
    }

    /// The convergence rule: an ordinary edit must not re-scan the document.
    @Test("An edit in the middle stops as soon as the state matches")
    func convergesEarly() {
        let body = (1...400).map { "Paragraph \($0).\n\n" }.joined()
        let doc = document(body)
        doc.highlighter.rebuild(doc.storage, visible: wide)

        let middle = (doc.storage.string as NSString).range(of: "Paragraph 200.")
        doc.storage.replaceCharacters(in: NSRange(location: middle.location, length: 0), with: "X")
        doc.highlighter.edited(doc.storage, range: NSRange(location: middle.location, length: 1),
                               changeInLength: 1,
                               visible: NSRange(location: middle.location, length: 200))

        #expect(doc.highlighter.linesScannedLastPass < 20,
                "scanned \(doc.highlighter.linesScannedLastPass) lines for a one-character edit")
    }

    @Test("Inserting and deleting lines keeps the cache aligned")
    func cacheRealignment() {
        let doc = document("alpha\n\n```\ncode\n```\n\nomega\n")
        doc.highlighter.rebuild(doc.storage, visible: wide)
        #expect(!hasCodeBackground(doc.storage, line: 6))

        // Insert two lines at the top; the fence moves down but still closes.
        doc.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "new\n\n")
        doc.highlighter.edited(doc.storage, range: NSRange(location: 0, length: 5),
                               changeInLength: 5, visible: wide)
        #expect(!hasCodeBackground(doc.storage, line: 8), "omega must not become code")
        #expect(hasCodeBackground(doc.storage, line: 5), "the fenced line must still be code")
    }

    /// SPEC 5.2: the scan is told the whole edited range, not where it began.
    /// Given only the location it converged *inside* its own edit: pasting
    /// three lines over the middle of eight left the last two of them carrying
    /// no attributes at all — 12-point Helvetica black, invisible on a dark
    /// appearance.
    @Test("A multi-line paste paints every line it wrote")
    func multiLinePaste() {
        let doc = document("a\nb\nc\nd\ne\nf\ng\nh\n")
        doc.highlighter.rebuild(doc.storage, visible: wide)

        // "b\nc\nd\n" out, three lines in — as an attributeless string, which is
        // what a paste puts in the storage. Every one of them ends up in the
        // same block state as the line above, so nothing but the edited range
        // itself keeps the scan from converging before it has painted them.
        let pasted = "L1\nL2\nL3\n"
        doc.storage.replaceCharacters(in: NSRange(location: 2, length: 6),
                                      with: NSAttributedString(string: pasted))
        doc.highlighter.edited(doc.storage, range: NSRange(location: 2, length: pasted.utf16.count),
                               changeInLength: pasted.utf16.count - 6, visible: wide)

        #expect(doc.text == "a\n" + pasted + "e\nf\ng\nh\n")
        expectFullyAttributed(doc.storage, "the pasted lines are in 12-point Helvetica")
    }

    /// SPEC 5.2: an edit cancels the settle pass, and a scan that converges
    /// early proves the states below match — not that anything ever painted
    /// them. With no scroll hook to rescue those lines, dropping the pending
    /// mark left the tail of a long document unattributed for good.
    @Test("An edit during the settle pass does not abandon the off-screen tail")
    func settleSurvivesAnInterruptingEdit() async {
        let doc = document((1...600).map { "Paragraph \($0).\n\n" }.joined())
        let narrow = NSRange(location: 0, length: 40)
        doc.highlighter.rebuild(doc.storage, visible: narrow)
        #expect(doc.highlighter.hasPendingLines, "the tail must start out unpainted")

        doc.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "x")
        doc.highlighter.edited(doc.storage, range: NSRange(location: 0, length: 1),
                               changeInLength: 1, visible: narrow)

        await drain(doc)
        expectFullyAttributed(doc.storage)
    }

    /// SPEC 13: the pane breaks lines where the parser does — LF, CRLF and a
    /// lone CR. Splitting on LF alone left the CR inside the line body, where
    /// `closesFence` never matched it: the fence stayed open and the rest of
    /// the file was painted as code while the preview rendered it as prose.
    @Test("A CRLF fence closes, and a lone CR is a line break")
    func crlfLineModel() {
        #expect(SourceHighlighter.lineStarts(in: "a\r\nb\rc\nd" as NSString) == [0, 3, 5, 7])

        let doc = document("intro\r\n```swift\r\nlet a = 1\r\n```\r\nprose after\r\n")
        doc.highlighter.rebuild(doc.storage, visible: wide)
        #expect(hasCodeBackground(doc.storage, line: 2), "the fenced line must be code")
        #expect(!hasCodeBackground(doc.storage, line: 4), "the fence must close on a CRLF file")
    }

    /// SPEC 5.2: the front-matter extent lives outside the per-line state, so
    /// a change to where the block starts leaves every line above the edit
    /// painted as metadata that no longer is.
    @Test("Moving the front-matter fence repaints the lines above the edit")
    func frontMatterExtentInvalidates() {
        let doc = document("---\ntitle: x\nauthor: y\ndate: z\n---\nbody\n")
        doc.highlighter.rebuild(doc.storage, visible: wide)
        let title = (doc.text as NSString).range(of: "title")
        #expect(colour(doc.storage, at: title.location) == SourceTheme.metadata)

        // Break the *closing* fence, three lines below the first metadata line:
        // the block is gone, so lines the edit never touched stop being metadata.
        let close = (doc.text as NSString).range(of: "---\nbody")
        doc.storage.replaceCharacters(in: NSRange(location: close.location + 2, length: 1), with: "x")
        doc.highlighter.edited(doc.storage,
                               range: NSRange(location: close.location + 2, length: 1),
                               changeInLength: 0, visible: wide)

        #expect(colour(doc.storage, at: title.location) != SourceTheme.metadata,
                "with no closing fence there is no front matter, above the edit as much as below")
    }

    /// SPEC 13: `---` is also a thematic break, and the scanner validates the
    /// block before claiming it. A second, unvalidated copy of that rule in the
    /// highlighter greyed everything down to the next `---` as metadata while
    /// the preview rendered it normally.
    @Test("A leading thematic break is not front matter")
    func leadingThematicBreakIsNotMetadata() {
        let doc = document("---\n\nJust prose here.\n\n---\n\nMore prose.\n")
        doc.highlighter.rebuild(doc.storage, visible: wide)
        let prose = (doc.text as NSString).range(of: "Just prose")
        #expect(colour(doc.storage, at: prose.location) != SourceTheme.metadata)
    }

    /// SPEC 2.4: the cache is on the document precisely so a tab switch is not
    /// a repaint. Clearing it on every bind made a 5 MB file freeze the main
    /// thread for about four seconds inside `NSMutableRLEArray`.
    @Test("Rebinding a tab repaints nothing when the text has not changed")
    func rebindReusesTheCache() {
        let doc = document((1...300).map { "Paragraph \($0) with **bold**.\n\n" }.joined())
        doc.highlighter.rebuild(doc.storage, visible: wide)
        #expect(doc.highlighter.linesScannedLastPass > 500)

        doc.highlighter.rebuild(doc.storage, visible: wide)
        #expect(doc.highlighter.linesScannedLastPass == 0, "a rebind must not repaint")
    }

    /// SPEC 9.3: an external reload swaps the whole buffer, which is the one
    /// edit a background tab's highlighter never hears about — and a
    /// replacement of the same length is indistinguishable from no change at
    /// all, so the cache has to be dropped explicitly.
    @Test("A wholesale reload invalidates the cache, even at the same length")
    func reloadDropsTheCache() {
        let doc = document("plain text\n")
        doc.highlighter.rebuild(doc.storage, visible: wide)
        #expect(colour(doc.storage, at: 2) != SourceTheme.heading)

        doc.replaceText("# Headings\n")            // same length, different text
        doc.highlighter.rebuild(doc.storage, visible: wide)

        #expect(colour(doc.storage, at: 2) == SourceTheme.heading)
    }

    /// SPEC 5: the base attributes are the floor the tokenizer layers over, and
    /// re-stamping them on a rebind would flatten the storage — wiping the
    /// colouring the cache exists to keep.
    @Test("Colouring survives a round trip through another tab")
    func colouringSurvivesRebinding() {
        let first = document("# Title\n\nbody\n")
        let second = document("plain\n")
        let editor = Editor(document: first)
        #expect(colour(first.storage, at: 2) == SourceTheme.heading)

        editor.bind(to: second, selection: NSRange(location: 0, length: 0))
        editor.bind(to: first, selection: NSRange(location: 0, length: 0))

        #expect(colour(first.storage, at: 2) == SourceTheme.heading)
        expectFullyAttributed(first.storage)
    }

    /// §5.1, and the M9 review's critical finding: SwiftUI drops the source
    /// pane whenever the view mode leaves Split, so `SourceEditor.makeNSView`
    /// builds a *second* `Editor` over a document that is already highlighted.
    /// `Editor.init` used to attach the document before setting `textView.font`
    /// and `textView.textColor`, both of which are `NSText` whole-storage
    /// setters — so two menu clicks (View ▸ Rendered Only, View ▸ Split) left
    /// every glyph plain black regular monospace, with no route back short of
    /// reopening the file. Measured before the fix: the heading's colour came
    /// back as `System textColor` and its font as the regular face.
    @Test("A second editor over the same document does not wipe its colouring")
    func aSecondEditorKeepsTheColouring() {
        let doc = document("# Title\n\nbody with `code` in it.\n")
        let first = Editor(document: doc)
        // A headless editor reports an empty viewport, so `bind` painted the
        // first line and left the rest to the settle pass (§5.2). Paint the
        // lot: a fully coloured buffer is the state a real pane is in when the
        // reader leaves Split and comes back.
        doc.highlighter.invalidate()
        doc.highlighter.rebuild(doc.storage, visible: wide)
        _ = first
        #expect(colour(doc.storage, at: 2) == SourceTheme.heading)
        let bold = doc.storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont

        let second = Editor(document: doc)
        _ = second

        #expect(colour(doc.storage, at: 2) == SourceTheme.heading,
                "the heading lost its colour when the pane was rebuilt")
        #expect(doc.storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont == bold,
                "the heading lost its bold face when the pane was rebuilt")
        // The code span is the sharpest witness: its *background* survived the
        // bug (a whole-storage `.foregroundColor` write leaves `.backgroundColor`
        // alone), so only the foreground tells a repaired storage from a wiped one.
        let span = (doc.storage.string as NSString).range(of: "code")
        #expect(colour(doc.storage, at: span.location) == SourceTheme.code)
        expectFullyAttributed(doc.storage)
    }

    /// SPEC 12, at the size that hurts: the scan converges in a line or two,
    /// but it used to sit behind an O(n) prefix — `lineStarts` was rebuilt over
    /// the whole buffer on every keystroke, which measured 35 ms per keystroke
    /// here and 45 ms on 5 MB. The line model is spliced now.
    @Test("A keystroke in a 40k-line document does not pay for the whole buffer")
    func keystrokeDoesNotScaleWithTheDocument() {
        let body = (1...20_000).map { "Paragraph \($0) with **bold**.\n\n" }.joined()
        let doc = document(body)
        let ns = doc.storage.string as NSString
        #expect(SourceHighlighter.lineStarts(in: ns).count >= 40_000)
        // Painted in full, so no keystroke below pays a settle debt.
        doc.highlighter.rebuild(doc.storage, visible: wide)
        #expect(!doc.highlighter.hasPendingLines)

        let target = ns.range(of: "Paragraph 10000").location
        let visible = NSRange(location: target, length: 2_000)
        var worst = 0.0
        for _ in 0..<10 {
            doc.storage.replaceCharacters(in: NSRange(location: target, length: 0), with: "x")
            worst = max(worst, cpuMilliseconds {
                doc.highlighter.edited(doc.storage, range: NSRange(location: target, length: 1),
                                       changeInLength: 1, visible: visible)
            })
        }
        #expect(worst < 16.0, "worst keystroke pass was \(String(format: "%.1f", worst)) ms")
    }

    /// SPEC 5.2 / SPEC 12: under 16 ms for the synchronous visible-range pass
    /// on a 10,000-line document.
    @Test("A keystroke in a 10k-line document stays inside the budget")
    func keystrokeBudget() {
        let body = (1...5000).map { "Paragraph \($0) with some **bold** and `code`.\n\n" }.joined()
        let doc = document(body)
        let ns = doc.storage.string as NSString
        #expect(SourceHighlighter.lineStarts(in: ns).count >= 10_000)
        doc.highlighter.rebuild(doc.storage, visible: wide)

        let target = ns.range(of: "Paragraph 2500")
        let visible = NSRange(location: target.location, length: 2_000)

        var worst = 0.0
        for _ in 0..<10 {
            let at = target.location
            doc.storage.replaceCharacters(in: NSRange(location: at, length: 0), with: "x")
            worst = max(worst, cpuMilliseconds {
                doc.highlighter.edited(doc.storage, range: NSRange(location: at, length: 1),
                                       changeInLength: 1, visible: visible)
            })
        }
        #expect(worst < 16.0, "worst keystroke pass was \(String(format: "%.1f", worst)) ms")
    }
}

@MainActor
@Suite("Theme adapts to appearance (§11)")
struct SourceThemeAppearanceTests {
    private func resolve(_ colour: NSColor, _ name: NSAppearance.Name) -> NSColor {
        var out = colour
        NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
            out = colour.usingColorSpace(.sRGB) ?? colour
        }
        return out
    }

    private func luminance(_ colour: NSColor) -> Double {
        func channel(_ v: CGFloat) -> Double {
            let v = Double(v)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(colour.redComponent)
             + 0.7152 * channel(colour.greenComponent)
             + 0.0722 * channel(colour.blueComponent)
    }

    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// Composited over the background before measuring: half of these are
    /// partly transparent, and measuring the unblended colour scores
    /// `tertiaryLabelColor` at 21:1 against white — the flattering answer that
    /// let a 1.88:1 marker colour through.
    private func flatten(_ colour: NSColor, over background: NSColor) -> NSColor {
        let alpha = colour.alphaComponent
        return NSColor(
            srgbRed: colour.redComponent * alpha + background.redComponent * (1 - alpha),
            green: colour.greenComponent * alpha + background.greenComponent * (1 - alpha),
            blue: colour.blueComponent * alpha + background.blueComponent * (1 - alpha),
            alpha: 1
        )
    }

    /// Every colour the pane draws *text* in. `marker` carries heading hashes,
    /// emphasis markers, fence markers, table pipes, delimiter rows and link
    /// URLs — content, not chrome — so it belongs here, and left out it sat at
    /// 1.88:1 in light and 2.26:1 in dark.
    private var palette: [(String, NSColor)] {
        [("heading", SourceTheme.heading), ("code", SourceTheme.code), ("link", SourceTheme.link),
         ("wiki", SourceTheme.wiki), ("list", SourceTheme.list), ("quote", SourceTheme.quote),
         ("maths", SourceTheme.maths), ("footnote", SourceTheme.footnote),
         ("marker", SourceTheme.marker), ("metadata", SourceTheme.metadata),
         ("taskDone", SourceTheme.taskDone)]
            + CalloutKind.allCases.map { ("callout \($0.rawValue)", SourceTheme.accent($0)) }
    }

    /// The two backgrounds. A 3:1 rule makes no sense for a tint drawn *behind*
    /// text — it would have to fight the text to pass — but an invisible one
    /// marks nothing, and trailing spaces have no other mark at all (§5.1).
    private var tints: [(String, NSColor)] {
        [("codeBack", SourceTheme.codeBack), ("hardBreak", SourceTheme.hardBreak)]
    }

    /// A screenshot cannot prove this — switching the system appearance did not
    /// reach the app when I tried — so resolve each colour against both
    /// appearances directly.
    @Test("Every syntax colour actually changes between light and dark")
    func coloursAdapt() {
        for (name, colour) in palette + tints {
            let light = resolve(colour, .aqua)
            let dark = resolve(colour, .darkAqua)
            #expect(light != dark, "\(name) is the same in both appearances")
        }
    }

    @Test("Every syntax colour stays legible against its own background")
    func coloursAreLegible() {
        for (name, colour) in palette {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let background = resolve(.textBackgroundColor, appearance)
                let ratio = contrast(flatten(resolve(colour, appearance), over: background),
                                     background)
                #expect(ratio >= 3.0,
                        "\(name) is \(String(format: "%.2f", ratio)):1 in \(appearance.rawValue)")
            }
        }
    }

    @Test("The background tints are visible without competing with the text")
    func tintsAreVisible() {
        for (name, colour) in tints {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let background = resolve(.textBackgroundColor, appearance)
                let ratio = contrast(flatten(resolve(colour, appearance), over: background),
                                     background)
                #expect(ratio >= 1.05 && ratio <= 2.5,
                        "\(name) is \(String(format: "%.2f", ratio)):1 in \(appearance.rawValue)")
            }
        }
    }

    /// Each accent is its own hue, which luminance contrast cannot measure —
    /// so this asserts only that no two of them are the same colour.
    @Test("Callout accents are five distinct colours in both appearances")
    func calloutAccentsDiffer() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let resolved = CalloutKind.allCases.map {
                resolve(SourceTheme.accent($0), appearance).description
            }
            #expect(Set(resolved).count == CalloutKind.allCases.count,
                    "two callout accents are identical in \(appearance.rawValue)")
        }
    }
}


@MainActor
@Suite("Incremental highlighting equals a full rebuild (§5.2, §13)")
struct HighlightingDifferentialTests {
    /// SplitMix64. The system generator is not reproducible, and a failing case
    /// is worth nothing if it cannot be replayed from the seed in the message.
    private struct Seeded {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func int(_ bound: Int) -> Int {
            bound <= 0 ? 0 : Int(next() % UInt64(bound))
        }

        mutating func pick<T>(_ items: [T]) -> T { items[int(items.count)] }
    }

    /// One of every construct §5.1 paints, plus the lines that change what the
    /// ones around them mean: fences, front-matter fences, HTML openers, setext
    /// underlines and unbalanced delimiters.
    private static let pool = [
        "# Heading", "Some *prose* with `code` and $x^2$ in it.", "",
        "```swift", "let a = 1", "```", "~~~", "---", "...", "title: value",
        "> quoted", "> [!NOTE] callout", "- [ ] task", "- [x] done", "1. ordered",
        "| a | b |", "|---|:--|", "<div>", "</div>", "<kbd>x</kbd> inline",
        "    indented code", "A [link](http://example.com) and a [[Wiki|Link]].",
        "[^note]: the body", "trailing spaces  ", "$$", "**bold** and ~~struck~~",
        "Setext title", "===", "a ** b ` c",
    ]

    private static let inserts = [
        "x", "\n", "\r\n", "\r", "```\n", "---\n", "L1\nL2\nL3\n", " ", "*", "`",
        "# ", "> ", "title: x\n", "===\n", "a\r\nb\r\nc\r\n", "",
    ]

    private func text(_ random: inout Seeded) -> String {
        let uniform = random.pick(["\n", "\r\n", "\r"])
        let mixed = random.int(4) == 0
        var out = ""
        for _ in 0..<(6 + random.int(20)) {
            out += random.pick(Self.pool)
            out += mixed ? random.pick(["\n", "\r\n", "\r"]) : uniform
        }
        return out
    }

    /// Insertions, deletions and replacements, at the very start, the very end
    /// and everywhere between — including the line splits and joins that move
    /// every cached state below them.
    private func edit(in text: NSString, _ random: inout Seeded) -> (NSRange, String) {
        let length = text.length
        switch random.int(7) {
        case 0:
            return (NSRange(location: 0, length: 0), random.pick(Self.inserts))
        case 1:
            return (NSRange(location: length, length: 0), random.pick(Self.inserts))
        case 2:
            let start = random.int(length + 1)
            return (NSRange(location: start, length: random.int(length - start + 1)), "")
        case 3:
            let start = random.int(length + 1)
            return (NSRange(location: start, length: random.int(min(20, length - start + 1))),
                    random.pick(Self.pool) + random.pick(["\n", "\r\n", ""]))
        case 4:
            // Split a line.
            return (NSRange(location: random.int(length + 1), length: 0), "\n")
        case 5:
            // Join two, by deleting whatever single character is there — a
            // terminator as often as not.
            guard length > 0 else { return (NSRange(location: 0, length: 0), "\n") }
            return (NSRange(location: random.int(length), length: 1), "")
        default:
            return (NSRange(location: random.int(length + 1), length: 0),
                    random.pick(Self.inserts))
        }
    }

    /// Every attribute of every character, as one comparable string apiece.
    private func signature(_ storage: NSTextStorage) -> [String] {
        (0..<storage.length).map { index in
            let attributes = storage.attributes(at: index, effectiveRange: nil)
            return attributes.keys.sorted { $0.rawValue < $1.rawValue }
                .map { "\($0.rawValue)=\(attributes[$0]!)" }
                .joined(separator: " ")
        }
    }

    private func divergence(_ live: NSTextStorage, _ reference: NSTextStorage) -> String? {
        guard live.length == reference.length else {
            return "length \(live.length) against \(reference.length)"
        }
        let (a, b) = (signature(live), signature(reference))
        guard let index = a.indices.first(where: { a[$0] != b[$0] }) else { return nil }
        let context = (reference.string as NSString).substring(
            with: NSRange(location: max(0, index - 20), length: min(40, reference.length - max(0, index - 20)))
        )
        return """
            at \(index) in …\(context.debugDescription)…
              incremental: \(a[index])
              rebuilt:     \(b[index])
            """
    }

    /// SPEC 13: the property that makes §5.2's convergence rule safe to trust.
    /// Applying edits one at a time must leave exactly the attributes a full
    /// pass over the final text would — four distinct classes of divergence
    /// hid behind "it looks right on screen".
    private func check(seed: UInt64, edits: Int, visible: NSRange, settle: Bool) async -> String? {
        var random = Seeded(state: seed)
        let live = Document(file: TextFile(text: text(&random)))
        live.highlighter.rebuild(live.storage, visible: visible)

        for step in 0..<edits {
            let (range, insertion) = edit(in: live.storage.string as NSString, &random)
            let inserted = (insertion as NSString).length
            live.storage.replaceCharacters(in: range, with: insertion)
            live.highlighter.edited(live.storage,
                                    range: NSRange(location: range.location, length: inserted),
                                    changeInLength: inserted - range.length,
                                    visible: visible)
            if settle {
                var turns = 0
                while live.highlighter.hasPendingLines, turns < 20_000 {
                    await Task.yield()
                    turns += 1
                }
            }

            let reference = Document(file: TextFile(text: live.text))
            reference.highlighter.rebuild(reference.storage,
                                          visible: NSRange(location: 0, length: Int.max / 2))
            if let report = divergence(live.storage, reference.storage) {
                return "seed \(seed), edit \(step + 1) of \(edits): \(report)"
            }
        }
        return nil
    }

    @Test("A hundred edit sequences leave what a rebuild would, with everything visible")
    func matchesWithEverythingVisible() async {
        for seed in UInt64(1)...100 {
            let report = await check(seed: seed, edits: 6,
                                     visible: NSRange(location: 0, length: Int.max / 2),
                                     settle: false)
            #expect(report == nil, "\(report ?? "")")
            if report != nil { return }
        }
    }

    /// The same, with a viewport that holds two lines: everything else has to
    /// come from the settle pass, which is where the tail was being dropped.
    @Test("…and with a two-line viewport, once the settle pass has run")
    func matchesThroughTheSettlePass() async {
        for seed in UInt64(1)...30 {
            let report = await check(seed: seed, edits: 4,
                                     visible: NSRange(location: 0, length: 24),
                                     settle: true)
            #expect(report == nil, "\(report ?? "")")
            if report != nil { return }
        }
    }
}
