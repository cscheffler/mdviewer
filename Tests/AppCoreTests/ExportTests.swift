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

/// Loads an exported document the way a reader would — as a plain file, with
/// no app around it — and asks the page what it did.
@MainActor
final class ReaderBrowser: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var ready: CheckedContinuation<Void, Never>?

    init(width: CGFloat) {
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 900))
        super.init()
        webView.navigationDelegate = self
    }

    func open(_ html: String) async {
        await withCheckedContinuation { continuation in
            ready = continuation
            webView.loadHTMLString(html, baseURL: nil)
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

@MainActor
@Suite("Self-contained HTML export (§10)")
struct ExportTests {
    /// The milestone's headline: the file must open with the network off and
    /// no sidecar files beside it.
    @Test("Nothing in an export reaches outside the file")
    func selfContained() async throws {
        let html = try #require(await exported("""
        # Title

        Text with `code`, a [link](https://example.com) and $x^2$ maths.

        ```swift
        let a = 1
        ```
        """)).html

        // A stylesheet or a script the browser has to go and fetch is exactly
        // what §10 exists to eliminate.
        #expect(!html.contains("<link "), "an external stylesheet survived")
        #expect(!html.contains("<script src"), "an external script survived")
        // The custom scheme only resolves inside the app.
        #expect(!html.contains("mdviewer://"))
        #expect(html.hasPrefix("<!doctype html>"))
    }

    @Test("The document's own content is present, already typeset")
    func contentIsRendered() async throws {
        let html = try #require(await exported("""
        # Heading

        A paragraph.

        | a | b |
        | --- | --- |
        | 1 | 2 |
        """)).html
        #expect(html.contains("<h1"))
        #expect(html.contains("<table"))
        #expect(html.contains("A paragraph"))
    }

    /// §10 embeds KaTeX's fonts, but only for a document that has maths — they
    /// are ~200 KB and most documents have none.
    @Test("KaTeX fonts ship only when the document contains maths")
    func mathsFontsAreConditional() async throws {
        let withMaths = try #require(await exported("Inline $x^2$ maths.")).html
        #expect(withMaths.contains("data:font/woff2;base64,"))
        #expect(withMaths.contains("katex"))

        let without = try #require(await exported("No maths here at all.")).html
        #expect(!without.contains("data:font/woff2;base64,"))
        #expect(without.utf8.count < withMaths.utf8.count)
    }

    @Test("Highlighting ships as pre-rendered spans and CSS, with no script")
    func codeNeedsNoScript() async throws {
        let html = try #require(await exported("""
        ```swift
        let a = 1
        ```
        """)).html
        #expect(html.contains("hljs"), "the code was not highlighted before serialising")
        #expect(!html.contains("highlight.min.js"))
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

        // The aside is still at its emitted position, not in the margin host.
        #expect(result.html.contains("aside"))
        #expect(result.html.contains("<div id=\"margin-notes\"></div>"),
                "the margin host was serialised already populated")
        // …and the reader's browser is given what it needs to hoist and degrade.
        #expect(result.html.contains("mdv.standalone"))
        #expect(result.html.contains("data-footnotes=\"margin\""))
    }

    @Test("A document with no footnotes ships no script at all")
    func noScriptWithoutFootnotes() async throws {
        let html = try #require(await exported("# Just a heading\n\nAnd text.")).html
        #expect(!html.contains("<script"))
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
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-wiki-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "target".write(to: directory.appendingPathComponent("Target.md"),
                           atomically: true, encoding: .utf8)
        let source = directory.appendingPathComponent("doc.md")
        try "See [[Target]] and [[Missing]].".write(to: source, atomically: true, encoding: .utf8)

        let workspace = Workspace()
        let tab = try #require(workspace.open(source))
        let index = VaultIndex()
        index.setRoot(directory)
        tab.wikiResolver = index.resolver(relativeTo: directory)
        let html = try #require(await Exporter().export(tab, settings: SettingsStore())).html

        #expect(html.contains("href=\"Target.html\""))
        // The unresolved one must not be clickable at all.
        #expect(html.contains("<span class=\"wikilink broken\">Missing</span>"))
        #expect(!html.contains("href=\"Missing.html\""))
    }

    @Test("A local image is embedded; a remote one is left as a URL")
    func images() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-img-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A one-pixel PNG, so the assertion is about embedding rather than size.
        let png = Data(base64Encoded: """
        iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==
        """)!
        try png.write(to: directory.appendingPathComponent("dot.png"))
        let source = directory.appendingPathComponent("doc.md")
        let markdown = "![local](dot.png) and ![remote](https://example.com/x.png)"
        try markdown.write(to: source, atomically: true, encoding: .utf8)

        let workspace = Workspace()
        let tab = try #require(workspace.open(source))
        let html = try #require(await Exporter().export(tab, settings: SettingsStore())).html

        #expect(html.contains("data:image/png;base64,"))
        #expect(html.contains("https://example.com/x.png"), "a remote image was fetched uninvited")
        #expect(!html.contains("mdviewer://doc/dot.png"))
    }

    /// §4.1's marker survives into the export on purpose: the file is embedded
    /// either way, but if this app could not decode it neither can the reader's
    /// browser, and a broken image with no explanation is worse than one with.
    @Test("An image that cannot be decoded keeps its explanation")
    func undecodableImageKeepsItsMarker() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-bad-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A PNG signature over bytes that are not a PNG.
        try (Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 0, count: 32))
            .write(to: directory.appendingPathComponent("broken.png"))
        let source = directory.appendingPathComponent("doc.md")
        try "![alt](broken.png)".write(to: source, atomically: true, encoding: .utf8)

        let workspace = Workspace()
        let tab = try #require(workspace.open(source))
        let html = try #require(await Exporter().export(tab, settings: SettingsStore())).html

        #expect(html.contains("unresolved"), "the reader is left with no explanation")
        // The bytes still travel with the document.
        #expect(html.contains("data:image/png;base64,"))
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
        let hidden = try #require(await exported(markdown)).html
        #expect(hidden.contains("<title>The Real Title</title>"))
        // `front-matter` also names a rule in the inlined stylesheet, so the
        // assertion has to be about the element, not the string.
        #expect(!hidden.contains("<header id=\"front-matter\""),
                "hidden is the default (§3.4)")

        let settings = SettingsStore()
        settings.set("page.frontMatter", .choice("metadata"), scope: .global, for: nil)
        let shown = try #require(await exported(markdown, settings: settings)).html
        #expect(shown.contains("<header id=\"front-matter\""))
        #expect(shown.contains("Carl"))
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
    }

    @Test("A print stylesheet ships with every export")
    func printStylesheet() async throws {
        let css = try #require(await exported("Text.")).css
        #expect(css.contains("@media print"))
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
