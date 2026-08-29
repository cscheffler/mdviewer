import SwiftUI
import WebKit

/// The rendered pane (§4). The page shell is loaded once per document; every
/// subsequent update is a keyed morph of top-level blocks applied over the JS
/// bridge, not a reload — so an edit in one block leaves every other block's
/// DOM node, selection and find state untouched (§4.2).
struct PreviewPane: NSViewRepresentable {
    @Environment(Workspace.self) private var workspace
    let tab: TabModel
    let revision: Int
    @AppStorage(FootnotePlacement.defaultsKey) private var footnotePlacement = FootnotePlacement.endOfDocument

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        // The handler must be registered on the configuration before the web
        // view exists, so the shell itself is served over the scheme rather
        // than injected — that is what lets KaTeX's stylesheet resolve its own
        // relative font URLs, and what lets §4.1's CSP arrive as a header.
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { Self.shell }
        handler.documentDirectory = tab.document.url?.deletingLastPathComponent()
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        context.coordinator.schemeHandler = handler

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        // Public API. A KVC write to `drawsBackground` would raise
        // NSUnknownKeyException the day the private property is renamed.
        webView.underPageBackgroundColor = .textBackgroundColor
        context.coordinator.show(tab, revision: revision,
                                 footnoteMode: footnotePlacement.rawValue, in: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.openFiles = { [workspace] urls in
            DocumentActions.open(urls, in: workspace)
        }
        context.coordinator.show(tab, revision: revision,
                                 footnoteMode: footnotePlacement.rawValue, in: webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var webView: WKWebView?
        var schemeHandler: PreviewSchemeHandler?
        var openFiles: (([URL]) -> Void)?
        private(set) weak var tab: TabModel?
        private var isReady = false
        private var pending: [RenderedBlock]?
        private var lastKeys: [String] = []
        private var lastLines: [Int] = []
        private var lastRevision: Int?

        /// §4.1: a relative image in an unsaved document has no directory to
        /// resolve against, so the bridge explains that rather than leaving a
        /// silent broken image.
        var documentIsSaved = true

        /// The whole of `updateNSView`'s work, on the coordinator rather than
        /// the representable so §13 can drive a tab switch without a SwiftUI
        /// `Context` — the one regression a model-level tab test cannot catch.
        func show(_ tab: TabModel, revision: Int, footnoteMode: String, in webView: WKWebView) {
            self.webView = webView
            // Save As re-points the document, so the doc root can change under us.
            schemeHandler?.documentDirectory = tab.document.url?.deletingLastPathComponent()
            documentIsSaved = tab.document.url != nil

            if self.tab !== tab {
                // One web view serves every tab (§4.2 keeps it alive across the
                // switch), so nothing about the outgoing document may survive
                // into the incoming one: the shell is reloaded, which drops any
                // script the previous document managed to run, and everything
                // the coordinator believes about the page is reset.
                //
                // The revision counter is *per document* and every freshly
                // loaded one starts at zero, so one shared counter mistook the
                // new tab's revision for one already scheduled: no render was
                // ever requested and the pane stayed on "Nothing to preview
                // yet" (§4.2).
                adopt(tab, revision: revision)
                webView.load(URLRequest(url: PreviewSchemeHandler.shellURL))
                tab.scheduleRender(debounce: .zero)
            } else if noteRevision(revision) {
                // A new revision means the text changed; re-run the debounced
                // pipeline. The result arrives observably and brings us back
                // here to apply it.
                tab.scheduleRender()
            }

            if self.footnoteMode != footnoteMode {
                self.footnoteMode = footnoteMode
                apply(tab.rendered?.blocks ?? [], force: true)
            }
            apply(tab.rendered?.blocks ?? [])
        }

        private func adopt(_ tab: TabModel, revision: Int) {
            self.tab = tab
            lastRevision = revision
            isReady = false
            pending = nil
            lastKeys = []
            lastLines = []
        }

        /// True when this is a revision we have not scheduled a render for.
        private func noteRevision(_ revision: Int) -> Bool {
            guard lastRevision != revision else { return false }
            lastRevision = revision
            return true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isReady = true
            if let pending { apply(pending, force: true) }
            pending = nil
        }

        /// Crosses the bridge with the key and line of every block, but with
        /// markup only for the blocks the page does not already hold.
        ///
        /// Interpolating every block's HTML into an `evaluateJavaScript` string
        /// made the crossing O(document) on every keystroke — measured at 10k
        /// lines with maths: a 730 KB payload and 70 ms of round trip, against
        /// §12's 250 ms budget for the whole update.
        /// §3.5's placement mode. M5 moves this into the settings model; for
        /// now it is app-level so all three modes can be exercised.
        var footnoteMode: String = FootnotePlacement.endOfDocument.rawValue

        func apply(_ blocks: [RenderedBlock], force: Bool = false) {
            guard isReady else { pending = blocks; return }
            let keys = blocks.map(\.key)
            let lines = blocks.map(\.line)
            guard force || keys != lastKeys || lines != lastLines else { return }

            var have: [String: Int] = [:]
            if !force { for key in lastKeys { have[key, default: 0] += 1 } }
            var sent: [String: Int] = [:]
            var html: [String: String] = [:]
            for block in blocks {
                sent[block.key, default: 0] += 1
                if sent[block.key, default: 0] > have[block.key, default: 0] {
                    html[block.key] = block.html
                }
            }
            lastKeys = keys
            lastLines = lines

            let payload: [String: Any] = [
                "keys": keys, "lines": lines, "html": html,
                "footnoteMode": footnoteMode,
                "documentSaved": documentIsSaved,
            ]
            webView?.callAsyncJavaScript(
                "return window.mdv.apply(payload);",
                arguments: ["payload": payload],
                in: nil,
                in: .page
            ) { [weak self] result in
                // A page that was reloaded under us holds none of the blocks we
                // withheld markup for; re-send everything rather than leave a
                // hole in the document.
                guard case .success(let value) = result,
                      let report = value as? [String: Any],
                      let missing = report["missing"] as? Int, missing > 0
                else { return }
                self?.lastKeys = []
                self?.lastLines = []
                self?.apply(blocks, force: true)
            }
        }

        /// Only the shell may load. Everything else is routed rather than
        /// navigated, so a link cannot replace the document (§4.4).
        ///
        /// `mdviewer://` is *not* blanket-allowed: §3.4 rewrites a relative
        /// link to `mdviewer://doc/…`, and letting that navigate would throw
        /// the rendered document away and leave the app with no way back.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow); return
            }
            // The shell itself, and in-page fragments of it — which is also the
            // footnote back-link mechanism (§4.4).
            let shell = PreviewSchemeHandler.shellURL
            if url.scheme == "about"
                || (url.scheme == shell.scheme && url.host == shell.host && url.path == shell.path) {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            switch url.scheme {
            case "http", "https", "mailto":
                NSWorkspace.shared.open(url)
            case PreviewSchemeHandler.scheme:
                // A document-relative link. Open the file it names as a tab
                // (§9.5) rather than navigating the preview onto it.
                if let file = schemeHandler?.resolve(url) { openFiles?([file]) }
            default:
                break
            }
        }
    }

    /// Loaded once per document. Every asset is fetched over `mdviewer://app/…`
    /// rather than inlined, so ~600 KB of KaTeX does not cross the bridge on
    /// each load. The Content-Security-Policy arrives as a response header
    /// (§4.1), not from here.
    static let shell = """
    <!doctype html><html><head><meta charset="utf-8">
    <link rel="stylesheet" href="katex/katex.min.css">
    <link rel="stylesheet" href="highlight/github-light.css" media="(prefers-color-scheme: light)">
    <link rel="stylesheet" href="highlight/github-dark.css" media="(prefers-color-scheme: dark)">
    <link rel="stylesheet" href="preview/base.css">
    </head>
    <body>
    <div id="content"></div>
    <p id="placeholder">Nothing to preview yet.</p>
    <script src="katex/katex.min.js"></script>
    <script src="highlight/highlight.min.js"></script>
    <script src="preview/bridge.js"></script>
    </body></html>
    """
}
