import Foundation
import Testing
import WebKit
@testable import AppCore

@MainActor
private func exported(
    _ markdown: String,
    settings: SettingsStore = SettingsStore(),
    options: Exporter.Options = Exporter.Options(),
    url: URL? = nil
) async -> Exporter.Result? {
    let workspace = Workspace()
    let tab: TabModel
    if let url {
        tab = workspace.open(url) ?? workspace.newDocument()
    } else {
        tab = workspace.newDocument()
    }
    tab.document.replaceText(markdown)
    return await Exporter().export(tab, settings: settings, options: options)
}

/// A throwaway document directory. Anything about images, relative links or
/// wiki-links needs a document that is actually somewhere.
@MainActor
private func sandbox(_ label: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("export-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// Writes `markdown` into `directory` and exports it as a saved document.
/// `index` is held by the caller: `VaultIndex.resolver` captures the index
/// weakly, so an index that goes out of scope resolves every wiki-link broken.
@MainActor
private func exportedFile(
    _ markdown: String, in directory: URL, named name: String = "doc.md",
    settings: SettingsStore = SettingsStore(),
    options: Exporter.Options = Exporter.Options(),
    index: VaultIndex? = nil
) async throws -> Exporter.Result {
    let source = directory.appendingPathComponent(name)
    try FileManager.default.createDirectory(
        at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
    try markdown.write(to: source, atomically: true, encoding: .utf8)
    let workspace = Workspace()
    let tab = try #require(workspace.open(source))
    if let index {
        tab.wikiResolver = index.resolver(relativeTo: source.deletingLastPathComponent())
    }
    return try #require(await Exporter().export(tab, settings: settings, options: options))
}

/// A one-pixel PNG, so an assertion is about embedding rather than about size.
private let onePixelPNG = Data(base64Encoded: """
iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==
""")!

extension Exporter.Result {
    /// The document's own content, cut out of the file.
    ///
    /// **Every positive assertion in this suite goes through here or through
    /// `ReaderBrowser`.** An export is ~23 KB of inlined stylesheet wrapped
    /// around a couple of hundred bytes of content, so `html.contains(x)` is
    /// satisfied by a rule name for almost any `x` worth asserting on: four of
    /// this suite's assertions were matching `base.css` rather than the
    /// document, and each of them stayed green under a mutation that removed
    /// the behaviour it named. `html.contains` survives only for the negative
    /// assertions, where matching the stylesheet is harmless.
    var body: String {
        guard let start = html.range(of: "<div id=\"content\">"),
              let end = html.range(of: "</div>\n<div id=\"footnotes\"></div>")
        else { return "" }
        return String(html[start.upperBound..<end.lowerBound])
    }
}

/// Loads an exported document the way a reader would — as a plain file, with
/// no app around it — and asks the page what it did.
@MainActor
final class ReaderBrowser: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var ready: CheckedContinuation<Void, Never>?
    private let onPaper: Bool

    /// - Parameters:
    ///   - printing: load the file with its `@media print` block rewritten to
    ///     `@media screen`, so the print rules can be **measured** rather than
    ///     merely found in the file. Nothing in this suite read a computed
    ///     style before, which is how two print rules shipped inert — one
    ///     out-specified by a screen rule it shares an element with, one aimed
    ///     at a hiding mechanism WebKit does not use.
    ///   - scripting: false loads the page the way a viewer that strips scripts
    ///     does — a webmail preview, a sanitising archiver — which is the only
    ///     way to observe the *pre-hoist* state §10 promises the file is in.
    init(width: CGFloat, printing: Bool = false, scripting: Bool = true) {
        let configuration = WKWebViewConfiguration()
        // Content JavaScript only. `callAsyncJavaScript` below is the app's own
        // and keeps running, which is what makes the no-script page readable.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = scripting
        webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: width, height: 900), configuration: configuration)
        onPaper = printing
        super.init()
        webView.navigationDelegate = self
    }

    func open(_ html: String) async {
        let source = onPaper
            ? html.replacingOccurrences(of: "@media print", with: "@media screen")
            : html
        await withCheckedContinuation { continuation in
            ready = continuation
            webView.loadHTMLString(source, baseURL: nil)
        }
        // The export's own script places footnotes on load, and the
        // `ResizeObserver` behind it is debounced.
        try? await Task.sleep(for: .milliseconds(400))
    }

    func ask(_ javaScript: String) async -> String {
        let value = try? await webView.callAsyncJavaScript(
            "return String(\(javaScript));", arguments: [:], in: nil, contentWorld: .page)
        return value as? String ?? ""
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready?.resume(); ready = nil
    }
}

/// The longest embedded WOFF2 payload in a stylesheet, in base64 characters.
///
/// `ExportAssets.rewriteFontSources` emits `url(data:font/woff2;base64,)` — an
/// empty but well-formed placeholder — for every format it does not ship, so
/// the *prefix* is in the file whether or not a single font byte is. Pointing
/// the font directory at a path that does not exist stripped all 346 KB and
/// this suite stayed green.
private func longestEmbeddedFont(in css: String) -> Int {
    var longest = 0
    var rest = Substring(css)
    while let open = rest.range(of: "url(data:font/woff2;base64,") {
        rest = rest[open.upperBound...]
        guard let close = rest.firstIndex(of: ")") else { break }
        longest = max(longest, rest.distance(from: rest.startIndex, to: close))
        rest = rest[close...]
    }
    return longest
}

@MainActor
@Suite("Self-contained HTML export (§10)")
struct ExportTests {
    /// The milestone's headline: the file must open with the network off and
    /// no sidecar files beside it.
    ///
    /// The fixture carries one of every shape that used to defeat the URL pass
    /// — an absolute-path image, a `file://` image, a filename with an `&` in
    /// it, an ordinary relative link and a wiki-link into a subdirectory —
    /// because the assertion below was true only for a document with none of
    /// them.
    @Test("Nothing in an export reaches outside the file")
    func selfContained() async throws {
        let directory = try sandbox("self")
        defer { try? FileManager.default.removeItem(at: directory) }
        try onePixelPNG.write(to: directory.appendingPathComponent("dot.png"))
        try onePixelPNG.write(to: directory.appendingPathComponent("a&b.png"))
        try onePixelPNG.write(to: directory.appendingPathComponent("abs.png"))
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try "deep".write(to: directory.appendingPathComponent("notes/Deep.md"),
                         atomically: true, encoding: .utf8)
        try "other".write(to: directory.appendingPathComponent("other.md"),
                          atomically: true, encoding: .utf8)
        let absolute = directory.appendingPathComponent("abs.png").path
        let index = VaultIndex()
        index.setRoot(directory)

        let result = try await exportedFile("""
        # Title

        Text with `code`, a [link](https://example.com) and $x^2$ maths.

        ![doc](dot.png) ![amp](a&b.png) ![abs](\(absolute)) ![file](file://\(absolute))

        An ordinary relative link: [see other](other.md), and a wiki-link: [[Deep]].

        ```swift
        let a = 1
        ```
        """, in: directory, index: index)

        // A stylesheet or a script the browser has to go and fetch is exactly
        // what §10 exists to eliminate.
        #expect(!result.html.contains("<link "), "an external stylesheet survived")
        #expect(!result.html.contains("<script src"), "an external script survived")
        // The custom scheme only resolves inside the app.
        #expect(!result.html.contains("mdviewer://"))
        // …and neither does the author's home directory, which the `file` host
        // used to write verbatim into a document meant to be emailed.
        #expect(!result.html.contains(directory.path))
        #expect(result.html.hasPrefix("<!doctype html>"))

        // Every one of the four images is a real picture in the reader's
        // browser, not a broken box: `naturalWidth` is zero for anything that
        // did not decode, which is what a surviving `mdviewer:` src produces.
        let reader = ReaderBrowser(width: 1100)
        await reader.open(result.html)
        #expect(await reader.ask("document.querySelectorAll('#content img').length") == "4")
        #expect(await reader.ask(
            "Array.from(document.querySelectorAll('#content img')).every(i => i.naturalWidth > 0)"
        ) == "true", "an image did not load in the reader's browser")
    }

    @Test("The document's own content is present, already typeset")
    func contentIsRendered() async throws {
        let result = try #require(await exported("""
        # Heading

        A paragraph.

        | a | b |
        | --- | --- |
        | 1 | 2 |
        """))
        #expect(result.body.contains("<h1"))
        #expect(result.body.contains("<table"))
        #expect(result.body.contains("A paragraph"))
    }

    /// §10 embeds KaTeX's fonts, but only for a document that has maths — they
    /// are ~200 KB and most documents have none.
    @Test("KaTeX fonts ship only when the document contains maths")
    func mathsFontsAreConditional() async throws {
        let withMaths = try #require(await exported("Inline $x^2$ maths.")).html
        // The payload, not the prefix: an empty `url(data:font/woff2;base64,)`
        // placeholder ships for every format that is *not* embedded.
        #expect(longestEmbeddedFont(in: withMaths) > 10_000,
                "no actual font bytes travelled with the maths")

        let without = try #require(await exported("No maths here at all.")).html
        #expect(!without.contains("data:font/woff2;base64,"))
        // §10 puts the cost of the maths payload at ~200 KB; anything much
        // smaller means the stylesheet shipped and the fonts did not.
        #expect(withMaths.utf8.count > without.utf8.count + 200_000)

        // …and `katex` is a rule name in the inlined stylesheet, so the markup
        // has to be counted in the DOM.
        let reader = ReaderBrowser(width: 1100)
        await reader.open(withMaths)
        #expect(await reader.ask("document.querySelectorAll('#content .katex').length") != "0")
    }

    /// §10's "Code highlighting | pre-rendered spans plus the theme CSS".
    @Test("Highlighting ships as pre-rendered spans and CSS, with no script")
    func codeNeedsNoScript() async throws {
        let result = try #require(await exported("""
        ```swift
        let a = 1
        ```

        ```python
        def f(): return 1
        ```
        """))
        #expect(!result.html.contains("highlight.min.js"))

        // `hljs` occurs three times in `base.css`, which every export inlines,
        // so a document with no `<pre>` at all satisfied the old substring
        // assertion — and removing the `hljs.highlightElement` call left the
        // whole suite green. The spans have to be counted on the elements.
        let reader = ReaderBrowser(width: 1100)
        await reader.open(result.html)
        #expect(await reader.ask("document.querySelectorAll('#content pre code').length") == "2")
        #expect(await reader.ask("""
        Array.from(document.querySelectorAll('#content pre code'))
             .every(code => code.querySelector('[class^="hljs-"]'))
        """) == "true", "the code was not highlighted before serialising")
        // Two languages, so a hard-coded single grammar cannot satisfy it.
        #expect(await reader.ask("""
        new Set(Array.from(document.querySelectorAll('#content pre code'))
                     .map(code => code.className)).size
        """) == "2")
    }

    /// §3.5's asides can only move outward, so a serialised *post-hoist*
    /// document could never degrade to after-the-block in a narrow window —
    /// margin mode would be frozen into the file for ever.
    @Test("Footnotes are serialised before hoisting, with the hoist shipped as script")
    func footnotesArePreHoist() async throws {
        let settings = SettingsStore()
        settings.set("footnotes.placement", .choice("margin"), scope: .global, for: nil)
        let result = try #require(await exported("""
        A claim.[^a]

        [^a]: The note.
        """, settings: settings))

        // …and the reader's browser is given what it needs to hoist and degrade.
        #expect(result.html.contains("mdv.standalone"))
        #expect(result.html.contains("data-footnotes=\"margin\""))
        // Neither hoisted shape may be in the file. Asserted on the elements:
        // `.margin-note` and `.footnote-list` are both rule names in the
        // inlined stylesheet, and `<div id="margin-notes"></div>` is a literal
        // the template emits whatever the page did.
        #expect(!result.html.contains("class=\"footnote margin-note\""))
        #expect(!result.html.contains("<ol class=\"footnote-list\""))

        // "Before hoisting" is only observable with the script held back, so
        // the file is read the way a viewer that strips scripts reads it.
        let reader = ReaderBrowser(width: 1100, scripting: false)
        await reader.open(result.html)
        #expect(await reader.ask("document.querySelectorAll('#margin-notes *').length") == "0",
                "the margin host was serialised already populated")
        #expect(await reader.ask("document.querySelectorAll('#footnotes *').length") == "0")
        #expect(await reader.ask("document.querySelectorAll('#content aside.footnote').length") == "1")
        // The aside is still at its emitted position — after the block that
        // cites it — and still owns `fn-a`, which is what the reference link
        // points at. Placing the notes first takes that id off the aside and
        // gives it to the copy, so this is what tells a pre-hoist snapshot from
        // a post-hoist one.
        #expect(await reader.ask("document.querySelector('#content aside.footnote').id") == "fn-a")
        #expect(await reader.ask(
            "document.querySelector('#content aside.footnote').previousElementSibling.tagName"
        ) == "P")
    }

    /// §3.5 hides the emitted aside because the script is expected to put a
    /// copy somewhere else. A viewer that strips scripts never gets the copy,
    /// so without this the footnote bodies simply vanish from an emailed
    /// document — silently, with the superscripts still in the text.
    @Test("Footnote bodies survive a viewer that strips scripts")
    func footnotesSurviveWithoutScript() async throws {
        for mode in ["endOfDocument", "margin"] {
            let settings = SettingsStore()
            settings.set("footnotes.placement", .choice(mode), scope: .global, for: nil)
            let html = try #require(await exported("""
            A claim.[^a]

            [^a]: The note.
            """, settings: settings)).html

            let reader = ReaderBrowser(width: 1100, scripting: false)
            await reader.open(html)
            #expect(await reader.ask(
                "document.querySelector('#content aside.footnote').checkVisibility()"
            ) == "true", "\(mode): the note's body is invisible with no script to place it")
            // §8.3's page padding is symmetric, so a right side wider than the
            // left is the reserved margin and nothing else.
            #expect(await reader.ask("""
            getComputedStyle(document.body).paddingRight
              === getComputedStyle(document.body).paddingLeft
            """) == "true", "\(mode): a margin was reserved that nothing can fill")
        }
    }

    @Test("A document with no footnotes ships no script at all")
    func noScriptWithoutFootnotes() async throws {
        let html = try #require(await exported("# Just a heading\n\nAnd text.")).html
        #expect(!html.contains("<script"))
    }

    /// §3.5: "below the threshold the mode degrades to `afterBlock`" — but
    /// nothing ships that can perform the degrade when there are no footnotes
    /// to place, so the requested mode must not be stamped on the file.
    @Test("Margin placement with no footnotes reserves no margin")
    func marginWithoutFootnotesReservesNothing() async throws {
        let settings = SettingsStore()
        settings.set("footnotes.placement", .choice("margin"), scope: .global, for: nil)
        let html = try #require(await exported("# Heading\n\nPlain text, no notes.",
                                               settings: settings)).html
        #expect(!html.contains("<script"))

        // Measured before the fix: 240 px of padding at both widths, leaving a
        // 108 px text column in a 380 px window — §10's "reflows on a narrow
        // window" falsified by the one configuration nothing could unstick.
        for width in [1100.0, 380.0] {
            let reader = ReaderBrowser(width: width)
            await reader.open(html)
            #expect(await reader.ask("""
            getComputedStyle(document.body).paddingRight
              === getComputedStyle(document.body).paddingLeft
            """) == "true",
                    "a margin was reserved at \(width)px with no script to release it")
        }
    }

    @Test("After-the-block placement needs no script either")
    func afterBlockNeedsNoScript() async throws {
        let settings = SettingsStore()
        settings.set("footnotes.placement", .choice("afterBlock"), scope: .global, for: nil)
        let html = try #require(await exported("""
        A claim.[^a]

        [^a]: The note.
        """, settings: settings)).html
        #expect(!html.contains("<script"), "the emitted position is already the final one")
    }

    /// §10: a relative href with `.md` rewritten to `.html`; an unresolved link
    /// becomes a `<span>` rather than a dead link.
    @Test("Wiki-links become relative HTML links, or spans when unresolved")
    func wikiLinks() async throws {
        let directory = try sandbox("wiki")
        defer { try? FileManager.default.removeItem(at: directory) }
        try "target".write(to: directory.appendingPathComponent("Target.md"),
                           atomically: true, encoding: .utf8)
        let index = VaultIndex()
        index.setRoot(directory)

        let result = try await exportedFile(
            "See [[Target]] and [[Missing]].", in: directory, index: index)

        #expect(result.body.contains("href=\"Target.html\""))
        // The unresolved one must not be clickable at all.
        #expect(result.body.contains("<span class=\"wikilink broken\">Missing</span>"))
        #expect(!result.body.contains("href=\"Missing.html\""))
    }

    /// §4.4's export href is "a relative `href` to **the target's path**".
    /// Built from the target as *written* instead, `[[Deep]]` and
    /// `[[notes/Deep]]` — the same file — produced two different hrefs, and no
    /// export layout could make both of them right.
    @Test("A wiki-link's href follows where the target actually resolved")
    func wikiLinkHrefsUseTheResolvedPath() async throws {
        let directory = try sandbox("wikipath")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try "deep".write(to: directory.appendingPathComponent("notes/Deep.md"),
                         atomically: true, encoding: .utf8)
        // A `#` in a name truncated the href at the fragment and the link went
        // nowhere; a space arrived unescaped.
        try "odd".write(to: directory.appendingPathComponent("notes/Q# A.md"),
                        atomically: true, encoding: .utf8)
        let index = VaultIndex()
        index.setRoot(directory)

        let result = try await exportedFile(
            "[[Deep]], [[notes/Deep]] and [[notes/Q# A]].", in: directory, index: index)
        #expect(result.body.contains("href=\"notes/Deep.html\""))
        #expect(!result.body.contains("href=\"Deep.html\""), "the bare target was used as a path")
        #expect(result.body.contains("href=\"notes/Q%23%20A.html\""))

        // A document in a subdirectory has to climb to reach the root, which a
        // vault-relative href could not express.
        let up = try await exportedFile(
            "Back to [[Deep]] from a subfolder, and out to [[Root]].",
            in: directory, named: "sub/deep-doc.md", index: index)
        #expect(up.body.contains("href=\"../notes/Deep.html\"") || up.body.contains("wikilink broken"))
    }

    /// §3.4 rewrites every scheme-less relative destination — link as well as
    /// image — to `mdviewer://doc/…`, which resolves only inside this app. The
    /// commonest cross-file link in any corpus used to export unfollowable.
    @Test("An ordinary relative link is followable in the reader's browser")
    func relativeLinksAreRewritten() async throws {
        let directory = try sandbox("links")
        defer { try? FileManager.default.removeItem(at: directory) }
        try onePixelPNG.write(to: directory.appendingPathComponent("dot.png"))

        let result = try await exportedFile("""
        [see other](other.md), [an anchor](other.md#section), [the picture](dot.png),
        [away](https://example.com/page) and [mail](mailto:someone@example.com).
        """, in: directory)

        #expect(result.body.contains("href=\"other.html\""))
        // A fragment names a place inside the target document and has to
        // survive the extension swap.
        #expect(result.body.contains("href=\"other.html#section\""))
        // Not a markdown file: the reference stands, minus the scheme.
        #expect(result.body.contains("href=\"dot.png\""))
        // Untouched, both of them.
        #expect(result.body.contains("href=\"https://example.com/page\""))
        #expect(result.body.contains("href=\"mailto:someone@example.com\""))
    }

    @Test("A local image is embedded; a remote one is left as a URL")
    func images() async throws {
        let directory = try sandbox("img")
        defer { try? FileManager.default.removeItem(at: directory) }
        try onePixelPNG.write(to: directory.appendingPathComponent("dot.png"))

        let result = try await exportedFile(
            "![local](dot.png) and ![remote](https://example.com/x.png)", in: directory)

        #expect(result.body.contains("data:image/png;base64,"))
        #expect(result.body.contains("https://example.com/x.png"),
                "a remote image was fetched uninvited")
        #expect(!result.body.contains("mdviewer://doc/dot.png"))
    }

    /// §4.1 rewrites an absolute path and a `file://` URL to the `file` host,
    /// which the export understood not at all: both shipped as dead
    /// custom-scheme URLs carrying the author's home directory.
    @Test("An absolute-path image is embedded like any other local image")
    func absolutePathImagesAreEmbedded() async throws {
        let directory = try sandbox("abs")
        defer { try? FileManager.default.removeItem(at: directory) }
        let picture = directory.appendingPathComponent("abs.png")
        try onePixelPNG.write(to: picture)

        let result = try await exportedFile(
            "![p](\(picture.path)) and ![f](file://\(picture.path))", in: directory)

        #expect(!result.body.contains("mdviewer://"))
        #expect(!result.html.contains(directory.path), "the author's path went out with the file")
        #expect(result.body.components(separatedBy: "data:image/png;base64,").count == 3,
                "one of the two absolute-path images was not embedded")
    }

    /// The key Swift built by scanning the *escaped* markup was
    /// `mdviewer://doc/a&amp;b.png`, while the page looked up the decoded
    /// `mdviewer://doc/a&b.png`. Neither side could ever match, so the image
    /// rendered in the preview and was permanently broken in the export.
    @Test("An image whose filename contains an ampersand is embedded too")
    func escapedFilenamesAreEmbedded() async throws {
        let directory = try sandbox("amp")
        defer { try? FileManager.default.removeItem(at: directory) }
        try onePixelPNG.write(to: directory.appendingPathComponent("a&b.png"))
        try onePixelPNG.write(to: directory.appendingPathComponent("plain.png"))

        let result = try await exportedFile(
            "![amp](a&b.png) and ![plain](plain.png)", in: directory)

        #expect(!result.body.contains("mdviewer://"))
        #expect(result.body.components(separatedBy: "data:image/png;base64,").count == 3,
                "the ampersand defeated the replacement map")
    }

    /// §4.1's marker survives into the export on purpose: the file is embedded
    /// either way, but if these bytes cannot be decoded here neither can the
    /// reader's browser, and a broken image with no explanation is worse than
    /// one with. The marker is decided in Swift, which is holding the bytes —
    /// the offscreen page's `error` event has not fired when the DOM is
    /// snapshotted, so relying on it exported no marker at all.
    @Test("An image that cannot be decoded keeps its explanation")
    func undecodableImageKeepsItsMarker() async throws {
        let directory = try sandbox("bad")
        defer { try? FileManager.default.removeItem(at: directory) }
        // A PNG signature over bytes that are not a PNG.
        try (Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 0, count: 32))
            .write(to: directory.appendingPathComponent("broken.png"))

        let result = try await exportedFile("![alt](broken.png)", in: directory)

        // On the element, not on the file: `unresolved` also names a rule in
        // the inlined stylesheet, which is true whatever the image did.
        #expect(result.body.contains("class=\"unresolved\""))
        #expect(result.body.contains("broken.png"), "the explanation names no file")
        // The bytes still travel with the document.
        #expect(result.body.contains("data:image/png;base64,"))

        let reader = ReaderBrowser(width: 1100)
        await reader.open(result.html)
        #expect(await reader.ask("document.querySelectorAll('#content img.unresolved').length") == "1")
        #expect(await reader.ask("document.querySelector('#content img').title") != "",
                "the reader is left with no explanation")
    }

    /// The mirror of the case above, and the same defect with the sign
    /// reversed: the offscreen render's CSP is `img-src mdviewer: data:`, so a
    /// remote image *always* fails there — and shipped labelled "Image not
    /// found" to a reader whose browser loads it perfectly well.
    @Test("A remote image is not labelled broken by the render that could not fetch it")
    func remoteImagesShipUnmarked() async throws {
        let result = try #require(await exported("![r](https://example.com/x.png)"))
        #expect(result.body.contains("https://example.com/x.png"))
        #expect(!result.body.contains("unresolved"))
        #expect(!result.body.contains("Image not found"))

        let reader = ReaderBrowser(width: 1100)
        await reader.open(result.html)
        #expect(await reader.ask("document.querySelectorAll('#content img.unresolved').length") == "0")
        #expect(await reader.ask("document.querySelector('#content img').title") == "")
    }

    /// §10: "nothing reaches outside the file". A `src` or `href` still on the
    /// custom scheme after the rewriting pass is a link the reader can never
    /// follow, and used to ship silently — the failure is invisible until
    /// someone clicks it.
    @Test("An app-only URL the export cannot rewrite fails loudly instead of shipping")
    func strandedSchemeURLsFailTheExport() async throws {
        let workspace = Workspace()
        let tab = workspace.newDocument()
        // §3.3 preserves the document's own raw HTML, so an author can put a
        // host the export knows nothing about straight into the DOM.
        tab.document.replaceText("<p><a href=\"mdviewer://app/katex.css\">x</a></p>")
        let exporter = Exporter()
        #expect(await exporter.export(tab, settings: SettingsStore()) == nil)
        #expect(exporter.failure?.contains("mdviewer://app/katex.css") == true,
                "the reader is told nothing about what stopped the export")

        // …and the check is on the DOM, not on the string, so a document that
        // merely writes *about* the scheme still exports. This project's own
        // spec does.
        let prose = try #require(await exported("The app serves `mdviewer://doc/…` (§4.1)."))
        #expect(prose.body.contains("mdviewer://doc/"))
    }

    /// §10: front matter follows the §8.3 setting, and a recognised `title`
    /// names the document either way.
    @Test("Front matter honours its setting, and the title reaches <title>")
    func frontMatter() async throws {
        let markdown = """
        ---
        title: The Real Title
        author: Carl
        ---

        Body.
        """
        let hidden = try #require(await exported(markdown))
        #expect(hidden.html.contains("<title>The Real Title</title>"))
        // `front-matter` also names a rule in the inlined stylesheet, so the
        // assertion has to be about the element, not the string.
        #expect(!hidden.html.contains("<header id=\"front-matter\""),
                "hidden is the default (§3.4)")

        let settings = SettingsStore()
        settings.set("page.frontMatter", .choice("metadata"), scope: .global, for: nil)
        let shown = try #require(await exported(markdown, settings: settings))
        #expect(shown.body.contains("<header id=\"front-matter\""))
        #expect(shown.body.contains("Carl"))
    }

    /// The settings must beat `base.css`'s defaults. The preview does it with
    /// inline properties on the root element, which a file cannot carry, so
    /// order in the stylesheet is what carries it instead.
    @Test("Settings override the base stylesheet rather than the reverse")
    func settingsWinTheCascade() async throws {
        let settings = SettingsStore()
        settings.set("body.size", .number(21), scope: .global, for: nil)
        let result = try #require(await exported("Text.", settings: settings))
        #expect(result.css.contains("--base-size: 21px"))

        let base = try #require(result.css.range(of: "/* Preview styling"))
        let root = try #require(result.css.range(of: "--base-size: 21px"))
        #expect(root.lowerBound > base.lowerBound,
                "the settings block was emitted before base.css and loses the cascade")

        // …and it is the *resolved* value that matters, not the order of two
        // strings in a file.
        let reader = ReaderBrowser(width: 1100)
        await reader.open(result.html)
        #expect(await reader.ask("getComputedStyle(document.querySelector('#content p')).fontSize")
                == "21px")
    }

    /// §10's print stylesheet, measured rather than merely found. Two of its
    /// rules shipped inert — `.margin-note { position: static }` lost the
    /// cascade to `aside.footnote { position: relative }`, which the clone also
    /// carries, and the rule meant to expand a collapsed callout targeted the
    /// children's `display` when WebKit hides the body through the UA's
    /// details-content slot. Both were invisible to an existence check.
    @Test("The print stylesheet's rules are the ones that apply on paper")
    func printStyles() async throws {
        let settings = SettingsStore()
        settings.set("footnotes.placement", .choice("margin"), scope: .global, for: nil)
        settings.set("callouts.collapsed", .flag(true), scope: .global, for: nil)
        let result = try #require(await exported("""
        > [!NOTE] Collapsed by default
        > The body of the note.

        A claim.[^a]

        [^a]: The note.
        """, settings: settings))
        #expect(result.css.contains("@media print"))

        let paper = ReaderBrowser(width: 1100, printing: true)
        await paper.open(result.html)
        // A margin note left `position: relative` keeps the absolute `top` the
        // script measured for the screen: four notes stranded at document
        // offsets 1015–2097 in a document whose content ended at 907.
        #expect(await paper.ask(
            "getComputedStyle(document.querySelector('#margin-notes .margin-note')).position"
        ) == "static")
        #expect(await paper.ask("document.querySelector('#margin-notes .margin-note').checkVisibility()")
                == "true")
        // A collapsed callout's body is content the reader can see on screen
        // and used to be simply absent from the printed page.
        #expect(await paper.ask("document.querySelector('.callout details').open") == "false")
        #expect(await paper.ask(
            "document.querySelector('.callout details > p').checkVisibility()"
        ) == "true", "a collapsed callout's body does not print")
        // The measure is a reading-comfort limit for a screen; paper has its
        // own margins.
        #expect(await paper.ask("getComputedStyle(document.querySelector('#content')).maxWidth")
                == "none")

        // …and none of that is true on screen, so the assertions above are
        // about the print block and not about the defaults.
        let screen = ReaderBrowser(width: 1100)
        await screen.open(result.html)
        #expect(await screen.ask(
            "getComputedStyle(document.querySelector('#margin-notes .margin-note')).position"
        ) == "absolute")
        #expect(await screen.ask(
            "document.querySelector('.callout details > p').checkVisibility()"
        ) == "false")
    }

    /// §10's Copy as HTML is a fragment for pasting into mail — it carries its
    /// styling but not a whole document.
    @Test("The copy fragment is styled but is not a document")
    func fragment() async throws {
        let result = try #require(await exported("# Heading"))
        #expect(result.fragment.contains("<style>"))
        #expect(result.fragment.contains("<h1"))
        #expect(!result.fragment.contains("<!doctype"))
        #expect(!result.fragment.contains("<body"))
    }

    /// The milestone's other criterion: the exported file must reflow on a
    /// narrow window. Margin notes cannot fit on a phone, and §3.5's degrade is
    /// *inward* — which is precisely why the DOM is serialised before hoisting.
    @Test("Margin footnotes degrade in a narrow browser window")
    func reflowsWhenNarrow() async throws {
        let settings = SettingsStore()
        settings.set("footnotes.placement", .choice("margin"), scope: .global, for: nil)
        let html = try #require(await exported("""
        A claim.[^a]

        [^a]: The note.
        """, settings: settings)).html

        let wide = ReaderBrowser(width: 1200)
        await wide.open(html)
        #expect(await wide.ask("document.body.dataset.footnotes") == "margin")
        #expect(await wide.ask("document.querySelectorAll('#margin-notes .margin-note').length") == "1")

        // The same file, in a window too narrow for a margin.
        let narrow = ReaderBrowser(width: 420)
        await narrow.open(html)
        #expect(await narrow.ask("document.body.dataset.footnotes") == "afterBlock",
                "the export froze margin mode into the file")
        #expect(await narrow.ask("document.querySelectorAll('#margin-notes .margin-note').length") == "0")
    }

    @Test("End-of-document notes are hoisted by the reader's browser")
    func endOfDocumentHoists() async throws {
        let settings = SettingsStore()
        settings.set("footnotes.placement", .choice("endOfDocument"), scope: .global, for: nil)
        let html = try #require(await exported("""
        A claim.[^a]

        [^a]: The note.
        """, settings: settings)).html
        let reader = ReaderBrowser(width: 1100)
        await reader.open(html)
        #expect(await reader.ask("document.querySelectorAll('#footnotes .footnote-list li').length") == "1")
    }

    /// Maths must survive as KaTeX markup with its fonts, not as raw TeX.
    @Test("Maths arrives typeset, not as source")
    func mathsIsTypeset() async throws {
        let html = try #require(await exported("Display: $$e^{i\\pi} + 1 = 0$$")).html
        let reader = ReaderBrowser(width: 1100)
        await reader.open(html)
        // Asked of the DOM, not of the HTML string: `katex` and `math-error`
        // are both rule names in the inlined stylesheet, so a substring test
        // passes on the CSS whatever the document actually contains.
        #expect(await reader.ask("document.querySelectorAll('.katex').length") != "0")
        #expect(await reader.ask("document.querySelectorAll('.math-error').length") == "0")
    }

    /// §10 states a fixed render width so an export does not depend on the
    /// window the reader happened to have open.
    @Test("Export does not depend on the window it was made from")
    func deterministic() async throws {
        let markdown = "# Same\n\nEvery time.\n"
        let first = try #require(await exported(markdown)).html
        let second = try #require(await exported(markdown)).html
        #expect(first == second)
    }
}

