import AppKit
import SwiftUI
import WebKit

/// The rendered pane (§4). M0 shows the source as escaped text so the two
/// panes can be seen side by side; M1 replaces the body with real HTML from
/// the pipeline.
///
/// The web view is built once and kept: it survives tab switches so M1's keyed
/// morph (§4.2) and M4's scroll sync have something durable to talk to.
struct PreviewPane: NSViewRepresentable {
    @Environment(Workspace.self) private var workspace
    let tab: TabModel
    /// `Document.revision` — the observable edit signal (§2.4). Passing it in
    /// is what makes typing reach the preview at all.
    let revision: Int

    func makeCoordinator() -> Coordinator { Coordinator(tab: tab) }

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        // Public API: `setValue(false, forKey: "drawsBackground")` is
        // undocumented KVC on WKWebView and raises NSUnknownKeyException the
        // day it is renamed.
        webView.underPageBackgroundColor = .textBackgroundColor
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        context.coordinator.openFiles = { [workspace] urls in
            DocumentActions.open(urls, in: workspace)
        }
        webView.loadHTMLString(Self.page, baseURL: nil)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.show(tab, revision: revision)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var webView: WKWebView?
        var openFiles: (@MainActor ([URL]) -> Void)?

        private var tab: TabModel
        private var isLoaded = false
        private var shownRevision = -1

        init(tab: TabModel) { self.tab = tab }

        func show(_ tab: TabModel, revision: Int) {
            let switched = tab !== self.tab
            if switched {
                stashScroll(into: self.tab)
                self.tab = tab
            }
            guard switched || revision != shownRevision else { return }
            shownRevision = revision
            render(restoringScroll: switched ? tab.previewScroll : nil)
        }

        private func render(restoringScroll scroll: Double?) {
            guard isLoaded, let webView else { return }
            let source = Self.jsString(tab.document.text)
            let target = scroll.map { String($0) } ?? "null"
            webView.evaluateJavaScript("setSource(\(source), \(target))", completionHandler: nil)
        }

        /// Read before the new text is pushed: `evaluateJavaScript` runs in
        /// call order, so this sees the outgoing document.
        private func stashScroll(into tab: TabModel) {
            webView?.evaluateJavaScript("window.scrollY") { value, _ in
                MainActor.assumeIsolated { tab.previewScroll = (value as? Double) ?? 0 }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoaded = true
            render(restoringScroll: tab.previewScroll)
        }

        /// The preview never navigates. A file dropped on it belongs in a tab
        /// (§9.5); M1 replaces this with §4.4's full routing table.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url, url.scheme != "about" else {
                return decisionHandler(.allow)
            }
            if url.isFileURL { openFiles?([url]) }
            decisionHandler(.cancel)
        }

        /// The source is handed over as a JSON string literal, so nothing in
        /// the document can be read as JavaScript.
        static func jsString(_ text: String) -> String {
            guard let data = try? JSONSerialization.data(
                    withJSONObject: text, options: .fragmentsAllowed),
                  let literal = String(data: data, encoding: .utf8)
            else { return "\"\"" }
            return literal
        }
    }

    static let page = """
        <!doctype html><meta charset="utf-8">
        <style>
          :root { color-scheme: light dark; }
          body { font: 15px/1.6 -apple-system, system-ui, sans-serif;
                 margin: 0; padding: 22px 26px; }
          pre  { white-space: pre-wrap; word-wrap: break-word; margin: 0;
                 font: 13px/1.5 ui-monospace, SFMono-Regular, monospace; }
          .placeholder { opacity: .5; font-style: italic; }
        </style>
        <body>
          <pre id="source" hidden></pre>
          <p id="empty" class="placeholder">Nothing to preview yet.</p>
        </body>
        <script>
          function setSource(text, scroll) {
            const source = document.getElementById('source');
            source.textContent = text;
            source.hidden = text.length === 0;
            document.getElementById('empty').hidden = text.length > 0;
            if (scroll !== null) window.scrollTo(0, scroll);
          }
        </script>
        """
}
