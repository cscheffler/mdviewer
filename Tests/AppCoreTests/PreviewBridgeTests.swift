import Testing
import WebKit
@testable import AppCore

/// Exercises bridge.js in a real WKWebView. The morph is the one part of §4.2
/// that Swift tests cannot reach, and it is exactly the part the preview
/// budget depends on.
@MainActor
@Suite("Preview bridge morph")
struct PreviewBridgeTests {
    private func loadedWebView() async throws -> WKWebView {
        let webView = WKWebView()
        webView.loadHTMLString(PreviewPane.shell, baseURL: nil)
        for _ in 0..<200 {
            if webView.isLoading == false,
               let ready = try? await webView.evaluateJavaScript("typeof window.mdv"),
               ready as? String == "object" {
                return webView
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("preview shell did not finish loading")
        return webView
    }

    private func apply(_ source: String, to webView: WKWebView) async throws {
        let blocks = MarkdownPipeline.render(source).blocks
        let json = String(decoding: try JSONEncoder().encode(blocks), as: UTF8.self)
        _ = try await webView.evaluateJavaScript("window.mdv.apply(\(json))")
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
        try await apply("# One\n\nTwo\n", to: webView)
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
        let body = (1...20).map { "Paragraph \($0).\n\n" }.joined()
        try await apply(body, to: webView)

        // Tag the live nodes; a tag survives only if the node itself survives.
        _ = try await webView.evaluateJavaScript("""
        Array.from(document.getElementById('content').children)
             .forEach((el, i) => el.setAttribute('data-mark', 'm' + i));
        """)

        try await apply("\n" + body, to: webView)

        let after = try await marks(of: webView)
        #expect(after == (0..<20).map { "m\($0)" }, "every node should have survived the line shift")

        // …and their line attributes should have been patched, not left stale.
        let firstLine = try await webView.evaluateJavaScript(
            "document.getElementById('content').firstElementChild.getAttribute('data-src-line')"
        ) as? String
        #expect(firstLine == "2")
    }

    @Test("Editing one block replaces only that block")
    func editReplacesOnlyChangedBlock() async throws {
        let webView = try await loadedWebView()
        try await apply("Alpha.\n\nBeta.\n\nGamma.\n", to: webView)
        _ = try await webView.evaluateJavaScript("""
        Array.from(document.getElementById('content').children)
             .forEach((el, i) => el.setAttribute('data-mark', 'm' + i));
        """)

        try await apply("Alpha.\n\nBeta EDITED.\n\nGamma.\n", to: webView)

        let after = try await marks(of: webView)
        #expect(after == ["m0", "-", "m2"], "only the edited block should be a fresh node")
    }
}
