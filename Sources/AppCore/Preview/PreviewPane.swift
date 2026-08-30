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
    /// Never read here: SwiftUI re-runs `updateNSView` when a stored property
    /// changes, and nothing else in this view's value moves when Save As
    /// re-points the document. Without it the coordinator never learns the
    /// document root changed (§4.1).
    let documentURL: URL?
    /// Resolved from the settings store for *this* document (§8.1), so a
    /// per-document override reaches the page the same way a global does.
    let style: PreviewStyle

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        // The handler must be registered on the configuration before the web
        // view exists, so the shell itself is served over the scheme rather
        // than injected — that is what lets KaTeX's stylesheet resolve its own
        // relative font URLs, and what lets §4.1's CSP arrive as a header.
        let configuration = WKWebViewConfiguration()
        // §7.3: the page reports where the reader has scrolled to, and never
        // reports a scroll it made itself.
        configuration.userContentController.add(context.coordinator, name: "sync")
        let handler = PreviewSchemeHandler { Self.shell }
        handler.documentDirectory = tab.document.url?.deletingLastPathComponent()
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        context.coordinator.schemeHandler = handler

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        // Public API. A KVC write to `drawsBackground` would raise
        // NSUnknownKeyException the day the private property is renamed.
        webView.underPageBackgroundColor = .textBackgroundColor
        context.coordinator.show(tab, revision: revision, style: style, in: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.openFiles = { [workspace] urls in
            DocumentActions.open(urls, in: workspace)
        }
        // §7: the page is moved by line, not by pixels, so the two panes stay
        // aligned through a re-render that changes block heights. Registered on
        // every update, because one web view serves every tab (§4.2).
        tab.movePreview = { [weak webView] target in
            switch target {
            case .line(let line):
                webView?.evaluateJavaScript("window.mdv.scrollToLine(\(line))")
            case .end:
                webView?.evaluateJavaScript("window.mdv.scrollToEnd()")
            }
        }
        context.coordinator.show(tab, revision: revision, style: style, in: webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        func userContentController(
            _ controller: WKUserContentController, didReceive message: WKScriptMessage
        ) {
            guard message.name == "sync", let report = message.body as? [String: Any],
                  let line = report["line"] as? Double, let tab
            else { return }
            // Stashed whoever ends up driving: it is what the panes are
            // restored to after a tab switch (§7.2).
            tab.syncLine = line
            // The page says whether a real gesture is behind this scroll; §7.3
            // hands the wheel over at once when there is, and falls back to the
            // idle timer when there is not.
            guard tab.sync.shouldDrive(.preview, userInitiated: report["user"] as? Bool ?? false)
            else { return }
            if report["atEnd"] as? Bool == true {
                tab.moveEditor?(.end)
            } else {
                tab.moveEditor?(.line(line))
            }
        }

        weak var webView: WKWebView?
        var schemeHandler: PreviewSchemeHandler?
        var openFiles: (([URL]) -> Void)?
        private(set) weak var tab: TabModel?
        private var isReady = false
        private var pending: [RenderedBlock]?
        private var lastKeys: [String] = []
        private var lastLines: [Int] = []
        private var lastRevision: Int?
        /// The navigation the DOM will belong to. Two tab switches in quick
        /// succession leave two loads in flight, and the first one's
        /// `didFinish` arrives against a page the second is about to discard.
        private var liveNavigation: WKNavigation?
        /// The document root the page was loaded for (§4.1).
        private var loadedURL: URL?

        /// Everything external the coordinator does, as a seam: §4.4's policy
        /// is the app's only defence against a document opening a URL by
        /// itself, and a test cannot assert on the user's browser.
        var openExternally: (URL) -> Void = { NSWorkspace.shared.open($0) }

        /// §4.1: a relative image in an unsaved document has no directory to
        /// resolve against, so the bridge explains that rather than leaving a
        /// silent broken image.
        var documentIsSaved = true

        /// The whole of `updateNSView`'s work, on the coordinator rather than
        /// the representable so §13 can drive a tab switch without a SwiftUI
        /// `Context` — the one regression a model-level tab test cannot catch.
        func show(_ tab: TabModel, revision: Int, style: PreviewStyle, in webView: WKWebView) {
            self.webView = webView
            wantedStyle = style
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
                load(webView)
                tab.scheduleRender(debounce: .zero)
            } else if loadedURL != tab.document.url {
                // Save As re-points the document root. Every `mdviewer://doc/…`
                // in the page was resolved against the old one — an image that
                // failed while the document was untitled still carries §4.1's
                // unresolved marker and its tooltip — and the morph reuses the
                // nodes holding them, so re-applying would refetch nothing. A
                // reload does, and re-pointing the root is a deliberate user
                // action, which is what §4.2 puts on the structural path.
                loadedURL = tab.document.url
                forget()
                load(webView)
            } else if noteRevision(revision) {
                // A new revision means the text changed; re-run the debounced
                // pipeline. The result arrives observably and brings us back
                // here to apply it.
                tab.scheduleRender()
            }

            // §4.3's fast path: a property change restyles the page in place.
            // Pushed before the blocks so a settings change that also re-renders
            // does not paint once with the old values first.
            pushStyle(style)
            if self.style.footnoteMode != style.footnoteMode {
                self.style.footnoteMode = style.footnoteMode
                apply(tab.rendered?.blocks ?? [], force: true)
            }
            apply(tab.rendered?.blocks ?? [])
        }

        /// The line to put back once the incoming tab's first render has been
        /// applied (§7.2). A switch reloads the shell, so the page starts at
        /// scrollTop 0 while the source pane restores its own position, and the
        /// two sat about 150 lines apart until whichever pane moved next.
        private var pendingRestoreLine: Double?

        private func adopt(_ tab: TabModel, revision: Int) {
            self.tab = tab
            lastRevision = revision
            loadedURL = tab.document.url
            pendingRestoreLine = tab.syncLine
            forget()
        }

        /// Drops everything this coordinator believes about the page's DOM.
        /// `lastKeys` above all: it is what stops `apply` re-sending markup,
        /// so carrying it across a load leaves the page permanently empty.
        private func forget() {
            isReady = false
            pending = nil
            lastKeys = []
            lastLines = []
            // A new shell carries the stylesheet's defaults and nothing else,
            // so every property has to be pushed again. Keeping the old record
            // would leave the page unstyled with the coordinator believing it
            // had already been styled — the same class of bug as `lastKeys`.
            style.variables = [:]
            style.syntaxTheme = PreviewStyle().syntaxTheme
        }

        private func load(_ webView: WKWebView) {
            liveNavigation = webView.load(URLRequest(url: PreviewSchemeHandler.shellURL))
        }

        /// True when this is a revision we have not scheduled a render for.
        private func noteRevision(_ revision: Int) -> Bool {
            guard lastRevision != revision else { return false }
            lastRevision = revision
            return true
        }

        /// A load has started, so the DOM the page holds is already doomed —
        /// including one this coordinator has just finished populating. Two tab
        /// switches within a few milliseconds hit exactly that: `didFinish`
        /// fires for the superseded load, `apply` records its keys, and the
        /// arriving page then wipes the DOM those keys describe. Every later
        /// `apply` matched `lastKeys` and sent nothing, leaving the pane blank
        /// for the rest of the session (§4.2).
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            liveNavigation = navigation
            forget()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // A finish for a superseded load describes a page that is about to
            // be replaced; anything applied to it is lost, and recording it
            // would make the surviving page look up to date.
            guard navigation === liveNavigation else { return }
            isReady = true
            // Before the blocks: the shell is styled by `base.css` alone until
            // this lands, so applying content first paints the document once at
            // the defaults and then jumps to the reader's settings.
            pushStyle(wantedStyle)
            // Whatever the page held before, it holds nothing now — a fresh
            // shell, a reload, or a document's own refresh. Re-send in full.
            apply(tab?.rendered?.blocks ?? pending ?? [], force: true)
            pending = nil
        }

        /// Crosses the bridge with the key and line of every block, but with
        /// markup only for the blocks the page does not already hold.
        ///
        /// Interpolating every block's HTML into an `evaluateJavaScript` string
        /// made the crossing O(document) on every keystroke — measured at 10k
        /// lines with maths: a 730 KB payload and 70 ms of round trip, against
        /// §12's 250 ms budget for the whole update.
        /// What the page has actually been told, so each push carries only the
        /// difference. Reset by `forget()`: a fresh shell holds none of it.
        var style = PreviewStyle()

        /// §4.3: restyling never re-renders. Only the two halves that differ
        /// cross the bridge, and neither touches a DOM node.
        private func pushStyle(_ wanted: PreviewStyle) {
            guard isReady, let webView else { return }
            if style.variables != wanted.variables {
                style.variables = wanted.variables
                webView.callAsyncJavaScript(
                    "return window.mdv.style(vars);",
                    arguments: ["vars": wanted.variables], in: nil, in: .page
                ) { _ in }
            }
            if style.syntaxTheme != wanted.syntaxTheme {
                style.syntaxTheme = wanted.syntaxTheme
                webView.callAsyncJavaScript(
                    "return window.mdv.syntaxTheme(name);",
                    arguments: ["name": wanted.syntaxTheme], in: nil, in: .page
                ) { _ in }
            }
        }

        /// The style the representable last handed over, kept so a page that
        /// reloads can be restyled without waiting for the next update.
        private var wantedStyle = PreviewStyle()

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

            var payload: [String: Any] = [
                "keys": keys, "lines": lines, "html": html,
                "footnoteMode": style.footnoteMode,
                "documentSaved": documentIsSaved,
            ]
            // Sent with the blocks rather than after them: the page can only
            // find the line once it holds the DOM the anchors come from, and it
            // holds the target across the typesetting and placement passes that
            // move everything again (§7.1).
            if let restore = pendingRestoreLine, isReady {
                payload["restoreLine"] = restore
                pendingRestoreLine = nil
            }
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
            // Only an actual click leaves the app. A markdown file is untrusted
            // input (§4.1) and the CSP has no say over `<meta http-equiv=
            // "refresh">`, which arrives here as `.other` with no click behind
            // it — routing that to `NSWorkspace` would let any previewed
            // document open any URL in the user's browser (§4.4).
            guard navigationAction.navigationType == .linkActivated else { return }
            switch url.scheme {
            case "http", "https", "mailto":
                openExternally(url)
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
    <link id="hl-light" rel="stylesheet" href="highlight/github-light.css" media="(prefers-color-scheme: light)">
    <link id="hl-dark" rel="stylesheet" href="highlight/github-dark.css" media="(prefers-color-scheme: dark)">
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
