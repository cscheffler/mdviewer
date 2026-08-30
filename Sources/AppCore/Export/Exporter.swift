import Foundation
import WebKit

/// §10's export. **The export is the preview**: an offscreen `WKWebView`
/// renders the document with the current effective settings, the DOM is
/// serialised, and its dependencies are inlined. The two cannot drift, because
/// they are the same page, the same stylesheet and the same script.
@MainActor
public final class Exporter: NSObject, WKNavigationDelegate {
    /// §10: a fixed content width, so an export does not depend on how wide the
    /// reader's window happened to be. The height only has to be enough for
    /// layout to run; the serialised DOM does not depend on it.
    public static let renderWidth: CGFloat = 1100

    public struct Options: Sendable {
        /// §10 leaves remote images as URLs by default — inlining them turns an
        /// export into a network fetch the reader never asked for.
        public var inlineRemoteImages = false
        public init(inlineRemoteImages: Bool = false) { self.inlineRemoteImages = inlineRemoteImages }
    }

    public struct Result: Sendable {
        public var html: String
        /// The content fragment alone, for §10's Copy as HTML.
        public var fragment: String
        public var css: String
    }

    private var webView: WKWebView?
    private var handler: PreviewSchemeHandler?
    private var ready: CheckedContinuation<Void, Never>?
    private var liveNavigation: WKNavigation?

    public override init() { super.init() }

    /// Renders `tab` offscreen and returns a self-contained document.
    public func export(
        _ tab: TabModel, settings: SettingsStore, options: Options = Options()
    ) async -> Result? {
        // Rendered here rather than reused from the tab: `tab.rendered` was
        // produced with whatever structural settings were in force when the tab
        // was last on screen, and a tab that has never been shown has none at
        // all. §10 exports with the *current* effective settings, so the
        // options come from the store and the render is always fresh.
        let style = settings.previewStyle(for: tab)
        let rendered = MarkdownPipeline.render(
            tab.document.text,
            options: settings.renderOptions(for: tab),
            wiki: tab.wikiResolver
        )

        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        handler.documentDirectory = tab.document.url?.deletingLastPathComponent()
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        self.handler = handler

        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: Self.renderWidth, height: 1400),
            configuration: configuration
        )
        webView.navigationDelegate = self
        self.webView = webView
        defer { self.webView = nil; self.handler = nil }

        await withCheckedContinuation { continuation in
            ready = continuation
            liveNavigation = webView.load(URLRequest(url: PreviewSchemeHandler.shellURL))
        }

        // §4.3's properties, exactly as the preview receives them.
        _ = try? await webView.callAsyncJavaScript(
            "return window.mdv.style(vars);",
            arguments: ["vars": style.variables], in: nil, contentWorld: .page)
        _ = try? await webView.callAsyncJavaScript(
            "return window.mdv.syntaxTheme(name);",
            arguments: ["name": style.syntaxTheme], in: nil, contentWorld: .page)

        // Deliberately `afterBlock`: that is the *pre-hoist* DOM, and §3.5's
        // asides can only be moved outward. Serialising a hoisted document
        // would freeze margin mode into the file, because no browser could move
        // an aside back inside the `<li>` it belongs to when the window is too
        // narrow for a margin.
        let payload: [String: Any] = [
            "keys": rendered.blocks.map(\.key),
            "lines": rendered.blocks.map(\.line),
            "html": Dictionary(rendered.blocks.map { ($0.key, $0.html) },
                               uniquingKeysWith: { first, _ in first }),
            "footnoteMode": FootnotePlacement.afterBlock.rawValue,
            "documentSaved": tab.document.url != nil,
        ]
        _ = try? await webView.callAsyncJavaScript(
            "return window.mdv.apply(payload);",
            arguments: ["payload": payload], in: nil, contentWorld: .page)

        // Built from the markup rather than from the page: Swift already holds
        // every block's HTML, and reading the files here means the snapshot
        // does not have to wait on the page's own image loads.
        let replacements = embeddedImages(
            in: rendered.blocks.map(\.html).joined(), tab: tab, options: options)
        guard let snapshot = try? await webView.callAsyncJavaScript(
            "return window.mdv.exportSnapshot(replacements);",
            arguments: ["replacements": replacements], in: nil, contentWorld: .page
        ) as? [String: Any] else { return nil }

        return assemble(
            snapshot: snapshot, tab: tab, settings: settings, style: style,
            title: rendered.title, options: options
        )
    }

    // MARK: - Assembly

    private func assemble(
        snapshot: [String: Any], tab: TabModel, settings: SettingsStore,
        style: PreviewStyle, title: String?, options: Options
    ) -> Result {
        let content = snapshot["content"] as? String ?? ""
        let hasMath = snapshot["hasMath"] as? Bool ?? false
        let hasCode = snapshot["hasCode"] as? Bool ?? false
        let hasFootnotes = snapshot["hasFootnotes"] as? Bool ?? false

        var sheets: [String] = []
        if hasMath, let katex = ExportAssets.katexCSS() { sheets.append(katex) }
        if hasCode { sheets.append(ExportAssets.highlightCSS(theme: style.syntaxTheme)) }
        if let base = ExportAssets.resource("preview/base.css") { sheets.append(base) }
        // After `base.css`, because the settings must win over its defaults —
        // the preview achieves the same thing with inline properties on the
        // root element, which an exported file cannot carry.
        sheets.append(SettingsCSS.rootBlock(from: settings.effectiveValues(for: tab)))
        let css = sheets.joined(separator: "\n\n")

        // §10: JavaScript ships only when something needs it. Footnote hoisting
        // is width-dependent — §3.5's threshold measures a width the author's
        // machine cannot know — so it has to run in the reader's browser.
        // Collapsible callouts need nothing: they are `<details>`/`<summary>`,
        // which collapse natively.
        let mode = style.footnoteMode
        let needsScript = hasFootnotes && mode != FootnotePlacement.afterBlock.rawValue
        let script = needsScript
            ? """
              <script>\(ExportAssets.resource("preview/bridge.js") ?? "")</script>
              <script>window.mdv.standalone(\(jsonString(mode)));</script>
              """
            : ""

        let documentTitle = title ?? tab.document.displayName
        let html = """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(documentTitle))</title>
        <style>
        \(css)
        </style>
        </head>
        <body data-footnotes="\(escape(mode))">
        <div id="content">\(content)</div>
        <div id="footnotes"></div>
        <div id="margin-notes"></div>
        \(script)
        </body>
        </html>
        """

        return Result(
            html: html,
            // §10's Copy as HTML: a fragment for pasting into mail, which keeps
            // the stylesheet because a bare fragment arrives unstyled.
            fragment: "<style>\n\(css)\n</style>\n<div id=\"content\">\(content)</div>",
            css: css
        )
    }

    /// Local images as `data:` URIs, keyed by the `src` they replace. Anything
    /// the export will not embed is simply absent, and the page leaves it be.
    private func embeddedImages(
        in html: String, tab: TabModel, options: Options
    ) -> [String: String] {
        let directory = tab.document.url?.deletingLastPathComponent()
        var map: [String: String] = [:]
        for source in Set(sources(in: html)) {
            if let replacement = inlined(source, directory: directory, options: options) {
                map[source] = replacement
            }
        }
        return map
    }

    private func sources(in html: String) -> [String] {
        var found: [String] = []
        var rest = Substring(html)
        while let open = rest.range(of: "src=\"") {
            rest = rest[open.upperBound...]
            guard let close = rest.firstIndex(of: "\"") else { break }
            found.append(String(rest[..<close]))
            rest = rest[close...]
        }
        return found
    }

    private func inlined(_ source: String, directory: URL?, options: Options) -> String? {
        if source.hasPrefix("data:") { return nil }
        if source.hasPrefix("http://") || source.hasPrefix("https://") {
            guard options.inlineRemoteImages, let url = URL(string: source) else { return nil }
            return ExportAssets.dataURI(for: url)
        }
        guard let url = URL(string: source), url.scheme == PreviewSchemeHandler.scheme,
              url.host == "doc", let directory
        else { return nil }
        let relative = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        guard !relative.isEmpty else { return nil }
        // The same containment rule the scheme handler applies (§4.1): an
        // export must not reach outside the document's own directory either.
        let base = directory.resolvingSymlinksInPath().standardizedFileURL
        let candidate = base.appendingPathComponent(relative)
            .standardizedFileURL.resolvingSymlinksInPath()
        guard candidate.pathComponents.starts(with: base.pathComponents) else { return nil }
        return ExportAssets.dataURI(for: candidate)
    }

    private func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func jsonString(_ s: String) -> String {
        (try? String(data: JSONEncoder().encode(s), encoding: .utf8)) ?? "\"\""
    }

    // MARK: - Navigation

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === liveNavigation else { return }
        ready?.resume()
        ready = nil
    }

    public func webView(
        _ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error
    ) {
        ready?.resume()
        ready = nil
    }
}
