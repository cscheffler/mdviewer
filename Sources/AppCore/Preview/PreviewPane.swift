import SwiftUI
import WebKit

/// The rendered pane (§4). The page shell is loaded once; every subsequent
/// update is a keyed morph of top-level blocks applied over the JS bridge, not
/// a reload — so an edit in one block leaves every other block's DOM node,
/// selection and find state untouched (§4.2).
struct PreviewPane: NSViewRepresentable {
    let tab: TabModel
    let revision: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = context.coordinator
        // Public API. A KVC write to `drawsBackground` would raise
        // NSUnknownKeyException the day the private property is renamed.
        webView.underPageBackgroundColor = .textBackgroundColor
        context.coordinator.webView = webView
        webView.loadHTMLString(Self.shell, baseURL: nil)
        tab.scheduleRender(debounce: .zero)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.webView = webView
        // A new revision means the text changed; re-run the debounced pipeline.
        // The result arrives observably and brings us back here to apply it.
        if context.coordinator.noteRevision(revision) {
            tab.scheduleRender()
        }
        context.coordinator.apply(tab.rendered?.blocks ?? [])
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var webView: WKWebView?
        private var isReady = false
        private var pending: [RenderedBlock]?
        private var lastKeys: [String] = []
        private var lastRevision: Int?

        /// True when this is a revision we have not scheduled a render for.
        func noteRevision(_ revision: Int) -> Bool {
            guard lastRevision != revision else { return false }
            lastRevision = revision
            return true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isReady = true
            if let pending { apply(pending, force: true) }
            pending = nil
        }

        func apply(_ blocks: [RenderedBlock], force: Bool = false) {
            guard isReady else { pending = blocks; return }
            let keys = blocks.map(\.key) + blocks.map { String($0.line) }
            guard force || keys != lastKeys else { return }
            lastKeys = keys

            guard let json = try? JSONEncoder().encode(blocks),
                  let literal = String(data: json, encoding: .utf8)
            else { return }
            webView?.evaluateJavaScript("window.mdv.apply(\(literal))")
        }

        /// Only the shell may load. Everything else is routed rather than
        /// navigated, so a link cannot replace the document (§4.4).
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow); return
            }
            if url.scheme == "about" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                if url.scheme == "http" || url.scheme == "https" { NSWorkspace.shared.open(url) }
            }
        }
    }

    /// Loaded once. CSS and the bridge are inlined from the bundle; §4.1's
    /// custom scheme handler arrives with M2, when images and KaTeX need it.
    static let shell: String = {
        func resource(_ name: String, _ ext: String) -> String {
            guard let url = Bundle.module.url(forResource: name, withExtension: ext,
                                              subdirectory: "Resources/preview"),
                  let text = try? String(contentsOf: url, encoding: .utf8)
            else { return "" }
            return text
        }
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <style>\(resource("base", "css"))</style></head>
        <body><div id="content"></div>
        <p id="placeholder">Nothing to preview yet.</p>
        <script>\(resource("bridge", "js"))</script>
        </body></html>
        """
    }()
}
