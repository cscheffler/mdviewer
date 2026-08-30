import AppKit
import Testing
@testable import AppCore

@MainActor
@Suite("Source tokenizer (§5.1)")
struct TokenizerTests {
    private func kinds(_ line: String, state: BlockState = .none) -> [TokenKind] {
        MarkdownTokenizer.tokens(for: line, state: state).map(\.kind)
    }

    private func text(_ line: String, _ kind: TokenKind, state: BlockState = .none) -> String? {
        guard let token = MarkdownTokenizer.tokens(for: line, state: state).first(where: { $0.kind == kind })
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
        #expect(kinds("- [x] done").contains(.taskBox))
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
            .listMarker, .taskBox, .quoteMarker, .callout(.note), .tableStructure,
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
        doc.highlighter.edited(doc.storage, range: NSRange(location: 0, length: 4), visible: wide)

        #expect(hasCodeBackground(doc.storage, line: 5), "lines below the fence must become code")

        // …and closing it again must put them back.
        doc.storage.replaceCharacters(in: NSRange(location: 0, length: 4), with: "")
        doc.highlighter.edited(doc.storage, range: NSRange(location: 0, length: 0), visible: wide)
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
        doc.highlighter.edited(doc.storage, range: NSRange(location: 0, length: 5), visible: wide)
        #expect(!hasCodeBackground(doc.storage, line: 8), "omega must not become code")
        #expect(hasCodeBackground(doc.storage, line: 5), "the fenced line must still be code")
    }

    /// SPEC 5.2 / SPEC 12: under 16 ms for the synchronous visible-range pass
    /// on a 10,000-line document.
    @Test("A keystroke in a 10k-line document stays inside the budget")
    func keystrokeBudget() {
        let body = (1...5000).map { "Paragraph \($0) with some **bold** and `code`.\n\n" }.joined()
        let doc = document(body)
        let ns = doc.storage.string as NSString
        #expect(SourceHighlighter.lineStarts(in: ns).count >= 10_000)
        doc.highlighter.rebuild(doc.storage, visible: NSRange(location: 0, length: 2_000))

        let target = ns.range(of: "Paragraph 2500")
        let visible = NSRange(location: target.location, length: 2_000)

        var worst = 0.0
        for _ in 0..<10 {
            let at = target.location
            doc.storage.replaceCharacters(in: NSRange(location: at, length: 0), with: "x")
            let start = DispatchTime.now().uptimeNanoseconds
            doc.highlighter.edited(doc.storage, range: NSRange(location: at, length: 1), visible: visible)
            worst = max(worst, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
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

    private var palette: [(String, NSColor)] {
        [("heading", SourceTheme.heading), ("code", SourceTheme.code), ("link", SourceTheme.link),
         ("wiki", SourceTheme.wiki), ("list", SourceTheme.list), ("quote", SourceTheme.quote),
         ("maths", SourceTheme.maths), ("footnote", SourceTheme.footnote)]
    }

    /// A screenshot cannot prove this — switching the system appearance did not
    /// reach the app when I tried — so resolve each colour against both
    /// appearances directly.
    @Test("Every syntax colour actually changes between light and dark")
    func coloursAdapt() {
        for (name, colour) in palette {
            let light = resolve(colour, .aqua)
            let dark = resolve(colour, .darkAqua)
            #expect(light != dark, "\(name) is the same in both appearances")
        }
    }

    @Test("Every syntax colour stays legible against its own background")
    func coloursAreLegible() {
        for (name, colour) in palette {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let text = resolve(colour, appearance)
                let background = resolve(.textBackgroundColor, appearance)
                let ratio = contrast(text, background)
                #expect(ratio >= 3.0,
                        "\(name) is \(String(format: "%.2f", ratio)):1 in \(appearance.rawValue)")
            }
        }
    }

    @Test("Callout accents adapt too")
    func calloutAccentsAdapt() {
        for kind in CalloutKind.allCases {
            let accent = SourceTheme.accent(kind)
            #expect(resolve(accent, .aqua) != resolve(accent, .darkAqua), "\(kind) does not adapt")
        }
    }
}
