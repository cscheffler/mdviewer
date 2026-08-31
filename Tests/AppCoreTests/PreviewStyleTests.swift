import Foundation
import Testing
import WebKit
@testable import AppCore

/// §8.3 and §4.3, checked on the page instead of in a dictionary.
///
/// `everySettingReachesTheCSS` compares emitted property maps and
/// `everyVariableIsUsed` compares strings, so both stayed green while the page
/// did nothing at all: `list-style-type: symbols(cyclic "*")` and
/// `border: #ff0000` are not valid for the properties they land in, and a value
/// that is invalid at computed-value time resets its property to the *initial*
/// value rather than being ignored. Nothing short of `getComputedStyle` in the
/// engine the preview actually runs in can tell "the variable moved" from "the
/// page moved", and M5's done-when is the second one.
@MainActor
@Suite("Every settable property changes the page (§8.3)")
struct PreviewStyleTests {
    /// Held for the lifetime of each test: WKWebView keeps only a weak
    /// reference to a scheme handler.
    private static nonisolated(unsafe) var handlers: [PreviewSchemeHandler] = []

    // MARK: - What is asserted about one element

    private enum Expect {
        case exact(String)
        case not(String)
        case contains(String)
        case colour(String)
        case px(Double)
        /// A used value that is *at least* this many CSS pixels.
        ///
        /// For a border width, `.px` is the wrong question: WebKit snaps a used
        /// border width to whole device pixels, so `1.5px` computes to `1.5px`
        /// on a Retina display and to `1px` on a 1x one. This machine has both
        /// attached, and an offscreen `WKWebView` picks up whichever screen the
        /// process is associated with — so the exact assertion passed or failed
        /// depending on what else had run in the same process, a result the
        /// project's own done-gate cannot see. The *declared* width is asserted
        /// exactly, on the custom property, alongside this.
        case atLeastPx(Double)
        /// Multiples of the probed element's *own* font size.
        case em(Double)
        case rem(Double)
        case number(Double)

        var kind: String {
            switch self {
            case .exact: "exact"
            case .not: "not"
            case .contains: "contains"
            case .colour: "colour"
            case .px: "px"
            case .atLeastPx: "atLeastPx"
            case .em: "em"
            case .rem: "rem"
            case .number: "number"
            }
        }

        var argument: Any {
            switch self {
            case .exact(let s), .not(let s), .contains(let s), .colour(let s): s
            case .px(let n), .atLeastPx(let n), .em(let n), .rem(let n), .number(let n): n
            }
        }
    }

    private struct Check {
        let selector: String
        let pseudo: String
        let property: String
        let expect: Expect

        init(_ selector: String, _ property: String, _ expect: Expect, pseudo: String = "") {
            self.selector = selector
            self.pseudo = pseudo
            self.property = property
            self.expect = expect
        }

        var payload: [String: Any] {
            ["sel": selector, "pseudo": pseudo, "prop": property,
             "kind": expect.kind, "arg": expect.argument]
        }
    }

    /// One setting, one non-default value, and what the page must then look
    /// like. `context` is for the handful of settings that cannot be seen on
    /// their own — a zebra colour with striping off paints nothing.
    private struct Probe {
        let key: String
        let value: SettingValue
        let checks: [Check]
        var context: [String: SettingValue] = [:]
        var footnotes: FootnotePlacement = .endOfDocument

        init(_ key: String, _ value: SettingValue, _ checks: [Check],
             context: [String: SettingValue] = [:],
             footnotes: FootnotePlacement = .endOfDocument) {
            self.key = key
            self.value = value
            self.checks = checks
            self.context = context
            self.footnotes = footnotes
        }
    }

    // MARK: - The document every probe is measured against

    /// Loose and tight lists are both present because `ul.tight li` out-specifies
    /// `li`, so item spacing and nested spacing cannot be seen on the same list.
    private static let fixture = """
    # Doc Title

    ## First Section

    Body text with a [link](https://example.com), an ![inline](pic.png) image,
    `code span`, [[first wiki]], [[second wiki]] and a note[^a].

    ![standalone](pic.png)

    ### Subsection

    #### Deeper Still

    - loose one

    - loose two

    Separator paragraph.

    1. tight one
    2. tight two
       - nested tight

    Another separator.

    - [ ] task open

    - [x] task done

    > Quoted text.

    > [!NOTE] Note title
    > Note body.

    > [!TIP] Tip title
    > Tip body.

    > [!IMPORTANT] Important title
    > Important body.

    > [!WARNING] Warning title
    > Warning body.

    > [!CAUTION] Caution title
    > Caution body.

    | Head A | Head B |
    | ------ | ------ |
    | a1 | b1 |
    | a2 | b2 |

    ```swift
    let x = 1
    ```

    $$a^2 + b^2$$

    ***

    [^a]: The note body.
    """

    private static let red = "#FF0000"

    private static var probes: [Probe] {
        [
            // ── Page ──────────────────────────────────────────────────────
            .init("page.theme", .choice("dark"),
                  [.init(":root", "color-scheme", .exact("dark"))]),
            .init("page.background", .colour(red),
                  [.init("body", "background-color", .colour(red))]),
            .init("page.foreground", .colour(red),
                  [.init("body", "color", .colour(red))]),
            .init("page.measure", .number(60),
                  [.init("#content", "max-width", .rem(60))]),
            .init("page.padding", .number(5),
                  [.init("body", "padding-top", .rem(5))]),
            .init("page.align", .choice("justify"),
                  [.init("body", "text-align", .exact("justify"))]),
            .init("page.hyphenate", .flag(true),
                  [.init("body", "-webkit-hyphens", .exact("auto"))]),

            // ── Body text ─────────────────────────────────────────────────
            .init("body.font", .choice("Georgia"),
                  [.init("body", "font-family", .contains("Georgia"))]),
            .init("body.size", .number(24),
                  [.init("body", "font-size", .px(24))]),
            .init("body.lineHeight", .number(2.5),
                  [.init("body", "line-height", .px(40))]),
            .init("body.paragraphSpacing", .number(3),
                  [.init("#content p", "margin-bottom", .em(3))]),
            .init("body.indent", .number(4),
                  [.init("#content p", "text-indent", .em(4))]),
            .init("body.tracking", .number(0.2),
                  [.init("body", "letter-spacing", .em(0.2))]),

            // ── Headings ──────────────────────────────────────────────────
            .init("headings.font", .choice("Georgia"),
                  [.init("h2", "font-family", .contains("Georgia"))]),
            .init("headings.scale", .number(1.5),
                  [.init("h2", "font-size", .px(36))]),
            .init("headings.weight", .number(300),
                  [.init("h2", "font-weight", .number(300))]),
            .init("headings.colour", .colour(red),
                  [.init("h2", "color", .colour(red))]),
            .init("headings.spaceAbove", .number(4),
                  [.init("h2", "margin-top", .em(4))]),
            .init("headings.spaceBelow", .number(3),
                  [.init("h2", "margin-bottom", .em(3))]),
            .init("headings.lineHeight", .number(2),
                  [.init("h2", "line-height", .em(2))]),
            .init("headings.numbering", .flag(true),
                  [.init("h2", "content", .contains("counter(h2)"), pseudo: "::before"),
                   .init("h3", "content", .contains("counter(h3)"), pseudo: "::before"),
                   .init("h4", "content", .contains("counter(h4)"), pseudo: "::before")]),

            // ── Code ──────────────────────────────────────────────────────
            .init("code.font", .choice("Menlo"),
                  [.init("#content pre", "font-family", .contains("Menlo"))]),
            .init("code.size", .number(1.4),
                  [.init("#content p code", "font-size", .px(22.4))]),
            .init("code.inlineBackground", .colour(red),
                  [.init("#content p code", "background-color", .colour(red))]),
            .init("code.inlinePadding", .number(1),
                  [.init("#content p code", "padding-top", .em(1))]),
            .init("code.inlineRadius", .number(16),
                  [.init("#content p code", "border-top-left-radius", .px(16))]),
            .init("code.colour", .colour(red),
                  [.init("#content p code", "color", .colour(red))]),
            .init("code.blockBackground", .colour(red),
                  [.init("#content pre", "background-color", .colour(red))]),
            .init("code.blockBorder", .colour(red),
                  [.init("#content pre", "border-top-color", .colour(red)),
                   .init("#content pre", "border-top-width", .px(1)),
                   .init("#content pre", "border-top-style", .exact("solid"))]),
            .init("code.blockRadius", .number(24),
                  [.init("#content pre", "border-top-left-radius", .px(24))]),
            .init("code.blockPadding", .number(3),
                  [.init("#content pre", "padding-top", .em(3))]),
            .init("code.wrap", .choice("wrap"),
                  [.init("#content pre", "white-space", .exact("pre-wrap"))]),
            .init("code.tabWidth", .number(8),
                  [.init("#content pre", "tab-size", .number(8))]),

            // ── Lists ─────────────────────────────────────────────────────
            .init("lists.itemSpacing", .number(2),
                  [.init("#content ul:not(.tight) > li", "margin-top", .em(2))]),
            .init("lists.indent", .number(5),
                  [.init("#content ul:not(.tight)", "padding-left", .em(5))]),
            .init("lists.nestedSpacing", .number(2),
                  [.init("#content ol.tight > li", "margin-top", .em(2))]),
            .init("lists.markerStyle", .choice("square"),
                  [.init("#content ul:not(.tight)", "list-style-type", .exact("square"))]),
            .init("lists.markerColour", .colour(red),
                  [.init("#content ul:not(.tight) > li", "color", .colour(red), pseudo: "::marker")]),
            .init("lists.markerGap", .number(2),
                  [.init("li.task input", "margin-right", .em(2))]),
            // The declared width is asserted exactly, on the custom property
            // that carries it; the *used* width only that a border is drawn at
            // all, because 1.5px snaps to 1px on a 1x display (see `.atLeastPx`).
            // With the setting off the property is absent and `border: none`
            // computes to 0, so the pair still tells on from off.
            .init("lists.checkbox", .choice("square"),
                  [.init("li.task input", "-webkit-appearance", .exact("none")),
                   .init("li.task input", "width", .em(0.95)),
                   .init("li.task input", "--task-checkbox-border", .contains("1.5px solid")),
                   .init("li.task input", "border-top-width", .atLeastPx(1)),
                   .init("li.task input:checked", "content", .contains("✓"), pseudo: "::after")]),

            // ── Tables ────────────────────────────────────────────────────
            .init("tables.padX", .number(3),
                  [.init("#content td", "padding-left", .em(3))]),
            .init("tables.padY", .number(3),
                  [.init("#content td", "padding-top", .em(3))]),
            .init("tables.borders", .choice("none"),
                  [.init("#content td", "border-top-width", .px(0))]),
            .init("tables.borderWidth", .number(4),
                  [.init("#content td", "border-top-width", .px(4))]),
            .init("tables.borderColour", .colour(red),
                  [.init("#content td", "border-top-color", .colour(red))]),
            .init("tables.headerWeight", .number(300),
                  [.init("#content th", "font-weight", .number(300))]),
            .init("tables.headerBackground", .colour(red),
                  [.init("#content th", "background-color", .colour(red))]),
            .init("tables.headerUnderline", .choice("thick"),
                  [.init("#content th", "border-bottom-width", .px(3))]),
            .init("tables.zebra", .flag(true),
                  [.init("#content tbody tr:nth-child(even)", "background-color",
                         .not("rgba(0, 0, 0, 0)"))]),
            .init("tables.zebraColour", .colour(red),
                  [.init("#content tbody tr:nth-child(even)", "background-color", .colour(red))],
                  context: ["tables.zebra": .flag(true)]),
            .init("tables.size", .number(1.4),
                  [.init("#content table", "font-size", .px(22.4))]),
            .init("tables.overflow", .choice("wrap"),
                  [.init("#content table", "overflow-x", .exact("visible"))]),
            .init("tables.space", .number(4),
                  [.init("#content table", "margin-top", .em(4))]),

            // ── Blockquotes ───────────────────────────────────────────────
            .init("quotes.borderWidth", .number(12),
                  [.init("#content blockquote", "border-left-width", .px(12))]),
            .init("quotes.borderColour", .colour(red),
                  [.init("#content blockquote", "border-left-color", .colour(red))]),
            .init("quotes.padding", .number(4),
                  [.init("#content blockquote", "padding-left", .em(4))]),
            .init("quotes.indent", .number(4),
                  [.init("#content blockquote", "margin-left", .em(4))]),
            .init("quotes.italic", .flag(true),
                  [.init("#content blockquote", "font-style", .exact("italic"))]),
            .init("quotes.colour", .colour(red),
                  [.init("#content blockquote", "color", .colour(red))]),
            .init("quotes.background", .colour(red),
                  [.init("#content blockquote", "background-color", .colour(red))]),

            // ── Callouts ──────────────────────────────────────────────────
            .init("callouts.note", .colour(red),
                  [.init(".callout-note", "border-left-color", .colour(red))]),
            .init("callouts.tip", .colour(red),
                  [.init(".callout-tip", "border-left-color", .colour(red))]),
            .init("callouts.important", .colour(red),
                  [.init(".callout-important", "border-left-color", .colour(red))]),
            .init("callouts.warning", .colour(red),
                  [.init(".callout-warning", "border-left-color", .colour(red))]),
            .init("callouts.caution", .colour(red),
                  [.init(".callout-caution", "border-left-color", .colour(red))]),
            .init("callouts.icon", .flag(false),
                  [.init(".callout summary", "display", .exact("none"), pseudo: "::before")]),
            .init("callouts.radius", .number(24),
                  [.init(".callout", "border-top-left-radius", .px(24))]),
            .init("callouts.padding", .number(3),
                  [.init(".callout", "padding-top", .em(3))]),
            .init("callouts.titleWeight", .number(300),
                  [.init(".callout summary", "font-weight", .number(300))]),

            // ── Links ─────────────────────────────────────────────────────
            .init("links.colour", .colour(red),
                  [.init("#content a[href^=\"http\"]", "color", .colour(red))]),
            .init("links.hover", .colour(red),
                  [.init("a.mdv-hover", "color", .colour(red))]),
            .init("links.underline", .choice("always"),
                  [.init("#content a[href^=\"http\"]", "text-decoration-line", .exact("underline")),
                   .init("a.mdv-hover", "text-decoration-line", .exact("underline"))]),
            .init("links.external", .flag(true),
                  [.init("#content a[href^=\"http\"]", "content", .contains("↗"), pseudo: "::after")]),
            .init("links.wiki", .colour(red),
                  [.init(".wikilink:not(.broken)", "color", .colour(red))]),
            .init("links.broken", .colour(red),
                  [.init(".wikilink.broken", "color", .colour(red))]),

            // ── Images ────────────────────────────────────────────────────
            .init("images.maxWidth", .number(10),
                  [.init("p > img:only-child", "max-width", .exact("10%"))]),
            .init("images.align", .choice("center"),
                  [.init("p > img:only-child", "margin-left", .not("0px"))]),
            .init("images.radius", .number(32),
                  [.init("p > img:only-child", "border-top-left-radius", .px(32))]),
            .init("images.border", .colour(red),
                  [.init("p > img:only-child", "border-top-color", .colour(red)),
                   .init("p > img:only-child", "border-top-style", .exact("solid")),
                   .init("p > img:only-child", "border-top-width", .px(1))]),
            .init("images.shadow", .flag(true),
                  [.init("p > img:only-child", "box-shadow", .not("none"))]),

            // ── Maths ─────────────────────────────────────────────────────
            .init("maths.align", .choice("left"),
                  [.init(".math-display", "text-align", .exact("left"))]),
            .init("maths.size", .number(1.6),
                  [.init(".math-display", "font-size", .px(25.6))]),
            .init("maths.numbering", .flag(true),
                  [.init(".math-display", "display", .exact("block"), pseudo: "::after")]),
            .init("maths.space", .number(4),
                  [.init(".math-display", "margin-top", .em(4))]),

            // ── Footnotes ─────────────────────────────────────────────────
            // `symbols()` is the regression: an unsupported value inside var()
            // computed to `disc`, so the numbered notes became bullets.
            .init("footnotes.marker", .choice("symbol"),
                  [.init(".footnote-list", "list-style-type", .exact("mdv-footnote-symbols"))]),
            .init("footnotes.size", .number(1.2),
                  [.init("#footnotes", "font-size", .px(19.2))]),
            .init("footnotes.colour", .colour(red),
                  [.init("#footnotes", "color", .colour(red))]),
            .init("footnotes.separator", .flag(false),
                  [.init("#footnotes", "border-top-width", .px(0))]),
            .init("footnotes.backlinks", .flag(false),
                  [.init(".footnote-back", "display", .exact("none"))]),
            .init("footnotes.heading", .text("Endnotes"),
                  [.init("#footnotes", "content", .contains("Endnotes"), pseudo: "::before")]),
            .init("footnotes.marginWidth", .number(20),
                  [.init("#margin-notes", "width", .rem(20))],
                  footnotes: .margin),
            .init("footnotes.marginMinimum", .number(400),
                  [.init("#margin-notes", "width", .rem(13.5))],
                  footnotes: .margin),

            // ── Rules ─────────────────────────────────────────────────────
            .init("rules.thickness", .number(8),
                  [.init("#content hr", "border-top-width", .px(8))]),
            .init("rules.style", .choice("dashed"),
                  [.init("#content hr", "border-top-style", .exact("dashed"))]),
            .init("rules.colour", .colour(red),
                  [.init("#content hr", "border-top-color", .colour(red))]),
            .init("rules.spacing", .number(6),
                  [.init("#content hr", "margin-top", .em(6))]),
        ]
    }

    // MARK: - The page under test

    private static let defaults: [String: SettingValue] =
        Dictionary(uniqueKeysWithValues: SettingsCatalogue.all.map { ($0.key, $0.value) })

    /// A directory holding the image the fixture references. Without it the
    /// bridge marks the image `.unresolved`, and that rule's dashed border
    /// out-specifies the one Images → Border draws.
    private func documentDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mdviewer-style-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let png = Data(base64Encoded: """
        iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAAAHElEQVQ4jWNgGAWjYBSMglEwCkbBKB\
        gFo2AUAAAHrgABlxNKlgAAAABJRU5ErkJggg==
        """)!
        try png.write(to: directory.appendingPathComponent("pic.png"))
        return directory
    }

    private func page(
        _ footnotes: FootnotePlacement, width: CGFloat = 1200
    ) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let handler = PreviewSchemeHandler { PreviewPane.shell }
        handler.documentDirectory = try documentDirectory()
        Self.handlers.append(handler)
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 900),
                                configuration: configuration)
        webView.load(URLRequest(url: PreviewSchemeHandler.shellURL))
        var ready = false
        for _ in 0..<400 {
            if webView.isLoading == false,
               let flag = try? await webView.evaluateJavaScript(
                   "typeof window.mdv === 'object' && typeof katex === 'object'"),
               flag as? Bool == true { ready = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard ready else {
            Issue.record("preview shell did not finish loading")
            return webView
        }

        let blocks = MarkdownPipeline.render(Self.fixture).blocks
        let payload: [String: Any] = [
            "keys": blocks.map(\.key), "lines": blocks.map(\.line),
            "html": Dictionary(blocks.map { ($0.key, $0.html) }, uniquingKeysWith: { a, _ in a }),
            "footnoteMode": footnotes.rawValue, "documentSaved": true,
        ]
        _ = try await webView.callAsyncJavaScript(
            "return window.mdv.apply(payload);", arguments: ["payload": payload],
            contentWorld: .page)
        // Give the image a chance to load or fail; an `.unresolved` marker
        // arriving mid-probe would change the border under the test.
        try await Task.sleep(for: .milliseconds(120))
        _ = try await webView.callAsyncJavaScript(Self.prepare, contentWorld: .page)
        return webView
    }

    /// Two things `getComputedStyle` cannot reach on its own.
    ///
    /// `a:hover` has no computed style until a pointer is over the element, so
    /// every hover rule is *copied* onto a class that does — the real rule is
    /// left in force, and the copy carries the same `var()` chain, which is the
    /// thing under test.
    ///
    /// And every wiki-link is `.broken` today (§3.4 hard-codes `resolved:
    /// false`), so `.wikilink.broken` out-specifies `.wikilink` and the
    /// resolved colour has no element to land on. One link is un-broken here,
    /// which is exactly the element M6 will emit.
    private static let prepare = """
    const out = [];
    for (const sheet of document.styleSheets) {
      let rules;
      try { rules = sheet.cssRules; } catch (e) { continue; }
      for (const rule of rules) {
        if (rule.selectorText && rule.selectorText.includes(":hover")) {
          out.push(rule.cssText.split(":hover").join(".mdv-hover"));
        }
      }
    }
    if (out.length === 0) throw new Error("no :hover rules were readable");
    const style = document.createElement("style");
    style.textContent = out.join("\\n");
    document.head.appendChild(style);
    // Real links only: a wiki-link is an `a` with no href, and `a.mdv-hover`
    // out-specifies `.wikilink`, which would have hidden the wiki colour.
    for (const a of document.querySelectorAll("#content a[href]")) a.classList.add("mdv-hover");
    const wiki = document.querySelectorAll(".wikilink");
    if (wiki.length > 1) wiki[1].classList.remove("broken");
    return out.length;
    """

    private static let measure = """
    const failures = [];
    window.mdv.style(vars);
    const rootFont = parseFloat(getComputedStyle(document.documentElement).fontSize);
    for (const c of checks) {
      const el = document.querySelector(c.sel);
      if (!el) {
        failures.push({ where: c.sel + c.pseudo, prop: c.prop, got: "(no such element)",
                        want: String(c.arg) });
        continue;
      }
      const style = getComputedStyle(el, c.pseudo === "" ? null : c.pseudo);
      const got = style.getPropertyValue(c.prop);
      const font = parseFloat(style.fontSize);
      let ok = false;
      let want = String(c.arg);
      switch (c.kind) {
        case "exact":    ok = got === c.arg; break;
        case "not":      ok = got !== c.arg; want = "anything but " + c.arg; break;
        case "contains": ok = got.indexOf(c.arg) >= 0; want = "…" + c.arg + "…"; break;
        case "colour": {
          const n = parseInt(c.arg.slice(1), 16);
          want = "rgb(" + ((n >> 16) & 255) + ", " + ((n >> 8) & 255) + ", " + (n & 255) + ")";
          ok = got === want;
          break;
        }
        case "px":     want = c.arg + "px"; ok = Math.abs(parseFloat(got) - c.arg) < 0.06; break;
        case "atLeastPx": want = "at least " + c.arg + "px";
                       ok = parseFloat(got) >= c.arg - 0.001; break;
        case "em":     want = (c.arg * font) + "px (" + c.arg + "em)";
                       ok = Math.abs(parseFloat(got) - c.arg * font) < 0.06; break;
        case "rem":    want = (c.arg * rootFont) + "px (" + c.arg + "rem)";
                       ok = Math.abs(parseFloat(got) - c.arg * rootFont) < 0.06; break;
        case "number": ok = Math.abs(parseFloat(got) - c.arg) < 0.001; break;
      }
      if (!ok) failures.push({ where: c.sel + c.pseudo, prop: c.prop, got: got, want: want });
    }
    return failures;
    """

    private func measure(
        _ probe: Probe, on webView: WKWebView
    ) async throws -> [[String: String]] {
        var values = Self.defaults
        values[probe.key] = probe.value
        for (key, value) in probe.context { values[key] = value }
        let result = try await webView.callAsyncJavaScript(
            Self.measure,
            arguments: ["vars": SettingsCSS.variables(from: values),
                        "checks": probe.checks.map(\.payload)],
            contentWorld: .page)
        return (result as? [[String: String]]) ?? []
    }

    // MARK: - The tests

    /// The guard the two dictionary-level tests could not be: for every §8.3
    /// custom property, a non-default value is pushed over the bridge and the
    /// element that property is supposed to move is measured.
    @Test("Pushing a non-default value moves the element it names")
    func everyVariableMovesThePage() async throws {
        var byMode: [FootnotePlacement: [Probe]] = [:]
        for probe in Self.probes { byMode[probe.footnotes, default: []].append(probe) }

        for (mode, probes) in byMode {
            let webView = try await page(mode)
            for probe in probes {
                for failure in try await measure(probe, on: webView) {
                    Issue.record("""
                    \(probe.key) = \(probe.value): \
                    \(failure["where"] ?? "?") { \(failure["prop"] ?? "?") } \
                    is \(failure["got"] ?? "?"), expected \(failure["want"] ?? "?")
                    """)
                }
            }
        }
    }

    /// The table above is only a guard while it is complete: a setting added
    /// with no probe is a setting nothing checks.
    @Test("Every custom-property setting has a probe")
    func everyVariableIsProbed() {
        let probed = Set(Self.probes.map(\.key))
        let wanted = Set(SettingsCatalogue.all.compactMap { definition -> String? in
            guard case .variable = definition.effect else { return nil }
            return definition.key
        })
        #expect(wanted.subtracting(probed).isEmpty,
                "no page-level probe for \(wanted.subtracting(probed).sorted())")
        #expect(probed.subtracting(wanted).isEmpty,
                "probe for a setting that is not a custom property: \(probed.subtracting(wanted).sorted())")
    }

    // MARK: - The four regressions the M5 rewrite of base.css introduced

    /// `img { display: block }` put every badge of a badge row on its own line
    /// and broke a sentence containing an inline image across three — measured
    /// on this very fixture at 78 px against a 26 px line box. §3.4's renderer
    /// goes out of its way to keep an inline image inline; the stylesheet
    /// undid it.
    @Test("An image inside a sentence stays on the line")
    func inlineImageStaysInline() async throws {
        let webView = try await page(.endOfDocument)
        #expect(try await string(webView, "getComputedStyle(document.querySelector('#content p img')).display")
                == "inline")
        // …and an image that *is* the paragraph is still a block, so centring
        // has a box to centre.
        #expect(try await string(webView, "getComputedStyle(document.querySelector('p > img:only-child')).display")
                == "block")
        #expect(try await isTrue(webView, """
        (() => {
          const p = document.querySelector('#content p img').closest('p');
          const line = parseFloat(getComputedStyle(p).lineHeight);
          const rows = Math.round(p.getBoundingClientRect().height / line);
          return rows <= 2;
        })()
        """), "the paragraph should not have grown a line per image")
    }

    /// `a:hover { color: var(--link-hover, inherit) }` resolved to the body
    /// colour in the shipped configuration, so hovering any link drained it.
    @Test("A hovered link keeps its colour when no hover colour is set")
    func hoverKeepsTheLinkColour() async throws {
        let webView = try await page(.endOfDocument)
        _ = try await webView.callAsyncJavaScript(
            "window.mdv.style(vars); return true;",
            arguments: ["vars": SettingsCSS.variables(from: Self.defaults)],
            contentWorld: .page)
        let resting = try await string(
            webView, "getComputedStyle(document.querySelector('#content a[href^=\"http\"]')).color")
        let hovered = try await string(
            webView, "getComputedStyle(document.querySelector('a.mdv-hover')).color")
        let body = try await string(webView, "getComputedStyle(document.body).color")
        #expect(hovered == resting, "hover moved the colour off the link colour")
        #expect(hovered != body, "hover fell through to the body colour")
    }

    /// `li.task > p { margin-bottom: 0.35em }` existed at M4 and the rewrite
    /// dropped it, so every item of a loose task list gained the full paragraph
    /// spacing — about 0.65em each.
    @Test("A loose task list keeps its tighter paragraph spacing")
    func taskParagraphSpacing() async throws {
        let webView = try await page(.endOfDocument)
        _ = try await webView.callAsyncJavaScript(
            "window.mdv.style(vars); return true;",
            arguments: ["vars": SettingsCSS.variables(from: Self.defaults)],
            contentWorld: .page)
        #expect(try await isTrue(webView, """
        (() => {
          const p = document.querySelector('li.task > p');
          if (!p) return false;
          return Math.abs(parseFloat(getComputedStyle(p).marginBottom) - 5.6) < 0.1;
        })()
        """), "expected 0.35em (5.6px) under the M4 rendering")
    }

    // MARK: - Settings that only break in combination (§13)

    /// `prefers-color-scheme` reports the *system* appearance, so a forced page
    /// theme could not move the syntax stylesheet: light page, GitHub Dark
    /// code, measured at about 1.35:1. The resolution happens once, in Swift.
    @Test("A forced page theme carries the syntax stylesheet with it")
    func themeAndSyntaxThemeAgree() {
        var values = Self.defaults
        values["code.theme"] = .choice("auto")
        values["page.theme"] = .choice("light")
        #expect(SettingsCSS.syntaxSheet(from: values) == "github")
        values["page.theme"] = .choice("dark")
        #expect(SettingsCSS.syntaxSheet(from: values) == "github-dark")
        // Both following the system is the one case the media queries answer.
        values["page.theme"] = .choice("auto")
        #expect(SettingsCSS.syntaxSheet(from: values) == "auto")
        // An explicit syntax theme is never overridden by the page theme.
        values["code.theme"] = .choice("github")
        values["page.theme"] = .choice("dark")
        #expect(SettingsCSS.syntaxSheet(from: values) == "github")
    }

    @Test("The resolved syntax stylesheet is the one the page applies")
    func syntaxSheetReachesThePage() async throws {
        let webView = try await page(.endOfDocument)
        var values = Self.defaults
        values["page.theme"] = .choice("dark")
        _ = try await webView.callAsyncJavaScript(
            "window.mdv.style(vars); return window.mdv.syntaxTheme(name);",
            arguments: ["vars": SettingsCSS.variables(from: values),
                        "name": SettingsCSS.syntaxSheet(from: values)],
            contentWorld: .page)
        #expect(try await string(webView, "document.getElementById('hl-dark').media") == "all")
        #expect(try await string(webView, "document.getElementById('hl-light').media") == "not all")
        // GitHub Dark's keyword colour, against a page that is now dark.
        #expect(try await string(
            webView, "getComputedStyle(document.querySelector('pre .hljs-keyword')).color")
                == "rgb(255, 123, 114)")
        #expect(try await string(webView, "getComputedStyle(document.documentElement).colorScheme")
                == "dark")
    }

    /// Setting only Background left the text colour resolving against the
    /// *system* appearance: white on white on a dark Mac. One resolved theme
    /// settles both ends of the pair.
    @Test("A page background alone settles the appearance the text resolves in")
    func backgroundSettlesTheAppearance() async throws {
        let webView = try await page(.endOfDocument)
        for (background, scheme) in [("#FFFFFF", "light"), ("#101014", "dark")] {
            var values = Self.defaults
            values["page.background"] = .colour(background)
            _ = try await webView.callAsyncJavaScript(
                "window.mdv.style(vars); return true;",
                arguments: ["vars": SettingsCSS.variables(from: values)], contentWorld: .page)
            #expect(try await string(webView, "getComputedStyle(document.documentElement).colorScheme")
                    == scheme)
            let text = try await string(webView, "getComputedStyle(document.body).color")
            let onLight = Self.luminance(of: text).map { $0 < 0.5 } ?? false
            #expect(onLight == (scheme == "light"),
                    "text was \(text) on a \(scheme) page")
        }
    }

    /// The gutter is one row per *logical* line while the code column was
    /// allowed to wrap, so every wrapped row shifted the numbering by one for
    /// the rest of the block — measured two rows adrift on a four-line block.
    @Test("Line numbers and soft wrap cannot desynchronise the gutter")
    func lineNumbersOutrankWrap() async throws {
        let webView = try await page(.endOfDocument)
        let long = String(repeating: "let someRatherLongIdentifier = 1; ", count: 6)
        let source = "```swift\n\(long)\nlet b = 2\nlet c = 3\n```\n"
        try await apply(source, to: webView, options: RenderOptions(lineNumbers: true))
        var values = Self.defaults
        values["code.wrap"] = .choice("wrap")
        _ = try await webView.callAsyncJavaScript(
            "window.mdv.style(vars); return true;",
            arguments: ["vars": SettingsCSS.variables(from: values)], contentWorld: .page)

        #expect(try await string(
            webView, "getComputedStyle(document.querySelector('pre.line-numbers > code')).whiteSpace")
                == "pre")
        #expect(try await isTrue(webView, """
        (() => {
          const pre = document.querySelector('pre.line-numbers');
          const gutter = pre.querySelector('.mdv-gutter');
          const code = pre.querySelector('code');
          return Math.abs(gutter.getBoundingClientRect().height
                          - code.getBoundingClientRect().height) < 2;
        })()
        """), "the gutter and the code have to be the same number of rows tall")
    }

    /// Marker style and placement touch the same notes. The style moves the
    /// end-of-document list, and the other two modes label each note with the
    /// numeral its citation carries — which is what the setting's note says,
    /// and what keeps a citation matchable to its note in every mode.
    @Test("Footnote marker style and placement stay consistent")
    func markerStyleAcrossPlacements() async throws {
        var values = Self.defaults
        values["footnotes.marker"] = .choice("letter")

        let endOfDocument = try await page(.endOfDocument)
        _ = try await endOfDocument.callAsyncJavaScript(
            "window.mdv.style(vars); return true;",
            arguments: ["vars": SettingsCSS.variables(from: values)], contentWorld: .page)
        #expect(try await string(
            endOfDocument, "getComputedStyle(document.querySelector('.footnote-list')).listStyleType")
                == "lower-alpha")

        let afterBlock = try await page(.afterBlock)
        _ = try await afterBlock.callAsyncJavaScript(
            "window.mdv.style(vars); return true;",
            arguments: ["vars": SettingsCSS.variables(from: values)], contentWorld: .page)
        #expect(try await string(
            afterBlock, "document.querySelector('#content aside.footnote').dataset.footnoteNumber")
                == "1")
        #expect(try await string(
            afterBlock, "document.querySelector('.footnote-ref a').textContent") == "1")
    }

    /// The header underline has to reproduce the grid exactly when it is left
    /// on Follow, including the case where the grid draws nothing at all.
    @Test("Header underline follows the table's borders unless it is told not to")
    func headerUnderlineFollowsBorders() async throws {
        let webView = try await page(.endOfDocument)
        for (borders, underline, width) in [("grid", "follow", 1.0), ("none", "follow", 0.0),
                                            ("horizontal", "follow", 1.0), ("none", "thick", 3.0)] {
            var values = Self.defaults
            values["tables.borders"] = .choice(borders)
            values["tables.headerUnderline"] = .choice(underline)
            _ = try await webView.callAsyncJavaScript(
                "window.mdv.style(vars); return true;",
                arguments: ["vars": SettingsCSS.variables(from: values)], contentWorld: .page)
            let got = try await string(
                webView, "getComputedStyle(document.querySelector('#content th')).borderBottomWidth")
            #expect(got == "\(SettingsCSS.format(width))px",
                    "borders=\(borders) underline=\(underline)")
        }
    }

    // MARK: - Helpers

    private func string(_ webView: WKWebView, _ js: String) async throws -> String {
        let value = try await webView.evaluateJavaScript(js)
        return (value as? String) ?? String(describing: value ?? "")
    }

    private func isTrue(_ webView: WKWebView, _ js: String) async throws -> Bool {
        let answer = try await string(webView, js)
        return answer == "1" || answer == "true"
    }

    private func apply(
        _ source: String, to webView: WKWebView, options: RenderOptions = RenderOptions()
    ) async throws {
        let blocks = MarkdownPipeline.render(source, options: options).blocks
        let payload: [String: Any] = [
            "keys": blocks.map(\.key), "lines": blocks.map(\.line),
            "html": Dictionary(blocks.map { ($0.key, $0.html) }, uniquingKeysWith: { a, _ in a }),
            "footnoteMode": FootnotePlacement.endOfDocument.rawValue, "documentSaved": true,
        ]
        _ = try await webView.callAsyncJavaScript(
            "return window.mdv.apply(payload);", arguments: ["payload": payload],
            contentWorld: .page)
    }

    /// `rgb(r, g, b)` as the engine reports it, back to a light-or-dark answer.
    private static func luminance(of colour: String) -> Double? {
        let numbers = colour.split(whereSeparator: { !"0123456789.".contains($0) })
            .compactMap { Double($0) }
        guard numbers.count >= 3 else { return nil }
        return (0.2126 * numbers[0] + 0.7152 * numbers[1] + 0.0722 * numbers[2]) / 255
    }

    /// `symbols()` computed to `disc`, so the failure was invisible in the
    /// computed value alone — a named counter style has to actually exist.
    @Test("The footnote symbol markers come from a counter style that exists")
    func footnoteCounterStyleIsDeclared() async throws {
        let webView = try await page(.endOfDocument)
        let found = try await webView.evaluateJavaScript("""
        (() => {
          for (const sheet of document.styleSheets) {
            let rules; try { rules = sheet.cssRules; } catch (e) { continue; }
            for (const rule of rules) {
              if (rule.name === "mdv-footnote-symbols") return rule.symbols;
            }
          }
          return "";
        })()
        """) as? String
        #expect(found?.contains("*") == true, "the counter style is missing: \(found ?? "nil")")
    }
}
