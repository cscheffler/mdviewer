import AppKit
import Testing
import WebKit
@testable import AppCore

/// §11's appearance and accessibility promises, measured rather than searched
/// for.
///
/// The previous version of this suite asserted `css.contains("@media
/// (prefers-contrast: more)")` and never computed a ratio. It was green while
/// that block *lowered* the contrast of every syntax token in a fenced code
/// block, because raising `--sunken` — a background — moves the surface toward
/// the text. A string search cannot see a colour; only the engine the preview
/// runs in can, so everything below loads the shipped stylesheet into a real
/// `WKWebView` and reads `getComputedStyle`.
@MainActor
@Suite("Appearance and accessibility (§11)")
struct AppearanceTests {
    // MARK: - The source pane

    /// Resolved against a named appearance rather than the machine's, so
    /// nothing here depends on how the Mac running the tests is set up.
    private func resolve(_ colour: NSColor, _ name: NSAppearance.Name) -> NSColor {
        var out = colour
        NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
            out = colour.usingColorSpace(.sRGB) ?? colour
        }
        return out
    }

    /// Contrast against the background the token is drawn on, composited —
    /// a semi-transparent colour measures 21:1 unflattened and means nothing.
    private func contrast(_ colour: NSColor, on background: NSColor) -> Double {
        func luminance(_ raw: NSColor) -> Double {
            let flat = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
                .blended(withFraction: 1, of: raw) ?? raw
            guard let c = flat.usingColorSpace(.sRGB) else { return 0 }
            func channel(_ v: CGFloat) -> Double {
                let v = Double(v)
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(c.redComponent)
                 + 0.7152 * channel(c.greenComponent)
                 + 0.0722 * channel(c.blueComponent)
        }
        let a = luminance(colour), b = luminance(background)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Every colour §5.1 draws *text* in, taken from the palette itself.
    ///
    /// It used to be four re-typed RGB literals — heading, link, code, quote —
    /// so a change to any of the eighteen real entries could not be noticed,
    /// and the test's own title said "every token". `codeBack` and `hardBreak`
    /// are left out on purpose: they are backgrounds, and `heighten` is a fixed
    /// point on an unsaturated one, so "moves further from the background" is
    /// not a property they can have.
    private var palette: [(String, NSColor)] {
        [("heading", SourceTheme.heading), ("marker", SourceTheme.marker),
         ("code", SourceTheme.code), ("link", SourceTheme.link),
         ("wiki", SourceTheme.wiki), ("list", SourceTheme.list),
         ("quote", SourceTheme.quote), ("maths", SourceTheme.maths),
         ("footnote", SourceTheme.footnote), ("taskDone", SourceTheme.taskDone),
         ("typographyMark", SourceTheme.typographyMark)]
            + CalloutKind.allCases.map { ("callout \($0.rawValue)", SourceTheme.accent($0)) }
    }

    /// §11: Increase Contrast is honoured. Asserted as a property of the
    /// transform, over the real palette, rather than by flipping a system-wide
    /// setting on the machine running the tests.
    @Test("Raising contrast moves every token away from its background")
    func heightenIncreasesContrast() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let onDark = appearance == .darkAqua
            let background = resolve(.textBackgroundColor, appearance)
            for (name, colour) in palette {
                let base = resolve(colour, appearance)
                let plain = contrast(base, on: background)
                let raised = contrast(SourceTheme.heighten(base, onDark: onDark), on: background)
                let moved = "\(name) in \(appearance.rawValue): "
                    + "\(String(format: "%.2f", plain)) → \(String(format: "%.2f", raised))"
                #expect(raised > plain, "got no further from the background — \(moved)")
            }
        }
    }

    /// The wiring, which is what nothing covered.
    ///
    /// `heighten` was tested; `SourceTheme.dynamic`'s decision to *call* it was
    /// not, because the only route to that branch was a machine-wide setting a
    /// test must not touch. Deleting the guard outright left all 430 tests
    /// green and `heighten` dead code. With the flag behind a hook the branch
    /// is reachable, and this asserts the palette itself moves — not the
    /// transform in isolation.
    @Test("Increase Contrast reaches the palette, not just the transform")
    func increaseContrastReachesThePalette() {
        let real = SourceTheme.shouldHeighten
        defer { SourceTheme.shouldHeighten = real }

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let background = resolve(.textBackgroundColor, appearance)
            for (name, colour) in palette {
                SourceTheme.shouldHeighten = { false }
                let plain = contrast(resolve(colour, appearance), on: background)
                SourceTheme.shouldHeighten = { true }
                let raised = contrast(resolve(colour, appearance), on: background)
                let where_ = "\(name) in \(appearance.rawValue) "
                    + "(\(String(format: "%.2f", plain)):1)"
                #expect(raised > plain,
                        "Increase Contrast does not reach \(where_) — the guard is not wired up")
            }
        }
    }

    /// Raising contrast must not *collapse* two tokens onto one colour —
    /// §5.1's distinctions are the whole point of the palette.
    ///
    /// The count of distinct colours is the invariant, not the count of
    /// entries: the palette deliberately shares a colour across contexts
    /// (a wiki-link and an `[!IMPORTANT]` accent are the same purple, a
    /// checked task and a `[!TIP]` the same green), and those were never
    /// distinct to begin with. Asserted in both appearances — the old version
    /// compared heading against link on light only, where they start furthest
    /// apart; on dark the two blues are much closer and `heighten`'s
    /// `saturation * 0.75` narrows the gap further.
    @Test("Raised colours stay distinguishable from each other")
    func heightenKeepsHues() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let onDark = appearance == .darkAqua
            let base = palette.map { resolve($0.1, appearance) }
            let raised = base.map { SourceTheme.heighten($0, onDark: onDark) }
            func distinct(_ colours: [NSColor]) -> Int {
                Set(colours.map { $0.usingColorSpace(.sRGB)!.description }).count
            }
            #expect(distinct(raised) == distinct(base),
                    "Increase Contrast collapses two §5.1 colours onto one in \(appearance.rawValue)")
        }
    }

    // MARK: - The preview, in the engine that draws it

    /// One of everything §11 promises something about. Written out here rather
    /// than rendered from markdown so the elements under test are named and
    /// stable; the *stylesheet* is the shipped one either way.
    private static let markup = """
    <div id="content">
    <p id="prose">Body prose, for reference.</p>
    <div class="callout callout-note"><details open><summary>Note</summary><p>b</p></details></div>
    <div class="callout callout-tip"><details open><summary>Tip</summary><p>b</p></details></div>
    <div class="callout callout-important"><details open><summary>Important</summary><p>b</p></details></div>
    <div class="callout callout-warning"><details open><summary>Warning</summary><p>b</p></details></div>
    <div class="callout callout-caution"><details open><summary>Caution</summary><p>b</p></details></div>
    <p><a class="wikilink broken" href="#">broken wiki-link</a>
       <a href="https://example.com">a resolved link</a></p>
    <p><span class="math-error">\\\\badcommand</span></p>
    <p><img class="unresolved" src="nothing.png" alt="missing"></p>
    <pre class="line-numbers"><span class="mdv-gutter">1
    2</span><code class="hljs language-swift"><span class="hljs-keyword">let</span> \
    <span class="hljs-title">name</span> = <span class="hljs-string">"x"</span> \
    <span class="hljs-comment">// note</span> <span class="hljs-number">1</span> \
    <span class="hljs-built_in">print</span></code></pre>
    <table><thead><tr><th id="head">Header</th></tr></thead><tbody><tr><td>cell</td></tr></tbody></table>
    <div id="front-matter"><dl><dt>title</dt><dd>value</dd></dl></div>
    <blockquote><p>quoted</p></blockquote>
    <aside class="footnote" data-footnote-number="1"><p>a note</p></aside>
    <figure><img src="data:image/gif;base64,R0lGODlhAQABAAAAACw="><figcaption>caption</figcaption></figure>
    <p><code id="inline-code">inline code</code></p>
    <div class="math-display">$$</div>
    </div>
    <p id="placeholder">Nothing to preview yet.</p>
    """

    /// Selector per name. `::after` targets carry a third element.
    private static let targets: [[String]] = [
        ["prose", "#prose"],
        ["callout note", ".callout-note summary"],
        ["callout tip", ".callout-tip summary"],
        ["callout important", ".callout-important summary"],
        ["callout warning", ".callout-warning summary"],
        ["callout caution", ".callout-caution summary"],
        ["broken wiki-link", ".wikilink.broken"],
        ["link", "#content a[href^=https]"],
        ["maths error", ".math-error"],
        ["line-number gutter", ".mdv-gutter"],
        ["placeholder", "#placeholder"],
        ["front matter key", "#front-matter dt"],
        ["blockquote", "#content blockquote p"],
        ["footnote", "aside.footnote p"],
        ["figure caption", "figcaption"],
        ["unresolved image", "img.unresolved"],
        ["inline code", "#inline-code"],
        ["table header", "#head"],
        ["degraded footnotes notice", "#content", "::after"],
        // highlight.js's own theme, on our surface. Excluded from the AA floor
        // below — the colours are vendored, and what this project owns is the
        // surface they are painted on — but not from the Increase Contrast
        // comparison, which is exactly where that surface went wrong.
        ["hljs body", "#content pre code"],
        ["hljs keyword", ".hljs-keyword"],
        ["hljs title", ".hljs-title"],
        ["hljs string", ".hljs-string"],
        ["hljs comment", ".hljs-comment"],
        ["hljs number", ".hljs-number"],
        ["hljs built-in", ".hljs-built_in"],
    ]

    private static let vendored = Set([
        "hljs body", "hljs keyword", "hljs title", "hljs string",
        "hljs comment", "hljs number", "hljs built-in",
    ])

    /// Composited contrast for every target, read out of the page.
    ///
    /// The backdrop is built by walking the ancestors and compositing each
    /// non-transparent background over the canvas — the callout tints are
    /// `color-mix(… 7%, transparent)`, so measuring a title against `white`
    /// would be measuring a surface that is not there. `background: Canvas`
    /// on a probe element is how the canvas colour itself is obtained, since
    /// the body is deliberately transparent (§8.3).
    private static let measure = """
    function parse(c) {
      if (!c || c === 'transparent') return { r: 0, g: 0, b: 0, a: 0 };
      let m = c.match(/rgba?\\(([^)]+)\\)/);
      if (m) {
        const p = m[1].split(/[\\s,\\/]+/).filter(x => x.length).map(parseFloat);
        return { r: p[0], g: p[1], b: p[2], a: p.length > 3 ? p[3] : 1 };
      }
      m = c.match(/color\\(srgb\\s+([^)]+)\\)/);
      if (m) {
        const p = m[1].split(/[\\s,\\/]+/).filter(x => x.length).map(parseFloat);
        return { r: p[0] * 255, g: p[1] * 255, b: p[2] * 255, a: p.length > 3 ? p[3] : 1 };
      }
      throw new Error('unparsed colour: ' + c);
    }
    const probe = document.createElement('div');
    probe.style.cssText = 'position:fixed;background:Canvas;width:1px;height:1px';
    document.body.appendChild(probe);
    const canvas = parse(getComputedStyle(probe).backgroundColor);
    function over(fg, bg) {
      return { r: fg.r * fg.a + bg.r * (1 - fg.a), g: fg.g * fg.a + bg.g * (1 - fg.a),
               b: fg.b * fg.a + bg.b * (1 - fg.a), a: 1 };
    }
    function backdrop(el) {
      const stack = [];
      for (let n = el; n && n.nodeType === 1; n = n.parentElement) {
        const c = parse(getComputedStyle(n).backgroundColor);
        if (c.a > 0) stack.push(c);
      }
      let out = { r: canvas.r, g: canvas.g, b: canvas.b, a: 1 };
      for (let i = stack.length - 1; i >= 0; i--) out = over(stack[i], out);
      return out;
    }
    function lum(c) {
      const f = v => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); };
      return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b);
    }
    const out = {};
    for (const t of targets) {
      const el = document.querySelector(t[1]);
      if (!el) throw new Error('no element for ' + t[0] + ' (' + t[1] + ')');
      const style = getComputedStyle(el, t.length > 2 ? t[2] : null);
      let fg = parse(style.color);
      const opacity = parseFloat(style.opacity);
      if (opacity < 1) fg = { r: fg.r, g: fg.g, b: fg.b, a: fg.a * opacity };
      const bg = backdrop(el);
      const flat = over(fg, bg);
      const x = lum(flat), y = lum(bg);
      out[t[0]] = (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05);
    }
    return out;
    """

    /// The shipped stylesheet, in a page, under a named appearance.
    ///
    /// `forcing` rewrites a media query to `@media screen` in the *copy* of
    /// `base.css` the page loads, so a block that only applies under a system
    /// setting can be measured without changing the machine's settings — the
    /// same trick `ExportTests` uses for `@media print`.
    private func page(
        _ appearance: NSAppearance.Name, forcing query: String? = nil
    ) async throws -> WKWebView {
        let resources = try #require(Bundle.module.resourceURL)
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mdv-appearance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: resources, to: root.appendingPathComponent("res"))
        let sheet = root.appendingPathComponent("res/preview/base.css")
        if let query {
            let css = try String(contentsOf: sheet, encoding: .utf8)
            #expect(css.contains(query), "\(query) is not in base.css any more")
            try css.replacingOccurrences(of: query, with: "@media screen")
                .write(to: sheet, atomically: true, encoding: .utf8)
        }
        let html = """
        <!doctype html><html><head><meta charset="utf-8">
        <link rel="stylesheet" href="res/katex/katex.min.css">
        <link rel="stylesheet" href="res/highlight/github-light.css" media="(prefers-color-scheme: light)">
        <link rel="stylesheet" href="res/highlight/github-dark.css" media="(prefers-color-scheme: dark)">
        <link rel="stylesheet" href="res/preview/base.css">
        </head><body data-footnote-degraded="1">\(Self.markup)</body></html>
        """
        let index = root.appendingPathComponent("index.html")
        try html.write(to: index, atomically: true, encoding: .utf8)

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 1400))
        webView.appearance = NSAppearance(named: appearance)
        webView.loadFileURL(index, allowingReadAccessTo: root)
        for _ in 0..<400 {
            if !webView.isLoading,
               let ready = try? await webView.evaluateJavaScript(
                   "document.readyState === 'complete'"), ready as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        return webView
    }

    private func ratios(_ webView: WKWebView) async throws -> [String: Double] {
        let raw = try await webView.callAsyncJavaScript(
            Self.measure, arguments: ["targets": Self.targets], contentWorld: .page)
        return try #require(raw as? [String: Double])
    }

    /// §11's floor for the preview. The callout titles are 16px/600 — below
    /// WCAG's large-text threshold — so 4.5:1 applies to all of it.
    ///
    /// This is what the old string search could not see. Measured at HEAD
    /// before the fix: all five callout titles failed in dark (caution 2.66),
    /// three failed in light (warning 2.91), the error red was 2.85 in dark,
    /// the line-number gutter 2.80 in light and the placeholder 3.36.
    @Test("Every colour the preview draws text in clears 4.5:1",
          arguments: [NSAppearance.Name.aqua, .darkAqua])
    func previewTextClearsAA(_ appearance: NSAppearance.Name) async throws {
        let measured = try await ratios(try await page(appearance))
        for (name, ratio) in measured.sorted(by: { $0.key < $1.key })
        where !Self.vendored.contains(name) {
            #expect(ratio >= 4.5,
                    "\(name) is \(String(format: "%.2f", ratio)):1 in \(appearance.rawValue)")
        }
    }

    /// §11: Increase Contrast is honoured — which means *raised*, in every
    /// direction, and this is the assertion that did not exist.
    ///
    /// The block used to lift `--sunken` from 6% to 14% of `currentColor`.
    /// `--sunken` is the background of `code`, `pre`, `th`, `img.unresolved`
    /// and `#front-matter`, and `pre code.hljs { background: none }` strips
    /// highlight.js's own panel, so every syntax token paints straight onto it:
    /// mixing more text colour into the surface moved it *toward* the text.
    /// Measured in dark, before the fix: `.hljs-keyword` 5.58 → 4.27 and
    /// `.hljs-title` 7.22 → 5.54, both crossing from passing AA to failing, for
    /// a reader who turned the setting on in order to read code.
    @Test("Increase Contrast never lowers a preview ratio",
          arguments: [NSAppearance.Name.aqua, .darkAqua])
    func increaseContrastNeverLowersIt(_ appearance: NSAppearance.Name) async throws {
        let off = try await ratios(try await page(appearance))
        let on = try await ratios(
            try await page(appearance, forcing: "@media (prefers-contrast: more)"))
        for (name, before) in off.sorted(by: { $0.key < $1.key }) {
            let after = try #require(on[name])
            // 1% of slack: `color-mix` rounds to 8-bit channels, so a value the
            // block does not touch can still differ in the last digit.
            let fall = "\(name) fell from \(String(format: "%.2f", before)) to "
                + "\(String(format: "%.2f", after)):1 in \(appearance.rawValue)"
            #expect(after >= before * 0.99, "Increase Contrast made it worse — \(fall)")
        }
    }

    /// §11: Reduce Motion. Measured on the property the setting exists to
    /// stop — the callout marker's rotation — rather than by finding the media
    /// query in the file, which says nothing about what is inside it.
    @Test("Reduce Motion stops the callout marker animating")
    func reduceMotionStopsTheTransition() async throws {
        func duration(_ webView: WKWebView) async throws -> String {
            let value = try await webView.callAsyncJavaScript(
                "return getComputedStyle(document.querySelector('.callout summary'), '::before')"
                + ".transitionDuration;", arguments: [:], contentWorld: .page)
            return (value as? String) ?? ""
        }
        #expect(try await duration(try await page(.aqua)) == "0.12s")
        #expect(try await duration(
            try await page(.aqua, forcing: "@media (prefers-reduced-motion: reduce)")) == "0s")
    }

    // MARK: - What VoiceOver is told

    /// §11 leans on "the editor is a standard `NSTextView`, so VoiceOver …
    /// work[s] without special handling". That is true of the *text*; it says
    /// nothing about the chrome around it, and a `grep` for any accessibility
    /// modifier over the whole of `Sources/` returned zero hits at HEAD — in
    /// the milestone billed as the accessibility sweep.
    ///
    /// These pin the strings. That the modifiers are *attached* was checked in
    /// the running app's accessibility tree, which is the only place it can be.
    @Test("The typography toolbar button says what it is")
    func typographyButtonIsNamed() {
        // The visible label is the bare count, so the accessible name was "0" /
        // "3" — a number, for the control that rewrites every suggestion.
        #expect(TypographyToolbarItem.accessibilityName(count: 1) == "1 typography suggestion")
        #expect(TypographyToolbarItem.accessibilityName(count: 3) == "3 typography suggestions")
        #expect(TypographyToolbarItem.accessibilityName(count: 0) == "0 typography suggestions")
    }

    /// Every signal a tab carries is drawn: a dot for unsaved, a strikethrough
    /// for a file that is gone, a tint for selected. None of it is text.
    @Test("A tab says what its dot and strikethrough mean")
    func tabsSayWhatTheyShow() {
        #expect(TabAccessibility.label(title: "Notes", fileName: "Notes",
                                       isDirty: false, isDetached: false) == "Notes")
        // §3.4: the visible title can come from front matter, so the file name
        // has to be said as well when the two differ.
        #expect(TabAccessibility.label(title: "A Long Title", fileName: "notes.md",
                                       isDirty: true, isDetached: false)
                == "A Long Title, notes.md, unsaved changes")
        #expect(TabAccessibility.label(title: "Notes", fileName: "Notes",
                                       isDirty: false, isDetached: true)
                == "Notes, file missing")
        #expect(TabAccessibility.closeLabel(title: "Notes") == "Close Notes")
    }

    /// §11: nothing in the preview scrolls the document sideways. Each of the
    /// three wide things gets its own scroll box, and prose breaks instead —
    /// asked of the page, not of the stylesheet's text.
    @Test("Wide content scrolls in its own box, never the page")
    func nothingScrollsThePage() async throws {
        let webView = try await page(.aqua)
        let value = try await webView.callAsyncJavaScript("""
        const out = {};
        for (const [name, sel] of [["pre", "#content pre"], ["table", "#content table"],
                                   ["maths", "#content .math-display"]]) {
          out[name] = getComputedStyle(document.querySelector(sel)).overflowX;
        }
        out.prose = getComputedStyle(document.body).overflowWrap;
        return out;
        """, arguments: [:], contentWorld: .page)
        let styles = try #require(value as? [String: String])
        for block in ["pre", "table", "maths"] {
            #expect(styles[block] == "auto", "\(block) has no scroll box of its own")
        }
        #expect(styles["prose"] == "break-word", "prose must break, not scroll")
    }
}
