import Foundation
import Testing
import WebKit
@testable import AppCore

/// Exercises bridge.js in a real WKWebView. The morph is the one part of §4.2
/// that Swift tests cannot reach, and it is exactly the part the preview
/// budget depends on.
@MainActor
@Suite("Preview bridge morph")
struct PreviewBridgeTests {
    /// Held for the lifetime of each test: WKWebView keeps only a weak
    /// reference to a scheme handler.
    private static nonisolated(unsafe) var handlers: [PreviewSchemeHandler] = []

    private func loadedWebView(width: CGFloat = 600, height: CGFloat = 0) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        Self.handlers.append(handler)
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: height),
                                configuration: configuration)
        webView.load(URLRequest(url: PreviewSchemeHandler.shellURL))
        for _ in 0..<300 {
            if webView.isLoading == false,
               let ready = try? await webView.evaluateJavaScript(
                   "typeof window.mdv === 'object' && typeof katex === 'object' && typeof hljs === 'object'"),
               ready as? Bool == true {
                return webView
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("preview shell did not finish loading")
        return webView
    }

    /// Mirrors `PreviewPane.Coordinator.apply`: keys and lines for every block,
    /// markup only for the ones the page cannot already have.
    private func apply(
        _ blocks: [RenderedBlock], to webView: WKWebView, knowing known: [String] = []
    ) async throws -> Int {
        var have: [String: Int] = [:]
        for key in known { have[key, default: 0] += 1 }
        var sent: [String: Int] = [:]
        var html: [String: String] = [:]
        for block in blocks {
            sent[block.key, default: 0] += 1
            if sent[block.key, default: 0] > have[block.key, default: 0] {
                html[block.key] = block.html
            }
        }
        let payload: [String: Any] = [
            "keys": blocks.map(\.key), "lines": blocks.map(\.line), "html": html,
        ]
        let report = try await webView.callAsyncJavaScript(
            "return window.mdv.apply(payload);",
            arguments: ["payload": payload],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]
        #expect(report?["missing"] as? Int == 0, "every unmatched block needs its markup")
        return report?["inserted"] as? Int ?? -1
    }

    @discardableResult
    private func apply(_ source: String, to webView: WKWebView) async throws -> [String] {
        let blocks = MarkdownPipeline.render(source).blocks
        _ = try await apply(blocks, to: webView)
        return blocks.map(\.key)
    }

    private func marks(of webView: WKWebView) async throws -> [String] {
        let script = """
        Array.from(document.getElementById('content').children)
             .map(el => el.getAttribute('data-mark') ?? '-')
        """
        return (try await webView.evaluateJavaScript(script)) as? [String] ?? []
    }

    @Test("Blocks render into the DOM")
    func rendersBlocks() async throws {
        let webView = try await loadedWebView()
        _ = try await apply("# One\n\nTwo\n", to: webView)
        let count = try await webView.evaluateJavaScript(
            "document.getElementById('content').children.length"
        ) as? Int
        #expect(count == 2)
    }

    /// SPEC 4.2: identity is the content hash, so a pure line shift must move
    /// no DOM node. This is what keeps KaTeX and highlight.js incremental.
    @Test("Inserting a line at the top preserves every existing DOM node")
    func lineShiftPreservesNodes() async throws {
        let webView = try await loadedWebView()
        // §14's done-when says 200 blocks, and the cost of the morph is the
        // thing being measured.
        let body = (1...200).map { "Paragraph \($0).\n\n" }.joined()
        _ = try await apply(body, to: webView)

        // Tag the live nodes; a tag survives only if the node itself survives.
        _ = try await webView.evaluateJavaScript("""
        Array.from(document.getElementById('content').children)
             .forEach((el, i) => el.setAttribute('data-mark', 'm' + i));
        """)

        _ = try await apply("\n" + body, to: webView)

        let after = try await marks(of: webView)
        #expect(after == (0..<200).map { "m\($0)" }, "every node should have survived the line shift")

        // …and their line attributes should have been patched, not left stale.
        let firstLine = try await webView.evaluateJavaScript(
            "document.getElementById('content').firstElementChild.getAttribute('data-src-line')"
        ) as? String
        #expect(firstLine == "2")
    }

    @Test("Editing one block replaces only that block")
    func editReplacesOnlyChangedBlock() async throws {
        let webView = try await loadedWebView()
        _ = try await apply("Alpha.\n\nBeta.\n\nGamma.\n", to: webView)
        _ = try await webView.evaluateJavaScript("""
        Array.from(document.getElementById('content').children)
             .forEach((el, i) => el.setAttribute('data-mark', 'm' + i));
        """)

        _ = try await apply("Alpha.\n\nBeta EDITED.\n\nGamma.\n", to: webView)

        let after = try await marks(of: webView)
        #expect(after == ["m0", "-", "m2"], "only the edited block should be a fresh node")
    }

    /// SPEC 4.2: two identical blocks are disambiguated by document order.
    /// Keeping only the first node per key meant every later copy was destroyed
    /// and rebuilt on every render — and with it any typeset maths inside it.
    @Test("Duplicate blocks keep their own nodes")
    func duplicateBlocksSurvive() async throws {
        let webView = try await loadedWebView()
        let source = "Same.\n\nOther.\n\nSame.\n"
        let keys = try await apply(source, to: webView)
        #expect(keys[0] == keys[2], "the fixture must actually contain a duplicate")

        _ = try await webView.evaluateJavaScript("""
        Array.from(document.getElementById('content').children)
             .forEach((el, i) => el.setAttribute('data-mark', 'm' + i));
        """)

        let blocks = MarkdownPipeline.render(source).blocks
        let inserted = try await apply(blocks, to: webView, knowing: keys)

        #expect(try await marks(of: webView) == ["m0", "m1", "m2"])
        #expect(inserted == 0, "an unchanged document should insert nothing")
    }

    /// The payload carries markup only for blocks the page cannot already
    /// hold, so a one-block edit does not re-send the document (§12).
    @Test("Only changed blocks need their markup sent")
    func payloadCarriesOnlyNewBlocks() async throws {
        let webView = try await loadedWebView()
        let before = MarkdownPipeline.render("Alpha.\n\nBeta.\n\nGamma.\n").blocks
        _ = try await apply(before, to: webView)

        let after = MarkdownPipeline.render("Alpha.\n\nBeta EDITED.\n\nGamma.\n").blocks
        let inserted = try await apply(after, to: webView, knowing: before.map(\.key))
        #expect(inserted == 1, "one edited block, one insert")

        let text = try await webView.evaluateJavaScript(
            "document.getElementById('content').textContent"
        ) as? String
        #expect(text == "Alpha.Beta EDITED.Gamma.")
    }

    /// SPEC 4.2: scroll position is preserved by re-anchoring across the morph.
    /// Looking the anchor up by `data-src-line` cannot work — the morph has just
    /// rewritten that attribute on every survivor, so the query finds a
    /// different block and the view jumps by exactly what re-anchoring exists to
    /// prevent (measured: scrollY 1200 -> 1018 on inserting a leading
    /// paragraph).
    @Test("Inserting a block above the viewport does not move the visible text")
    func scrollAnchorSurvivesInsertion() async throws {
        let webView = try await loadedWebView(height: 400)
        let body = (1...200).map { "Paragraph \($0).\n\n" }.joined()
        let keys = try await apply(body, to: webView)
        _ = try await webView.evaluateJavaScript("window.scrollTo(0, 1200); 0")

        let script = """
        (() => {
          for (const el of document.querySelectorAll('#content > *')) {
            const box = el.getBoundingClientRect();
            if (box.bottom > 0) return [el.textContent, Math.round(box.top)];
          }
          return null;
        })()
        """
        let before = try await webView.evaluateJavaScript(script) as? [Any]
        let anchorText = before?.first as? String ?? ""
        let anchorTop = before?.last as? Int ?? 0
        #expect(!anchorText.isEmpty)

        let blocks = MarkdownPipeline.render("New first paragraph.\n\n" + body).blocks
        _ = try await apply(blocks, to: webView, knowing: keys)

        let after = try await webView.evaluateJavaScript("""
        (() => {
          for (const el of document.querySelectorAll('#content > *')) {
            if (el.textContent === \(anchorText.debugDescription)) {
              return Math.round(el.getBoundingClientRect().top);
            }
          }
          return null;
        })()
        """) as? Int
        #expect(after != nil)
        #expect(abs((after ?? 0) - anchorTop) <= 1, "the anchored block must not move")
    }

    /// The other side of the same rule. Re-anchoring is right for an edit below
    /// the fold and wrong for a block prepended *above* a reader who is at the
    /// top: §8.3's Front Matter ▸ Show as Metadata inserts at index 0, and the
    /// restore scrolled the page down by exactly the new block's height to keep
    /// the old first block still. Verified in a real web view with the app's
    /// own shell — scrollY went 0 → 89, every metadata row landed above the
    /// viewport, and the setting looked completely inert.
    @Test("A block inserted above a reader at the top of the page is visible")
    func aPrependedBlockIsVisibleFromTheTop() async throws {
        let webView = try await loadedWebView(height: 400)
        let body = (1...60).map { "Paragraph \($0).\n\n" }.joined()
        let keys = try await apply(body, to: webView)
        #expect(try await webView.evaluateJavaScript("Math.round(window.scrollY)") as? Int == 0)

        let blocks = MarkdownPipeline.render("# Prepended metadata\n\n" + body).blocks
        _ = try await apply(blocks, to: webView, knowing: keys)

        let scrolled = try await webView.evaluateJavaScript("Math.round(window.scrollY)") as? Int
        #expect(scrolled == 0, "the page scrolled to \(scrolled ?? -1), hiding the new block")
        let top = try await webView.evaluateJavaScript(
            "Math.round(document.querySelector('#content > *').getBoundingClientRect().top)") as? Int
        #expect((top ?? -999) >= 0, "the new first block sits above the viewport")
    }

    /// §4.3's fast path sets custom properties in place and re-renders nothing,
    /// so the page keeps its pixel `scrollTop` while every block changes height.
    /// Measured in the running app: 16 → 24 px moved the preview three sections
    /// away from the source pane, and 24 → 15 px moved it seven — 28% of the
    /// document. Base size is the single likeliest live settings edit there is.
    @Test("A base-size change keeps the reader on the same line")
    func aRestyleKeepsTheLine() async throws {
        let webView = try await loadedWebView(height: 400)
        let body = (1...200).map { "Paragraph \($0).\n\n" }.joined()
        _ = try await apply(body, to: webView)
        _ = try await webView.evaluateJavaScript("window.scrollTo(0, 1200); 0")
        try await Task.sleep(for: .milliseconds(120))
        let before = try await webView.evaluateJavaScript("window.mdv.lineAtTop()") as? Double

        _ = try await webView.callAsyncJavaScript(
            "return window.mdv.style(vars);",
            arguments: ["vars": ["--base-size": "24px"]], in: nil, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(200))

        let after = try await webView.evaluateJavaScript("window.mdv.lineAtTop()") as? Double
        #expect(before != nil && after != nil)
        #expect(abs((after ?? 0) - (before ?? 0)) < 2,
                "the restyle moved the reader from line \(before ?? -1) to \(after ?? -1)")
    }
}

/// M2: the assets the scheme handler serves, and what the bridge does with them.
@MainActor
@Suite("Preview extensions")
struct PreviewExtensionsTests {
    private static nonisolated(unsafe) var handlers: [PreviewSchemeHandler] = []

    /// A loaded shell with nothing applied yet, so a test can install a probe
    /// before the document reaches the DOM.
    private func shell(width: CGFloat = 1200, height: CGFloat = 900,
                       documentDirectory: URL? = nil) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        handler.documentDirectory = documentDirectory
        Self.handlers.append(handler)
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: height),
                                configuration: configuration)
        webView.load(URLRequest(url: PreviewSchemeHandler.shellURL))

        for _ in 0..<300 {
            if webView.isLoading == false,
               let ready = try? await webView.evaluateJavaScript(
                   "typeof window.mdv === 'object' && typeof katex === 'object' && typeof hljs === 'object'"),
               ready as? Bool == true { return webView }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("preview shell did not finish loading")
        return webView
    }

    /// Mirrors `PreviewPane.Coordinator.apply`.
    @discardableResult
    private func apply(
        _ source: String, to webView: WKWebView,
        footnotes: FootnotePlacement = .endOfDocument,
        documentSaved: Bool = true,
        knowing known: [String] = []
    ) async throws -> [String] {
        let blocks = MarkdownPipeline.render(source).blocks
        var have: [String: Int] = [:]
        for key in known { have[key, default: 0] += 1 }
        var sent: [String: Int] = [:]
        var html: [String: String] = [:]
        for block in blocks {
            sent[block.key, default: 0] += 1
            if sent[block.key, default: 0] > have[block.key, default: 0] { html[block.key] = block.html }
        }
        let payload: [String: Any] = [
            "keys": blocks.map(\.key), "lines": blocks.map(\.line), "html": html,
            "footnoteMode": footnotes.rawValue, "documentSaved": documentSaved,
        ]
        _ = try await webView.callAsyncJavaScript(
            "return window.mdv.apply(payload);", arguments: ["payload": payload],
            contentWorld: .page
        )
        return blocks.map(\.key)
    }

    private func page(_ source: String, width: CGFloat = 1200,
                      footnotes: FootnotePlacement = .endOfDocument) async throws -> WKWebView {
        let webView = try await shell(width: width)
        try await apply(source, to: webView, footnotes: footnotes)
        return webView
    }

    private func query(_ webView: WKWebView, _ js: String) async throws -> String {
        let value = try await webView.evaluateJavaScript(js)
        return (value as? String) ?? String(describing: value ?? "")
    }

    private func isTrue(_ webView: WKWebView, _ js: String) async throws -> Bool {
        let answer = try await query(webView, js)
        return answer == "1" || answer == "true"
    }

    @Test("The scheme handler serves KaTeX and highlight.js from the bundle")
    func assetsLoad() async throws {
        let webView = try await page("# Hi\n")
        #expect(try await query(webView, "typeof katex.render") == "function")
        #expect(try await query(webView, "typeof hljs.highlightElement") == "function")
    }

    @Test("Inline and display maths are typeset by KaTeX")
    func mathsTypeset() async throws {
        let webView = try await page("Inline $x^2$ here.\n\n$$\\frac{a}{b}$$\n")
        // KaTeX replaces the TeX with its own markup.
        #expect(try await query(webView, "document.querySelectorAll('.katex').length") == "2")
        #expect(try await query(webView, "document.querySelectorAll('.katex-display').length") == "1")
    }

    @Test("Invalid TeX renders in red with its source visible, never blank")
    func brokenMathsIsVisible() async throws {
        let webView = try await page("Broken $\\frac{a}{$ here.\n")
        let text = try await query(webView, "document.getElementById('content').textContent")
        #expect(!text.isEmpty)
        #expect(try await query(webView, "document.querySelectorAll('.katex-error').length") != "0")
    }

    /// SPEC 11: `pre` and `table` scroll themselves, and a display equation has
    /// to as well — one wide matrix made the whole preview scroll sideways
    /// (measured: scrollWidth 21702 against clientWidth 1200).
    @Test("A wide equation scrolls itself, not the page")
    func wideEquationDoesNotScrollThePage() async throws {
        let row = (1...40).map { "x_{\($0)}" }.joined(separator: " & ")
        let webView = try await page("$$\\begin{matrix} \(row) \\end{matrix}$$\n")
        #expect(try await isTrue(webView, """
        document.documentElement.scrollWidth <= document.documentElement.clientWidth
        """))
        // …and the equation is reachable, not clipped away.
        #expect(try await isTrue(webView, """
        document.querySelector('.math-display').scrollWidth
          > document.querySelector('.math-display').clientWidth
        """))
    }

    /// SPEC 4: `pre`, `table` and `.math-display` scroll themselves, and prose
    /// has to break instead — one long URL was enough to scroll the whole
    /// document sideways and take every other block off screen with it.
    @Test("A long unbreakable token wraps instead of scrolling the document")
    func longTokenWrapsRatherThanScrolls() async throws {
        let token = "https://example.com/" + String(repeating: "a", count: 150)
        let webView = try await page(
            "Before.\n\n\(token)\n\nAnd `\(token)` inline.\n\n```\n\(token)\n```\n",
            width: 700
        )
        #expect(try await isTrue(webView, """
        document.documentElement.scrollWidth <= document.documentElement.clientWidth
        """))
        // …and a fenced line is still not rewrapped: it scrolls in its own
        // block, which highlight.js's theme makes the `code` element.
        #expect(try await isTrue(webView, """
        (() => { const code = document.querySelector('pre code');
          return code.getClientRects().length === 1 && code.scrollWidth > code.clientWidth; })()
        """))
    }

    /// SPEC 3.4: KaTeX lays its output out as inline-blocks, and a break is
    /// allowed after one whatever follows — so a sentence ending in maths wrapped
    /// its full stop onto a line of its own.
    @Test("Punctuation after inline maths stays on the line the maths is on")
    func punctuationDoesNotOrphanAfterMaths() async throws {
        let webView = try await page("Value $x_{1}+x_{2}+x_{3}+x_{4}$.\n", width: 700)
        // Narrow enough that the browser must take any break it is offered.
        #expect(try await isTrue(webView, """
        (() => {
          const p = document.querySelector('#content p');
          p.style.width = '20px';
          const math = p.querySelector('.math-inline');
          const tail = math.nextSibling;
          const range = document.createRange();
          range.setStart(tail, 0);
          range.setEnd(tail, 1);
          return range.getBoundingClientRect().top < math.getBoundingClientRect().bottom;
        })()
        """))
    }

    @Test("Fenced code is highlighted by language")
    func codeHighlighted() async throws {
        let webView = try await page("```swift\nlet x = 1\n```\n")
        #expect(try await query(webView, "document.querySelectorAll('pre code .hljs-keyword').length") != "0")
    }

    /// The highlight.js themes ship `pre code.hljs { padding: 1em }` and their
    /// own `.hljs` background, both of which out-specify base.css's `pre code`
    /// rule — so the theme's panel sat inset inside `pre`'s with the padding
    /// doubled. One layer owns the code surface.
    @Test("A highlighted code block draws one panel, not two")
    func codeSurfaceIsNotDoubleFramed() async throws {
        let webView = try await page("```swift\nlet x = 1\n```\n")
        let style = "getComputedStyle(document.querySelector('pre code.hljs'))"
        #expect(try await query(webView, "\(style).paddingTop") == "0px")
        #expect(try await query(webView, "\(style).paddingLeft") == "0px")
        #expect(try await query(webView, "\(style).backgroundColor") == "rgba(0, 0, 0, 0)")
    }

    @Test("Callouts render as their own element with the right kind")
    func calloutsRender() async throws {
        let webView = try await page("> [!WARNING] Mind this\n> Body text.\n")
        #expect(try await query(webView, "document.querySelectorAll('.callout.callout-warning').length") == "1")
        #expect(try await query(webView, "document.querySelector('.callout summary').textContent") == "Mind this")
    }

    /// SPEC 12: the title's markup has to survive into the summary, and stay
    /// out of the prose.
    @Test("A callout title keeps its markup and leaves the body alone")
    func calloutTitleMarkup() async throws {
        let webView = try await page("> [!TIP] A *fancy* title\n> Body text.\n")
        #expect(try await query(webView, "document.querySelector('.callout summary em').textContent") == "fancy")
        #expect(try await query(webView, "document.querySelector('.callout summary').textContent")
                == "A fancy title")
        #expect(try await isTrue(webView, """
        !document.querySelector('.callout details > p').textContent.includes('fancy')
        """))
    }

    /// A collapsed callout has to look openable: the stylesheet removes the
    /// default marker, so it owes the reader a replacement.
    @Test("A collapsed callout shows that it opens")
    func calloutHasADisclosureAffordance() async throws {
        let webView = try await page("> [!TIP]- Hidden\n> Body.\n")
        #expect(try await query(webView, "document.querySelector('.callout details').open") == "0")
        let summary = "document.querySelector('.callout summary')"
        #expect(try await query(webView, "getComputedStyle(\(summary)).cursor") == "pointer")
        #expect(try await query(webView, "getComputedStyle(\(summary), '::before').content") != "none")
    }

    // MARK: - Footnote placement (§3.5)

    private static let footnoteDoc = "Text with a note.[^a]\n\nMore.\n\n[^a]: The note body.\n"

    @Test("endOfDocument collects notes into a trailing list with back-links")
    func endOfDocumentMode() async throws {
        let webView = try await page(Self.footnoteDoc, footnotes: .endOfDocument)
        #expect(try await query(webView, "document.querySelectorAll('#footnotes .footnote-list li').length") == "1")
        #expect(try await query(webView, "document.querySelectorAll('#footnotes .footnote-back').length") == "1")
        // Exactly one element may own the reference target.
        #expect(try await query(webView, "document.querySelectorAll('#fn-a').length") == "1")
    }

    /// SPEC 3.5: the trailing separator is painted by `#footnotes:not(:empty)`,
    /// so the host has to be genuinely empty when there is nothing to hoist.
    /// Building the `<ol>` eagerly left a hairline rule under the last block of
    /// a document that has no footnotes at all.
    @Test("A document with no footnotes paints no separator")
    func noFootnotesPaintsNoSeparator() async throws {
        let webView = try await page("# Title\n\nOne paragraph, and no notes.\n")
        let host = "document.getElementById('footnotes')"
        #expect(try await query(webView, "\(host).children.length") == "0")
        #expect(try await query(webView, "getComputedStyle(\(host)).borderTopWidth") == "0px")
        #expect(try await query(webView, "\(host).offsetHeight") == "0")

        // …and deleting the last note takes the rule with it, rather than
        // leaving an empty list behind.
        try await apply("A note[^a].\n\n[^a]: The body.\n", to: webView, footnotes: .endOfDocument)
        #expect(try await query(webView, "\(host).children.length") == "1")
        try await apply("A note.\n", to: webView, footnotes: .endOfDocument)
        #expect(try await query(webView, "\(host).children.length") == "0")
        #expect(try await query(webView, "getComputedStyle(\(host)).borderTopWidth") == "0px")
    }

    @Test("afterBlock leaves the note where it was emitted")
    func afterBlockMode() async throws {
        let webView = try await page(Self.footnoteDoc, footnotes: .afterBlock)
        #expect(try await query(webView, "document.querySelectorAll('#content aside.footnote').length") == "1")
        #expect(try await query(webView, "document.querySelectorAll('#footnotes .footnote-list').length") == "0")
        #expect(try await query(webView, "document.querySelectorAll('#fn-a').length") == "1")
    }

    /// SPEC 3.5 and 13: a fixture of one markup-free note at top level cannot
    /// tell a working placement from a broken one. A reference in a list item
    /// must land *inside* the item — `li > aside.footnote`, which matched
    /// nothing while every aside went to top-level index + 1.
    @Test("A note referenced from a list item is placed inside the item")
    func nestedPlacementInTheDOM() async throws {
        let webView = try await page(
            "- one\n- two[^a]\n- three\n\n> quoted[^b]\n\n[^a]: A body.\n[^b]: B body.\n",
            footnotes: .afterBlock
        )
        #expect(try await query(webView, "document.querySelectorAll('li > aside.footnote').length") == "1")
        #expect(try await query(
            webView, "document.querySelector('li aside.footnote').textContent.trim()") == "A body.")
        #expect(try await query(
            webView, "document.querySelectorAll('blockquote > aside.footnote').length") == "1")
        // …and the blockquote's note is its *last* child, not a sibling.
        #expect(try await isTrue(webView, """
        document.querySelector('blockquote').lastElementChild.matches('aside.footnote')
        """))
    }

    /// SPEC 3.5: one anchor and one back-link per citation. A single shared
    /// `fnref-a` is invalid HTML, and returning from the second citation lands
    /// you at the first.
    @Test("A note cited twice gets a back-link for each citation")
    func twoCitationsTwoBackLinks() async throws {
        let webView = try await page("First[^a] and second[^a].\n\n[^a]: Body.\n")
        #expect(try await query(webView, "document.querySelectorAll('[id^=\"fnref-\"]').length") == "2")
        #expect(try await query(webView, "document.querySelectorAll('#footnotes .footnote-back').length") == "2")
        #expect(try await query(webView, """
        Array.from(document.querySelectorAll('#footnotes .footnote-back'))
             .map(a => a.getAttribute('href')).join(',')
        """) == "#fnref-a,#fnref-a-2")
        // Both anchors exist, so both back-links land somewhere.
        #expect(try await isTrue(webView, "!!document.getElementById('fnref-a-2')"))
    }

    /// SPEC 3.5: hoisting is "a post-morph pass over changed blocks only".
    /// Clearing both hosts and re-creating every copy on every apply cost
    /// 147 ms for 200 notes on an unrelated one-word edit, and destroyed any
    /// selection inside a hoisted note.
    @Test("An unrelated edit rebuilds no hoisted footnote")
    func hoistedCopiesSurviveAnUnrelatedEdit() async throws {
        let notes = (1...12).map { "Para \($0) with a note.[^n\($0)]\n\n" }.joined()
        let definitions = (1...12).map { "[^n\($0)]: Body \($0).\n" }.joined()
        let webView = try await shell()
        let keys = try await apply("Lead paragraph.\n\n" + notes + "\n" + definitions, to: webView)

        _ = try await webView.evaluateJavaScript("""
        Array.from(document.querySelectorAll('#footnotes .footnote-list li'))
             .forEach((el, i) => el.setAttribute('data-mark', 'm' + i));
        """)

        _ = try await apply("Lead paragraph EDITED.\n\n" + notes + "\n" + definitions,
                            to: webView, knowing: keys)

        let marks = try await query(webView, """
        Array.from(document.querySelectorAll('#footnotes .footnote-list li'))
             .map(el => el.getAttribute('data-mark') ?? '-').join(',')
        """)
        #expect(marks == (0..<12).map { "m\($0)" }.joined(separator: ","),
                "every hoisted note should have kept its node")
    }

    /// §3.5's threshold, checked against the window the app actually opens at.
    ///
    /// `marginMinimum` shipped at 660 px while a 50/50 split of the default
    /// 1100 pt window gives the preview about 549 — so choosing View ▸
    /// Footnotes ▸ In the Margin on a fresh install put a checkmark on the menu
    /// item and silently rendered after-block instead. The existing coverage
    /// asserted margin mode at 700 px and never touched the band the app ships
    /// in, which is why a default nobody could reach survived nine milestones.
    ///
    /// Driven by `MainWindow.defaultPaneWidth` rather than a second literal:
    /// two independent numbers is how the first one drifted.
    @Test("Margin footnotes engage at the app's own default window size")
    func marginModeAtDefaultWindowSize() async throws {
        let pane = MainWindow.defaultPaneWidth
        let webView = try await page(Self.footnoteDoc, width: pane, footnotes: .margin)

        // The shipped settings, pushed exactly as `PreviewPane` pushes them.
        // Without this the page falls back to the stylesheet's own default and
        // the test guards that number instead of the one the reader has in
        // effect — which left `footnotes.marginMinimum` free to drift back.
        let settings = SettingsStore()
        let variables = settings.previewStyle(for: nil).variables
        _ = try await webView.callAsyncJavaScript(
            "return window.mdv.style(vars);",
            arguments: ["vars": variables], in: nil, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(150))

        let effective = try await query(webView, "document.body.dataset.footnotes")
        #expect(effective == "margin", """
            the default window degrades margin footnotes to \(effective) — \
            the pane is \(pane) pt and footnotes.marginMinimum is \
            \(SettingsStore.default("footnotes.marginMinimum").number ?? -1)
            """)
        // …and the notes are really beside the text, not merely un-degraded.
        let placed = try await query(
            webView, "document.querySelectorAll('#margin-notes .margin-note').length")
        #expect(placed != "0", "margin mode engaged but placed no notes")
    }

    @Test("margin places notes in the margin, aligned to their reference")
    func marginMode() async throws {
        let webView = try await page(Self.footnoteDoc, width: 1200, footnotes: .margin)
        #expect(try await query(webView, "document.body.dataset.footnotes") == "margin")
        #expect(try await query(webView, "document.querySelectorAll('#margin-notes .margin-note').length") == "1")

        // Presence is not placement: assert it sits to the right of the text
        // column and vertically near the reference that produced it.
        #expect(try await isTrue(webView, """
        document.querySelector('.margin-note').getBoundingClientRect().left
          > document.getElementById('content').getBoundingClientRect().right - 1
        """))
        #expect(try await isTrue(webView, """
        Math.abs(document.querySelector('.margin-note').getBoundingClientRect().top
               - document.getElementById('fnref-a').getBoundingClientRect().top) < 60
        """))

        // …and *every* note, not just the first. `aside.footnote` (0,1,1)
        // out-specified the bare `.margin-note { position: absolute }` (0,1,0)
        // that the clone also matches, so the notes computed to `position:
        // relative` and the `top` written by `layoutMargin` displaced each one
        // from its own place in the flow instead of from the host. With one
        // note the two are indistinguishable, which is why this went unseen:
        // measured with two, references at 34 and 204 put the notes at 43 and
        // 253, and the error grows with every note above.
        try await apply("""
        First.[^a]

        Filler one.

        Filler two.

        Filler three.

        Second.[^b]

        [^a]: The first note.
        [^b]: The second note.
        """, to: webView, footnotes: .margin)
        #expect(try await query(webView, "document.querySelectorAll('#margin-notes .margin-note').length") == "2")
        #expect(try await isTrue(webView, """
        Array.from(document.querySelectorAll('#margin-notes .margin-note')).every((note, index) =>
          Math.abs(note.getBoundingClientRect().top
                 - document.querySelectorAll('#content [data-footnote-ref]')[index]
                     .getBoundingClientRect().top) < 20)
        """), "a note drifted away from the reference it belongs to")
    }

    /// SPEC 3.5: the threshold is the pane's width, and a degraded mode says so
    /// rather than silently looking like the setting is broken.
    @Test("margin degrades to afterBlock in a narrow pane, and says so")
    func marginDegrades() async throws {
        let webView = try await page(Self.footnoteDoc, width: 500, footnotes: .margin)
        #expect(try await query(webView, "document.body.dataset.footnotes") == "afterBlock")
        #expect(try await query(webView, "document.body.dataset.footnoteDegraded") == "1")
        #expect(try await query(webView, "document.querySelectorAll('#margin-notes .margin-note').length") == "0")
    }

    /// …and the notice says where the notes went, so a document that has none
    /// has nothing to say: in a narrow pane every document was carrying a
    /// complaint about a setting that was not affecting it.
    @Test("A document with no footnotes shows no degradation notice")
    func noFootnotesNoDegradationNotice() async throws {
        let bare = try await page("# Title\n\nNo notes here.\n", width: 500, footnotes: .margin)
        #expect(try await query(bare, "document.body.dataset.footnoteDegraded") == "")
        let noted = try await page(Self.footnoteDoc, width: 500, footnotes: .margin)
        #expect(try await query(noted, "document.body.dataset.footnoteDegraded") == "1")
    }

    /// …but the threshold has to be one a *half-window* pane reaches. At 900 px
    /// margin mode was unreachable on a laptop, so one of §3.5's three modes
    /// was permanently degraded.
    @Test("margin is reachable in a half-window pane")
    func marginReachableInAHalfWindowPane() async throws {
        let webView = try await page(Self.footnoteDoc, width: 700, footnotes: .margin)
        #expect(try await query(webView, "document.body.dataset.footnotes") == "margin")
        #expect(try await query(webView, "document.querySelectorAll('#margin-notes .margin-note').length") == "1")
        // The text column still has room to be read in.
        #expect(try await isTrue(webView, "document.getElementById('content').clientWidth >= 300"))
    }

    /// SPEC 3.4/7.2: `contentKey` elides the definition line precisely so an
    /// aside survives a line shift — which is what makes patching the surviving
    /// node's `data-footnote-line` necessary. Left out of the shift it named
    /// the line the definition sat on when it was first rendered, for ever, and
    /// that attribute exists for the reverse mapping and the export.
    @Test("A surviving aside has its definition line shifted with the rest")
    func footnoteDefinitionLineIsShifted() async throws {
        let source = "Ref[^a]\n\nMore.\n\n[^a]: The body.\n"
        let webView = try await page(source, footnotes: .afterBlock)
        let aside = "document.querySelector('#content aside.footnote')"
        #expect(try await query(webView, "\(aside).dataset.footnoteLine") == "5")
        _ = try await webView.evaluateJavaScript("\(aside).dataset.mark = 'kept'")

        try await apply("\n" + source, to: webView, footnotes: .afterBlock)

        #expect(try await query(webView, "\(aside).dataset.mark") == "kept",
                "the aside must survive the shift, or nothing needs patching")
        #expect(try await query(webView, "\(aside).dataset.srcLine") == "2")
        #expect(try await query(webView, "\(aside).dataset.footnoteLine") == "6")
    }

    /// SPEC 3.5: only `endOfDocument` numbers its notes, from the `<ol>` it
    /// builds — so in the other two modes nothing tied a note body to the
    /// superscript citing it. The number is emitted on the aside, which means
    /// the margin clone carries it too.
    @Test("A note shows its number in the modes that build no list")
    func notesShowTheirNumberWithoutAList() async throws {
        let source = "One[^a] and two[^b].\n\n[^a]: First.\n[^b]: Second.\n"

        let after = try await page(source, footnotes: .afterBlock)
        #expect(try await query(after, """
        Array.from(document.querySelectorAll('#content aside.footnote'))
             .map(n => getComputedStyle(n, '::before').content).join(',')
        """) == "\"1\",\"2\"")

        let margin = try await page(source, width: 1200, footnotes: .margin)
        #expect(try await query(margin, """
        Array.from(document.querySelectorAll('#margin-notes .margin-note'))
             .map(n => getComputedStyle(n, '::before').content).join(',')
        """) == "\"1\",\"2\"")
    }

    /// SPEC 3.5/7.1: placement is not a render-time decision. The threshold
    /// measures the pane, so dragging the split changes the answer with no
    /// render in sight — a pane widened out of the degraded state kept its
    /// notice until the next keystroke, and a narrowed one left its notes in a
    /// margin that no longer existed.
    @Test("Resizing the pane re-places the footnotes with no new render")
    func resizeReplacesFootnotes() async throws {
        let webView = try await page(Self.footnoteDoc, width: 1200, footnotes: .margin)
        #expect(try await query(webView, "document.body.dataset.footnotes") == "margin")

        func settle(until condition: String) async throws -> Bool {
            for _ in 0..<100 {
                if try await isTrue(webView, condition) { return true }
                try await Task.sleep(for: .milliseconds(20))
            }
            return false
        }

        webView.frame = CGRect(x: 0, y: 0, width: 480, height: 900)
        #expect(try await settle(until: "document.body.dataset.footnoteDegraded === '1'"),
                "a pane narrowed past the threshold has to degrade by itself")
        #expect(try await query(webView, "document.querySelectorAll('.margin-note').length") == "0")

        webView.frame = CGRect(x: 0, y: 0, width: 1200, height: 900)
        #expect(try await settle(until: "document.body.dataset.footnotes === 'margin'"),
                "…and come back when there is room again")
        #expect(try await isTrue(webView, "document.querySelectorAll('.margin-note').length > 0"))
        #expect(try await query(webView, "document.body.dataset.footnoteDegraded") == "")
    }

    // MARK: - Anchor map (§7.1)

    /// SPEC 7.1 and 13: strictly increasing, on a footnote-heavy fixture, in
    /// every mode. Each aside used to carry its definition's line — normally at
    /// the foot of the file — so an ordinary document produced [1, 5, 3, 6].
    @Test("The anchor array is strictly increasing in all three modes")
    func anchorsAreMonotonic() async throws {
        let source = """
        # Title

        Para one[^a] and more.

        - item one
        - item two[^b]

        > quoted[^c]

        Last paragraph.

        [^a]: A body.
        [^b]: B body.
        [^c]: C body.

        """
        for mode in FootnotePlacement.allCases {
            let webView = try await page(source, footnotes: mode)
            let lines = try await webView.evaluateJavaScript(
                "window.mdv.anchors().map(a => a.line)"
            ) as? [Int] ?? []
            #expect(lines.count >= 5, "\(mode.rawValue): anchors were collected")
            #expect(zip(lines, lines.dropFirst()).allSatisfy { $0 < $1 },
                    "\(mode.rawValue): \(lines) must be strictly increasing")
            // The document's own blocks are all still represented.
            #expect(lines.contains(1) && lines.contains(3) && lines.contains(10),
                    "\(mode.rawValue): \(lines) dropped a real block")
        }
    }

    // MARK: - Untrusted document content (§4.1)

    /// The reviewer's exploit: a markdown file that runs script in the
    /// preview's origin through an inline handler. `script-src` without
    /// `'unsafe-inline'` is what makes it inert.
    @Test("An inline event handler in a document does not execute")
    func inlineHandlerDoesNotRun() async throws {
        let webView = try await shell()
        try await apply(
            "Before.\n\n<img src=\"mdviewer://doc/missing.png\" onerror=\"window.__pwned = 1\">\n\nAfter.\n",
            to: webView
        )
        // The load has to fail first, which is what would fire the handler.
        for _ in 0..<50 {
            if try await isTrue(webView, "!!document.querySelector('img.unresolved')") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await query(webView, "String(window.__pwned)") == "undefined")
        #expect(try await isTrue(webView, "!!document.querySelector('img[onerror]')"),
                "the fixture must actually carry the handler")
    }

    /// …and the page cannot reach the network at all: `img-src` names the
    /// custom scheme only, so a remote image is refused before a request is
    /// ever made.
    @Test("A remote image in a document is refused by the policy")
    func remoteImageIsBlocked() async throws {
        let webView = try await shell()
        _ = try await webView.evaluateJavaScript("""
        window.__violations = [];
        document.addEventListener('securitypolicyviolation',
          (e) => window.__violations.push(e.violatedDirective + ' ' + e.blockedURI));
        0
        """)
        try await apply("<img src=\"https://www.google.com/favicon.ico\">\n", to: webView)
        for _ in 0..<50 {
            if try await isTrue(webView, "window.__violations.length > 0") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let violations = try await query(webView, "window.__violations.join('|')")
        #expect(violations.contains("img-src"))
        #expect(violations.contains("google.com"))
    }

    /// SPEC 4.1: an untitled document has no directory for `mdviewer://doc/…`
    /// to resolve against, so a relative image fails closed — with an
    /// explanation, not a silent broken image.
    @Test("A relative image in an unsaved document explains itself")
    func unresolvedImageInAnUntitledDocument() async throws {
        let webView = try await shell(documentDirectory: nil)
        try await apply("![a picture](pic.png)\n", to: webView, documentSaved: false)
        for _ in 0..<50 {
            if try await isTrue(webView, "!!document.querySelector('img.unresolved')") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await query(webView, "document.querySelector('img').getAttribute('src')")
                == "mdviewer://doc/pic.png")
        #expect(try await query(webView, "document.querySelector('img').title").contains("Save the document"))
    }

    /// SPEC 4.1/9.6: an untitled document has no directory for
    /// `mdviewer://doc/…` to resolve against, so its relative images fail
    /// closed. Save As gives it one — but the keyed morph reuses the very nodes
    /// holding those failed images, so re-applying refetches nothing and the
    /// unresolved marker and its tooltip would stay for the life of the tab.
    @Test("Saving an untitled document fetches the images it could not resolve")
    func savingResolvesRelativeImages() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = """
        iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==
        """
        try Data(base64Encoded: png)!.write(to: directory.appendingPathComponent("pic.png"))

        let coordinator = PreviewPane.Coordinator()
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        Self.handlers.append(handler)
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        coordinator.schemeHandler = handler
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                configuration: configuration)
        webView.navigationDelegate = coordinator

        let tab = TabModel(document: Document(file: TextFile(text: "![a picture](pic.png)\n")))
        func settle(until condition: String) async throws -> Bool {
            for _ in 0..<300 {
                coordinator.show(tab, revision: tab.document.revision,
                                 style: PreviewStyle(footnoteMode: FootnotePlacement.endOfDocument.rawValue),
                                 in: webView)
                try await Task.sleep(for: .milliseconds(10))
                if try await isTrue(webView, condition) { return true }
            }
            return false
        }

        #expect(try await settle(until: "!!document.querySelector('img.unresolved')"),
                "an untitled document cannot resolve a relative image")

        try tab.document.save(to: directory.appendingPathComponent("doc.md"))

        #expect(try await settle(until: "(document.querySelector('img')?.naturalWidth ?? 0) > 0"),
                "the image has to be fetched again against the new document root")
        #expect(try await isTrue(webView, "!document.querySelector('img.unresolved')"))
    }

    /// SPEC 4.2: a tab switch is a load, and two switches within a few
    /// milliseconds leave two loads in flight. The superseded one's `didFinish`
    /// recorded the keys it had just applied; the arriving page then wiped the
    /// DOM those keys described, so every later apply matched `lastKeys`, sent
    /// nothing, and the pane stayed blank for the rest of the session.
    @Test("A tab switch that lands mid-load still renders the document")
    func rapidTabSwitchStillRenders() async throws {
        let coordinator = PreviewPane.Coordinator()
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        Self.handlers.append(handler)
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        coordinator.schemeHandler = handler
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                configuration: configuration)
        webView.navigationDelegate = coordinator

        func show(_ tab: TabModel) {
            coordinator.show(tab, revision: tab.document.revision,
                             style: PreviewStyle(footnoteMode: FootnotePlacement.endOfDocument.rawValue), in: webView)
        }
        /// SwiftUI re-runs `updateNSView` whenever the tab's render lands.
        func settle(_ tab: TabModel, until needle: String) async throws -> Bool {
            for _ in 0..<750 {
                show(tab)
                try await Task.sleep(for: .milliseconds(2))
                let text = try await query(
                    webView, "document.getElementById('content')?.textContent ?? ''")
                if text.contains(needle) { return true }
            }
            return false
        }

        // A cold web view spends its first load launching a web process, which
        // is far longer than the race is wide; the reported switch happens in
        // an established session.
        let warm = TabModel(document: Document(file: TextFile(text: "# Warm\n")))
        #expect(try await settle(warm, until: "Warm"))

        // The window in which the first shell finishes while the second is
        // still loading is a few milliseconds wide, so the switch is repeated
        // across a spread of gaps rather than trusted to hit it once.
        for (trial, gap) in [1, 2, 3, 5, 8, 12].enumerated() {
            let first = TabModel(document: Document(file: TextFile(text: "# Alpha \(trial)\n")))
            let second = TabModel(document: Document(file: TextFile(text: "# Bravo \(trial)\n")))
            show(first)
            try await Task.sleep(for: .milliseconds(gap))
            show(second)
            #expect(try await settle(second, until: "Bravo \(trial)"),
                    "\(gap) ms between switches: the tab switched to has to render")
        }
    }

    /// SPEC 4.2/4.1: one web view serves every tab. Opening a second document
    /// must rebind both the shell and the render — the revision counter is per
    /// document and every freshly loaded one starts at zero, so a single shared
    /// counter left the second tab on "Nothing to preview yet".
    @Test("Opening a second document renders it")
    func secondDocumentRenders() async throws {
        let coordinator = PreviewPane.Coordinator()
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        Self.handlers.append(handler)
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        coordinator.schemeHandler = handler
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                configuration: configuration)
        webView.navigationDelegate = coordinator

        /// SwiftUI re-runs `updateNSView` whenever the tab's render lands; this
        /// is that loop.
        func settle(_ tab: TabModel, until needle: String) async throws -> Bool {
            for _ in 0..<300 {
                coordinator.show(tab, revision: tab.document.revision,
                                 style: PreviewStyle(footnoteMode: FootnotePlacement.endOfDocument.rawValue),
                                 in: webView)
                try await Task.sleep(for: .milliseconds(20))
                let text = try await query(
                    webView, "document.getElementById('content')?.textContent ?? ''")
                if text.contains(needle) { return true }
            }
            return false
        }

        let first = TabModel(document: Document(file: TextFile(text: "# First document\n")))
        #expect(try await settle(first, until: "First document"))

        // Both documents are freshly loaded, so both are at revision 0.
        let second = TabModel(document: Document(file: TextFile(text: "# Second document\n")))
        #expect(second.document.revision == first.document.revision)
        #expect(try await settle(second, until: "Second document"),
                "the second tab must render, not stay on the placeholder")
        #expect(try await isTrue(webView, """
        !document.getElementById('content').textContent.includes('First document')
        """))
        #expect(try await query(webView, "document.getElementById('placeholder').hidden") == "1")
    }
}

/// §4.1's doc-root containment, which is the whole of what stops a document
/// reading the disk.
@MainActor
@Suite("Preview asset resolution")
struct PreviewSchemeHandlerTests {
    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdv-scheme-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    private func handler(rootedAt directory: URL) -> PreviewSchemeHandler {
        let handler = PreviewSchemeHandler { "" }
        handler.documentDirectory = directory
        return handler
    }

    private func docURL(_ path: String) throws -> URL {
        try #require(URL(string: "\(PreviewSchemeHandler.scheme)://doc/\(path)"))
    }

    @Test("A file beside the document resolves")
    func resolvesASibling() throws {
        let root = try sandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("pic.png")
        try Data("x".utf8).write(to: file)

        let resolved = handler(rootedAt: root).resolve(try docURL("pic.png"))
        #expect(resolved?.resolvingSymlinksInPath() == file.resolvingSymlinksInPath())
    }

    /// `standardizedFileURL` folds `..` lexically but follows no symlink, so a
    /// single link under the document's directory served any file on disk —
    /// and, before the CSP, executed it.
    @Test("A symlink out of the document's directory does not resolve")
    func symlinkEscapeIsRefused() throws {
        let root = try sandbox()
        let outside = try sandbox()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let secret = outside.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape"), withDestinationURL: outside
        )

        #expect(handler(rootedAt: root).resolve(try docURL("escape/secret.txt")) == nil)
        // …including through a link to the file itself, not just the directory.
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("direct.txt"), withDestinationURL: secret
        )
        #expect(handler(rootedAt: root).resolve(try docURL("direct.txt")) == nil)
    }

    /// `hasPrefix(base.path)` has no trailing separator, so `/…/notes-private`
    /// counted as inside `/…/notes`. Containment compares path components.
    @Test("A sibling directory whose name merely starts with the root is outside it")
    func siblingPrefixIsRefused() throws {
        let parent = try sandbox()
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("notes")
        let sibling = parent.appendingPathComponent("notes-private")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: sibling.appendingPathComponent("secret.txt"))

        #expect(handler(rootedAt: root).resolve(try docURL("../notes-private/secret.txt")) == nil)
    }

    /// §4.1: the response is capped, so a large image or a stalled volume
    /// cannot become an unbounded read on the main actor's behalf.
    @Test("A file over the response cap is refused rather than read")
    func oversizedFileIsRefused() throws {
        let root = try sandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("big.bin")
        try Data(repeating: 0, count: 4096).write(to: file)

        #expect(PreviewSchemeHandler.read(file, limit: 4096)?.count == 4096)
        #expect(PreviewSchemeHandler.read(file, limit: 4095) == nil)
    }

    /// §9.6: nothing to resolve against, so nothing resolves.
    @Test("An untitled document resolves no relative path at all")
    func untitledDocumentFailsClosed() throws {
        let handler = PreviewSchemeHandler { "" }
        handler.documentDirectory = nil
        #expect(handler.resolve(try docURL("pic.png")) == nil)
    }
}


/// §4.4: the navigation policy is the app's only defence against a document
/// navigating on its own — and a markdown file is untrusted input (§4.1).
@MainActor
@Suite("Preview navigation policy")
struct PreviewNavigationPolicyTests {
    /// `WKNavigationAction` cannot be constructed with a request and a type,
    /// and both are exactly what the policy turns on.
    private final class StubAction: WKNavigationAction {
        private let target: URL
        private let type: WKNavigationType

        init(_ url: String, _ type: WKNavigationType) {
            self.target = URL(string: url)!
            self.type = type
            super.init()
        }

        override var request: URLRequest { URLRequest(url: target) }
        override var navigationType: WKNavigationType { type }
    }

    private final class Outcome {
        var policy: WKNavigationActionPolicy?
        var opened: [URL] = []
    }

    private func decide(_ url: String, _ type: WKNavigationType) -> Outcome {
        let outcome = Outcome()
        let coordinator = PreviewPane.Coordinator()
        coordinator.openExternally = { outcome.opened.append($0) }
        coordinator.openFiles = { _ in }
        coordinator.webView(WKWebView(), decidePolicyFor: StubAction(url, type)) {
            outcome.policy = $0
        }
        return outcome
    }

    /// The CSP covers script; it says nothing about `<meta http-equiv=
    /// "refresh">`, which navigates with no click at all and arrives here as
    /// `.other`. Without a navigation-type check, previewing a file was enough
    /// to open any URL in the user's browser.
    @Test("A document that navigates by itself opens nothing")
    func unclickedNavigationOpensNothing() {
        for type in [WKNavigationType.other, .formSubmitted, .reload] {
            let outcome = decide("https://example.com/pwned", type)
            #expect(outcome.policy == .cancel)
            #expect(outcome.opened.isEmpty, "\(type.rawValue) is not a click")
        }
        #expect(decide("mailto:someone@example.com", .other).opened.isEmpty)
    }

    @Test("A clicked link is handed to the browser and never navigates the pane")
    func clickedLinkOpensExternally() {
        let outcome = decide("https://example.com/", .linkActivated)
        #expect(outcome.policy == .cancel)
        #expect(outcome.opened.map(\.absoluteString) == ["https://example.com/"])
        #expect(decide("mailto:someone@example.com", .linkActivated).opened.count == 1)
    }

    /// The footnote back-link mechanism (§4.4).
    @Test("An in-page fragment of the shell is allowed")
    func fragmentsNavigate() {
        let shell = PreviewSchemeHandler.shellURL.absoluteString
        #expect(decide(shell + "#fn-a", .linkActivated).policy == .allow)
        #expect(decide(shell, .other).policy == .allow)
    }
}
