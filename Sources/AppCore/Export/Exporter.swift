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

    /// Why the last `export` returned nil, for the caller to put in front of
    /// the reader. §10's export used to fail by *succeeding* with a broken file
    /// — an app-only URL left in an href is invisible until someone clicks it —
    /// so the invariant below refuses to write one and says what stopped it.
    public private(set) var failure: String?

    private var webView: WKWebView?
    private var handler: PreviewSchemeHandler?
    private var ready: CheckedContinuation<Void, Never>?
    private var liveNavigation: WKNavigation?

    public override init() { super.init() }

    /// Renders `tab` offscreen and returns a self-contained document.
    public func export(
        _ tab: TabModel, settings: SettingsStore, options: Options = Options()
    ) async -> Result? {
        failure = nil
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

        // Two calls, because the two sides have to agree on the *same strings*.
        // The first asks the DOM for every URL it holds — already decoded, so
        // `a&b.png` arrives as `a&b.png` and not as the `a&amp;b.png` a scan of
        // the emitted markup produced; the map Swift sends back is therefore
        // keyed, by construction, on what the page will look up. Scanning the
        // escaped markup instead silently failed to inline every filename
        // containing `&`, `<`, `>` or `"`.
        guard let urls = try? await webView.callAsyncJavaScript(
            "return window.mdv.exportURLs();", arguments: [:], in: nil, contentWorld: .page
        ) as? [String: Any] else {
            failure = "Could not read \(tab.fileName)'s links and images for export."
            return nil
        }
        let rewrites = self.rewrites(for: urls, tab: tab, options: options)
        guard let snapshot = try? await webView.callAsyncJavaScript(
            "return window.mdv.exportSnapshot(replacements);",
            arguments: ["replacements": rewrites.payload], in: nil, contentWorld: .page
        ) as? [String: Any] else {
            failure = "Could not serialise \(tab.fileName) for export."
            return nil
        }

        // §10: "nothing reaches outside the file". `mdviewer:` resolves only
        // inside this app, so a `src` or `href` still on it after the pass is a
        // reference the reader can never follow — and, on the `file` host, the
        // author's home directory written into a document they are mailing.
        // The page counts them off the serialised DOM rather than Swift
        // searching the string, so a document that merely *mentions* the scheme
        // in its prose (this project's own spec does) is not a failure.
        let stragglers = snapshot["stragglers"] as? [String] ?? []
        guard stragglers.isEmpty else {
            failure = """
            \(tab.fileName) was not exported: \(stragglers.count) link or image \
            would only work inside MDViewer (\(stragglers.prefix(3).joined(separator: ", "))).
            """
            return nil
        }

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
              \(noscriptFallback)
              """
            : ""

        // The *effective* mode, not the requested one. `margin` reserves a
        // 13rem right margin from `base.css`, and only the script can give it
        // back when the window is too narrow (§3.5) — so stamping `margin` on a
        // document that ships no script froze 240 px of padding at every width,
        // measured as a 108 px text column in a 380 px window. With no asides
        // to place, the two modes look identical, so the honest stamp is the one
        // the file can actually honour.
        let stamped = needsScript ? mode : FootnotePlacement.afterBlock.rawValue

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
        <body data-footnotes="\(escape(stamped))">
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

    // MARK: - URLs

    /// What the page must swap in before it serialises. Every key is a string
    /// the DOM handed over, so every lookup on the page side hits.
    private struct Rewrites {
        /// `img src` → the `data:` URI, or the plain reference when there is
        /// nothing to embed.
        var images: [String: String] = [:]
        /// `img src` → §4.1's explanation, for an image that will not work.
        var unresolved: [String: String] = [:]
        /// `a href` → an href a browser with no app behind it can follow.
        var links: [String: String] = [:]
        /// `data-target-path` → §4.4's exported wiki-link href.
        var wiki: [String: String] = [:]

        var payload: [String: Any] {
            ["images": images, "unresolved": unresolved, "links": links, "wiki": wiki]
        }
    }

    private static let docPrefix = "\(PreviewSchemeHandler.scheme)://doc/"
    private static let filePrefix = "\(PreviewSchemeHandler.scheme)://file/"

    /// Resolves everything the page found. Both scheme hosts and both element
    /// kinds go through here: handling only `doc` images left absolute-path
    /// images, `file://` images and every ordinary `[see other](other.md)` as
    /// dead custom-scheme URLs in the exported file.
    private func rewrites(for urls: [String: Any], tab: TabModel, options: Options) -> Rewrites {
        let directory = tab.document.url?.deletingLastPathComponent()
        var out = Rewrites()

        for source in Set(urls["images"] as? [String] ?? []) {
            image(source, directory: directory, options: options, into: &out)
        }
        for href in Set(urls["links"] as? [String] ?? []) {
            if href.hasPrefix(Self.docPrefix) {
                // §4.4's export rule, which is written about wiki-links but is
                // the only thing a relative link can mean once the app is gone:
                // a linked set is exported together, so `.md` becomes `.html`.
                out.links[href] = exportedHref(String(href.dropFirst(Self.docPrefix.count)))
            } else if href.hasPrefix(Self.filePrefix) {
                // An absolute path names one file on one machine rather than a
                // member of an exported set, so the extension is left alone —
                // rewriting it would point at a `.html` nobody produced.
                out.links[href] = "file:///" + href.dropFirst(Self.filePrefix.count)
            }
        }
        for path in Set(urls["wiki"] as? [String] ?? []) {
            out.wiki[path] = wikiHref(path)
        }
        return out
    }

    private func image(
        _ source: String, directory: URL?, options: Options, into out: inout Rewrites
    ) {
        // §10 leaves a remote image as a URL unless the reader asked for it to
        // be fetched; either way it is not this app's to resolve.
        if source.hasPrefix("http://") || source.hasPrefix("https://") {
            guard options.inlineRemoteImages, let url = URL(string: source),
                  let embedded = ExportAssets.embed(url) else { return }
            out.images[source] = embedded.uri
            return
        }
        let reference: String
        if source.hasPrefix(Self.docPrefix) {
            reference = String(source.dropFirst(Self.docPrefix.count))
        } else if source.hasPrefix(Self.filePrefix) {
            reference = "file:///" + source.dropFirst(Self.filePrefix.count)
        } else {
            // A `data:` URI the author inlined themselves, or a scheme the
            // export has no opinion about. Leave it exactly as it is.
            return
        }

        guard let file = localFile(for: source, directory: directory),
              let embedded = ExportAssets.embed(file)
        else {
            // Nothing to embed, but the src still has to stop being an app-only
            // URL: §10's file must carry no `mdviewer:` reference even when the
            // picture behind it is missing. It falls back to what the author
            // wrote, which at least names the file, and carries §4.1's reason.
            out.images[source] = reference
            out.unresolved[source] = directory == nil && source.hasPrefix(Self.docPrefix)
                ? "This image is relative to the document's folder. Save the document first."
                : "Image not found: \(reference)"
            return
        }
        out.images[source] = embedded.uri
        if !embedded.decodable {
            // §4.1's marker, decided here rather than by the offscreen page's
            // `error` event — which had not fired when the DOM was snapshotted,
            // so a corrupt file used to reach the reader as a blank box with
            // nothing to say why.
            out.unresolved[source] = "Image could not be decoded: \(reference)"
        }
    }

    /// The file a `mdviewer://doc/…` or `mdviewer://file/…` URL names.
    private func localFile(for source: String, directory: URL?) -> URL? {
        guard let url = URL(string: source), url.scheme == PreviewSchemeHandler.scheme,
              !url.path.isEmpty
        else { return nil }
        switch url.host {
        case "file":
            // §4.1: the `file` host carries no containment check — the author
            // wrote that path out, and it is not a relative reference escaping
            // upward. The scheme handler serves it on the same terms.
            return URL(fileURLWithPath: url.path)
        case "doc":
            guard let directory else { return nil }
            let relative = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
            guard !relative.isEmpty else { return nil }
            // The same containment rule the scheme handler applies (§4.1): an
            // export must not reach outside the document's own directory either.
            let base = directory.resolvingSymlinksInPath().standardizedFileURL
            let candidate = base.appendingPathComponent(relative)
                .standardizedFileURL.resolvingSymlinksInPath()
            guard candidate.pathComponents.starts(with: base.pathComponents) else { return nil }
            return candidate
        default:
            return nil
        }
    }

    /// §4.4: "a relative `href` to the target's path with the `.md` extension
    /// rewritten to `.html`". A fragment or a query is split off first, so
    /// `other.md#section` keeps the anchor it was pointing at.
    private func exportedHref(_ reference: String) -> String {
        let cut = reference.firstIndex(where: { $0 == "#" || $0 == "?" })
        let path = cut.map { String(reference[..<$0]) } ?? reference
        let tail = cut.map { String(reference[$0...]) } ?? ""
        for suffix in [".md", ".markdown"] where path.lowercased().hasSuffix(suffix) {
            return String(path.dropLast(suffix.count)) + ".html" + tail
        }
        return reference
    }

    /// §4.4's wiki-link href, built from where the target *resolved* — not from
    /// the target as written, which named the same file two different ways for
    /// `[[Deep]]` and `[[notes/Deep]]` and could only ever be right for one of
    /// them. Percent-encoded whole, because a `#` or a `?` in a note's name
    /// otherwise truncates the href at the fragment and the link goes nowhere.
    private func wikiHref(_ path: String) -> String {
        // Whole-path, not `exportedHref`: this is a filename all the way to the
        // end, so a `#` in it is part of the name and not a fragment to keep
        // clear of. `notes/Q# A.md` is a real note and has to reach `.html`.
        var target = path
        for suffix in [".md", ".markdown"] where target.lowercased().hasSuffix(suffix) {
            target = String(target.dropLast(suffix.count)) + ".html"
            break
        }
        // `.urlPathAllowed` keeps `/` as a separator and encodes `#`, `?`, `%`,
        // spaces and everything non-ASCII, which is exactly the set that breaks.
        return target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
    }

    /// §3.5 places footnotes with JavaScript, so a viewer that strips scripts
    /// — a webmail preview, a sanitising archiver, "open with scripting off" —
    /// sees `base.css` hide every aside and nothing put a copy anywhere else:
    /// the bodies vanish from an emailed document, silently. Restoring them
    /// where they were emitted is the one placement that needs no script.
    private var noscriptFallback: String {
        """
        <noscript><style>
        body[data-footnotes] #content aside.footnote { display: revert; }
        body[data-footnotes="margin"] { padding-right: var(--page-padding, 2rem); }
        </style></noscript>
        """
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
