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
}

/// M2: the assets the scheme handler serves, and what the bridge does with them.
@MainActor
@Suite("Preview extensions")
struct PreviewExtensionsTests {
    private static nonisolated(unsafe) var handlers: [PreviewSchemeHandler] = []

    private func page(_ source: String, width: CGFloat = 1200,
                      footnotes: FootnotePlacement = .endOfDocument) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        Self.handlers.append(handler)
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 900),
                                configuration: configuration)
        webView.load(URLRequest(url: PreviewSchemeHandler.shellURL))

        for _ in 0..<300 {
            if webView.isLoading == false,
               let ready = try? await webView.evaluateJavaScript(
                   "typeof window.mdv === 'object' && typeof katex === 'object' && typeof hljs === 'object'"),
               ready as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let blocks = MarkdownPipeline.render(source).blocks
        var html: [String: String] = [:]
        for block in blocks { html[block.key] = block.html }
        let payload: [String: Any] = [
            "keys": blocks.map(\.key), "lines": blocks.map(\.line),
            "html": html, "footnoteMode": footnotes.rawValue,
        ]
        _ = try await webView.callAsyncJavaScript(
            "return window.mdv.apply(payload);", arguments: ["payload": payload],
            contentWorld: .page
        )
        return webView
    }

    private func query(_ webView: WKWebView, _ js: String) async throws -> String {
        let value = try await webView.evaluateJavaScript(js)
        return (value as? String) ?? String(describing: value ?? "")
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

    @Test("Fenced code is highlighted by language")
    func codeHighlighted() async throws {
        let webView = try await page("```swift\nlet x = 1\n```\n")
        #expect(try await query(webView, "document.querySelectorAll('pre code .hljs-keyword').length") != "0")
    }

    @Test("Callouts render as their own element with the right kind")
    func calloutsRender() async throws {
        let webView = try await page("> [!WARNING] Mind this\n> Body text.\n")
        #expect(try await query(webView, "document.querySelectorAll('.callout.callout-warning').length") == "1")
        #expect(try await query(webView, "document.querySelector('.callout summary').textContent") == "Mind this")
    }

    private static let footnoteDoc = "Text with a note.[^a]\n\nMore.\n\n[^a]: The note body.\n"

    @Test("endOfDocument collects notes into a trailing list with back-links")
    func endOfDocumentMode() async throws {
        let webView = try await page(Self.footnoteDoc, footnotes: .endOfDocument)
        #expect(try await query(webView, "document.querySelectorAll('#footnotes .footnote-list li').length") == "1")
        #expect(try await query(webView, "document.querySelectorAll('#footnotes .footnote-back').length") == "1")
        // Exactly one element may own the reference target.
        #expect(try await query(webView, "document.querySelectorAll('#fn-a').length") == "1")
    }

    @Test("afterBlock leaves the note where it was emitted")
    func afterBlockMode() async throws {
        let webView = try await page(Self.footnoteDoc, footnotes: .afterBlock)
        #expect(try await query(webView, "document.querySelectorAll('#content aside.footnote').length") == "1")
        #expect(try await query(webView, "document.querySelectorAll('#footnotes .footnote-list').length") == "0")
        #expect(try await query(webView, "document.querySelectorAll('#fn-a').length") == "1")
    }

    @Test("margin places notes in the margin, aligned to their reference")
    func marginMode() async throws {
        let webView = try await page(Self.footnoteDoc, width: 1200, footnotes: .margin)
        #expect(try await query(webView, "document.body.dataset.footnotes") == "margin")
        #expect(try await query(webView, "document.querySelectorAll('#margin-notes .margin-note').length") == "1")

        // Presence is not placement: assert it sits to the right of the text
        // column and vertically near the reference that produced it.
        let toTheRight = try await query(webView, """
        document.querySelector('.margin-note').getBoundingClientRect().left
          > document.getElementById('content').getBoundingClientRect().right - 1
        """)
        #expect(toTheRight == "1" || toTheRight == "true")

        let alignment = try await query(webView, """
        Math.abs(document.querySelector('.margin-note').getBoundingClientRect().top
               - document.getElementById('fnref-a').getBoundingClientRect().top) < 60
        """)
        #expect(alignment == "1" || alignment == "true")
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
}
