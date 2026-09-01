import Foundation

/// Every setting §8.3–8.5 names, in one table.
///
/// Data rather than a struct of properties, for two reasons. §8.1 stores
/// per-document overrides *sparsely* — only the keys actually overridden — and
/// a struct cannot express "this key is absent". And §8.2's window is one row
/// per setting with the same override-and-revert affordance on each, so a
/// table means one row renderer instead of eighty.
public enum SettingsCatalogue {
    public static let all: [SettingDefinition] = page + body + headings + code
        + lists + tables + quotes + callouts + links + images + maths + footnotes
        + rules + typography + editor + application

    public static let byKey: [String: SettingDefinition] =
        Dictionary(uniqueKeysWithValues: all.map { ($0.key, $0) })

    public static func definitions(in group: SettingGroup) -> [SettingDefinition] {
        all.filter { $0.group == group }
    }

    /// The curated typeface list (§8.3). Each name maps to a vetted stack
    /// ending in a generic family, because a bare family name exports a stack
    /// no other machine can satisfy.
    public static let fontStacks: [String: String] = [
        "System Sans": "-apple-system, BlinkMacSystemFont, \"SF Pro Text\", system-ui, sans-serif",
        "System Serif": "\"New York\", ui-serif, Georgia, \"Times New Roman\", serif",
        "System Mono": "ui-monospace, SFMono-Regular, \"SF Mono\", Menlo, monospace",
        "Helvetica": "\"Helvetica Neue\", Helvetica, Arial, sans-serif",
        "Georgia": "Georgia, \"Times New Roman\", serif",
        "Palatino": "\"Palatino\", \"Palatino Linotype\", Georgia, serif",
        "Menlo": "Menlo, Monaco, Consolas, monospace",
        "Monaco": "Monaco, Menlo, Consolas, monospace",
        "Courier": "\"Courier New\", Courier, monospace",
    ]
    public static let fontChoices = fontStacks.keys.sorted()

    /// The fixed-pitch subset. §5 keeps the source pane a monospace grid and
    /// `EditorSettings.font` silently discards anything else, so offering the
    /// proportional faces there was an *enabled* control that does nothing —
    /// the one thing §8's own principle rules out. Code in the preview is
    /// monospaced for the same reason (§8.3 calls it "monospace typeface").
    public static let monoFontChoices =
        fontStacks.filter { $0.value.hasSuffix("monospace") }.keys.sorted()

    /// Resolves a typeface choice to the stack that ships in the CSS and the
    /// export; anything not in the curated list is passed through as typed.
    public static func stack(for choice: String) -> String {
        fontStacks[choice] ?? choice
    }

    // Every `note:` and `unavailable:` below is rendered **verbatim** in the
    // Settings window, as the row's subtitle, and read aloud by VoiceOver. They
    // are the only explanatory text in that window, and they were written for
    // the spec's author: Settings opened on Page, whose first row read "Front
    // Matter — Changes the DOM (§4.3)", and the control BRIEF.md names most
    // explicitly was subtitled "Moves elements between parents (§3.5)". Eight
    // of sixteen panes carried something like it.
    //
    // So: a sentence for the person using the app, naming what they will see
    // happen. Spec cross-references belong in comments like this one.

    // MARK: - §8.3 Rendering

    static let page: [SettingDefinition] = [
        .init("page.theme", .page, "Theme", .choice("auto"), .variable("theme"),
              choices: ["auto", "light", "dark"]),
        .init("page.background", .page, "Background", .colour(""), .variable("page-background"),
              note: "Empty follows the appearance. A colour set here settles it, "
                  + "so unset text stays legible against it."),
        .init("page.foreground", .page, "Text Colour", .colour(""), .variable("page-foreground")),
        .init("page.measure", .page, "Content Width", .number(42), .variable("measure", unit: "rem"),
              range: 20...120),
        .init("page.padding", .page, "Page Padding", .number(2), .variable("page-padding", unit: "rem"),
              range: 0...8),
        .init("page.align", .page, "Text Alignment", .choice("left"), .variable("text-align"),
              choices: ["left", "justify"]),
        .init("page.hyphenate", .page, "Hyphenation", .flag(false), .variable("hyphens")),
        .init("page.frontMatter", .page, "Front Matter", .choice("hidden"), .structural,
              choices: ["hidden", "metadata"],
              // §4.3 structural.
              note: "Shows a document's `---` header as a small table of its keys, "
                  + "instead of hiding it."),
    ]

    static let body: [SettingDefinition] = [
        .init("body.font", .body, "Typeface", .choice("System Sans"), .variable("body-font"),
              choices: fontChoices, freeText: true),
        .init("body.size", .body, "Base Size", .number(16), .variable("base-size", unit: "px"),
              range: 9...32),
        .init("body.lineHeight", .body, "Line Height", .number(1.65), .variable("line-height"),
              range: 1...2.5),
        .init("body.paragraphSpacing", .body, "Paragraph Spacing", .number(1),
              .variable("paragraph-spacing", unit: "em"), range: 0...3),
        .init("body.indent", .body, "First-line Indent", .number(0),
              .variable("paragraph-indent", unit: "em"), range: 0...4),
        .init("body.tracking", .body, "Letter Spacing", .number(0),
              .variable("letter-spacing", unit: "em"), range: -0.05...0.2),
    ]

    static let headings: [SettingDefinition] = [
        .init("headings.font", .headings, "Typeface", .choice("System Sans"),
              .variable("heading-font"), choices: fontChoices + ["Inherit"], freeText: true),
        .init("headings.scale", .headings, "Scale Ratio", .number(1.25),
              .variable("heading-scale"), range: 1...1.8),
        .init("headings.weight", .headings, "Weight", .number(600), .variable("heading-weight"),
              range: 300...900),
        .init("headings.colour", .headings, "Colour", .colour(""), .variable("heading-colour")),
        .init("headings.spaceAbove", .headings, "Space Above", .number(1.8),
              .variable("heading-space-above", unit: "em"), range: 0...4),
        .init("headings.spaceBelow", .headings, "Space Below", .number(0.6),
              .variable("heading-space-below", unit: "em"), range: 0...3),
        .init("headings.lineHeight", .headings, "Line Height", .number(1.25),
              .variable("heading-line-height"), range: 0.9...2),
        .init("headings.numbering", .headings, "Section Numbering", .flag(false),
              .variable("heading-numbering"),
              note: "Numbers H2–H4 as 1, 1.1, 1.1.1. H1 is the title; H5–H6 sit at body size."),
    ]

    static let code: [SettingDefinition] = [
        .init("code.font", .code, "Monospace Typeface", .choice("System Mono"),
              .variable("mono-font"), choices: monoFontChoices, freeText: true),
        .init("code.size", .code, "Size", .number(0.85), .variable("code-size", unit: "em"),
              range: 0.6...1.4),
        .init("code.inlineBackground", .code, "Inline Background", .colour(""),
              .variable("code-inline-background")),
        .init("code.inlinePadding", .code, "Inline Padding", .number(0.12),
              .variable("code-inline-padding", unit: "em"), range: 0...1),
        .init("code.inlineRadius", .code, "Inline Radius", .number(4),
              .variable("code-inline-radius", unit: "px"), range: 0...16),
        .init("code.colour", .code, "Colour", .colour(""), .variable("code-colour")),
        .init("code.blockBackground", .code, "Block Background", .colour(""),
              .variable("code-block-background")),
        .init("code.blockBorder", .code, "Block Border", .colour(""), .variable("code-block-border")),
        .init("code.blockRadius", .code, "Block Radius", .number(8),
              .variable("code-block-radius", unit: "px"), range: 0...24),
        .init("code.blockPadding", .code, "Block Padding", .number(0.85),
              .variable("code-block-padding", unit: "em"), range: 0...3),
        .init("code.theme", .code, "Syntax Theme", .choice("auto"), .structural,
              choices: ["auto", "github", "github-dark"],
              note: "Auto follows the page theme, which follows the system appearance."),
        .init("code.lineNumbers", .code, "Line Numbers", .flag(false), .structural,
              // §4.3 structural: it swaps the markup, not a property.
              note: "Numbered code blocks scroll sideways rather than wrap, so the "
                  + "numbers stay level with their lines."),
        .init("code.wrap", .code, "Wrapping", .choice("scroll"), .variable("code-wrap"),
              choices: ["scroll", "wrap"]),
        .init("code.tabWidth", .code, "Tab Width", .number(4), .variable("tab-size"), range: 1...8),
    ]

    static let lists: [SettingDefinition] = [
        .init("lists.itemSpacing", .lists, "Item Spacing", .number(0.25),
              .variable("list-item-spacing", unit: "em"), range: 0...2),
        .init("lists.indent", .lists, "Indent", .number(1.6),
              .variable("list-indent", unit: "em"), range: 0...5),
        .init("lists.nestedSpacing", .lists, "Nested Spacing", .number(0.1),
              .variable("list-nested-spacing", unit: "em"), range: 0...2),
        .init("lists.markerStyle", .lists, "Marker Style", .choice("auto"),
              .variable("list-marker-style"),
              choices: ["auto", "disc", "circle", "square", "none"],
              note: "Bullet lists. A numbered list's marker is its numbering."),
        .init("lists.markerColour", .lists, "Marker Colour", .colour(""),
              .variable("list-marker-colour")),
        .init("lists.markerGap", .lists, "Marker Gap", .number(0.45),
              .variable("list-marker-gap", unit: "em"), range: 0...2,
              note: "Task-list checkboxes. Bullet and number markers keep the browser's gap."),
        .init("lists.checkbox", .lists, "Task Checkbox", .choice("system"),
              .variable("task-checkbox"), choices: ["system", "square"]),
    ]

    static let tables: [SettingDefinition] = [
        .init("tables.padX", .tables, "Cell Padding, Horizontal", .number(0.7),
              .variable("table-pad-x", unit: "em"), range: 0...3),
        .init("tables.padY", .tables, "Cell Padding, Vertical", .number(0.4),
              .variable("table-pad-y", unit: "em"), range: 0...3),
        .init("tables.borders", .tables, "Borders", .choice("grid"), .variable("table-borders"),
              choices: ["none", "horizontal", "grid"]),
        .init("tables.borderWidth", .tables, "Border Width", .number(1),
              .variable("table-border-width", unit: "px"), range: 0...4),
        .init("tables.borderColour", .tables, "Border Colour", .colour(""),
              .variable("table-border-colour")),
        .init("tables.headerWeight", .tables, "Header Weight", .number(600),
              .variable("table-header-weight"), range: 300...900),
        .init("tables.headerBackground", .tables, "Header Background", .colour(""),
              .variable("table-header-background")),
        .init("tables.headerUnderline", .tables, "Header Underline", .choice("follow"),
              .variable("table-header-underline"),
              choices: ["follow", "none", "thin", "medium", "thick"],
              note: "Follow matches the table's own borders."),
        .init("tables.zebra", .tables, "Zebra Striping", .flag(false), .variable("table-zebra")),
        .init("tables.zebraColour", .tables, "Zebra Colour", .colour(""),
              .variable("table-zebra-colour")),
        .init("tables.size", .tables, "Size", .number(1), .variable("table-size", unit: "em"),
              range: 0.6...1.4),
        .init("tables.overflow", .tables, "Overflow", .choice("scroll"),
              .variable("table-overflow"), choices: ["scroll", "wrap"]),
        .init("tables.space", .tables, "Space Above and Below", .number(1.2),
              .variable("table-space", unit: "em"), range: 0...4),
    ]

    static let quotes: [SettingDefinition] = [
        .init("quotes.borderWidth", .quotes, "Border Width", .number(3),
              .variable("quote-border-width", unit: "px"), range: 0...12),
        .init("quotes.borderColour", .quotes, "Border Colour", .colour(""),
              .variable("quote-border-colour")),
        .init("quotes.padding", .quotes, "Padding", .number(1),
              .variable("quote-padding", unit: "em"), range: 0...4),
        .init("quotes.indent", .quotes, "Indent", .number(0),
              .variable("quote-indent", unit: "em"), range: 0...4),
        .init("quotes.italic", .quotes, "Italic", .flag(false), .variable("quote-style")),
        .init("quotes.colour", .quotes, "Text Colour", .colour(""), .variable("quote-colour")),
        .init("quotes.background", .quotes, "Background", .colour(""), .variable("quote-background")),
    ]

    static let callouts: [SettingDefinition] = CalloutKind.allCases.map { kind in
        .init("callouts.\(kind.rawValue)", .callouts, "\(kind.rawValue.capitalized) Accent",
              .colour(""), .variable("callout-\(kind.rawValue)"))
    } + [
        .init("callouts.icon", .callouts, "Icons", .flag(true), .variable("callout-icon")),
        .init("callouts.radius", .callouts, "Radius", .number(7),
              .variable("callout-radius", unit: "px"), range: 0...24),
        .init("callouts.padding", .callouts, "Padding", .number(0.7),
              .variable("callout-padding", unit: "em"), range: 0...3),
        .init("callouts.titleWeight", .callouts, "Title Weight", .number(600),
              .variable("callout-title-weight"), range: 300...900),
        .init("callouts.collapsed", .callouts, "Collapsed by Default", .flag(false),
              .structural, note: "A collapsible callout starts closed."),
    ]

    static let links: [SettingDefinition] = [
        .init("links.colour", .links, "Colour", .colour(""), .variable("link-colour")),
        .init("links.hover", .links, "Hover Colour", .colour(""), .variable("link-hover")),
        .init("links.underline", .links, "Underline", .choice("hover"), .variable("link-underline"),
              choices: ["always", "never", "hover"]),
        .init("links.external", .links, "External Indicator", .flag(false),
              .variable("link-external")),
        // Wired, and inert until wiki-links can resolve: §3.4 emits every one of
        // them as `.broken`, and `.wikilink.broken` out-specifies `.wikilink`,
        // so today this colour has no element to land on.
        .init("links.wiki", .links, "Wiki-link Colour", .colour(""), .variable("wiki-colour"),
              note: "The colour of a [[wiki-link]] that finds its file. Set a Vault Root "
                  + "under Application for links to resolve at all."),
        // Automatic by default, like every other colour here: a frozen
        // `#c2410c` was emitted on every load and out-specified base.css's
        // fallback, which is where the appearance-aware pair now lives — it
        // measured 3.22:1 on the dark canvas, the least legible thing on the
        // page (§11).
        .init("links.broken", .links, "Broken Wiki-link", .colour(""),
              .variable("wiki-broken-colour")),
    ]

    static let images: [SettingDefinition] = [
        .init("images.maxWidth", .images, "Max Width", .number(100),
              .variable("image-max-width", unit: "%"), range: 10...100),
        .init("images.align", .images, "Alignment", .choice("left"), .variable("image-align"),
              choices: ["left", "center"]),
        .init("images.caption", .images, "Caption from Alt Text", .flag(false), .structural,
              // §4.3 structural.
              note: "Shows an image's alt text as a caption underneath it."),
        .init("images.radius", .images, "Radius", .number(0),
              .variable("image-radius", unit: "px"), range: 0...32),
        .init("images.border", .images, "Border", .colour(""), .variable("image-border")),
        .init("images.shadow", .images, "Shadow", .flag(false), .variable("image-shadow")),
    ]

    static let maths: [SettingDefinition] = [
        .init("maths.align", .maths, "Display Alignment", .choice("center"),
              .variable("math-align"), choices: ["center", "left"]),
        .init("maths.size", .maths, "Size", .number(1), .variable("math-size", unit: "em"),
              range: 0.6...1.6),
        .init("maths.numbering", .maths, "Equation Numbering", .flag(false),
              .variable("math-numbering")),
        .init("maths.space", .maths, "Space Above and Below", .number(1.2),
              .variable("math-space", unit: "em"), range: 0...4),
    ]

    static let footnotes: [SettingDefinition] = [
        .init("footnotes.placement", .footnotes, "Placement", .choice("endOfDocument"), .structural,
              choices: FootnotePlacement.allCases.map(\.rawValue),
              // §3.5. Structural: the note moves to a different parent.
              note: "Where each note's text appears: in a list at the end of the "
                  + "document, under the paragraph that cites it, or out in the "
                  + "right margin."),
        .init("footnotes.marker", .footnotes, "Marker Style", .choice("numeric"),
              .variable("footnote-marker"), choices: ["numeric", "symbol", "letter"],
              note: "The end-of-document list. After-block and margin notes are "
                  + "labelled with the numeral their citation carries."),
        .init("footnotes.size", .footnotes, "Size", .number(0.9),
              .variable("footnote-size", unit: "em"), range: 0.6...1.2),
        .init("footnotes.colour", .footnotes, "Colour", .colour(""), .variable("footnote-colour")),
        .init("footnotes.marginWidth", .footnotes, "Margin Width", .number(13.5),
              .variable("footnote-margin-width", unit: "rem"), range: 6...30),
        // 520, not 660. The stated rationale for the threshold was "a width a
        // half-window pane actually reaches", and 660 is not one: the app's own
        // default window is 1100 wide (`MDViewerApp.swift`), whose 50/50 split
        // gives a 549 px preview, and even a near-maximised 1300 px window
        // measured 649. Margin footnotes — the feature BRIEF.md describes in
        // most detail — therefore never engaged out of the box, and the only
        // notice was a CSS `::after` at the very end of the document. Measured
        // on this machine; 520 clears the default split with room for the
        // scroller.
        .init("footnotes.marginMinimum", .footnotes, "Minimum Pane Width", .number(520),
              .variable("footnote-margin-minimum", unit: "px"), range: 400...1600,
              // §3.5's degradation threshold.
              note: "Margin notes need at least this much room. In a narrower pane "
                  + "they appear after each block instead."),
        .init("footnotes.separator", .footnotes, "Separator Rule", .flag(true),
              .variable("footnote-separator")),
        .init("footnotes.backlinks", .footnotes, "Back-links", .flag(true),
              .variable("footnote-backlinks")),
        .init("footnotes.heading", .footnotes, "Section Heading", .text(""),
              .variable("footnote-heading")),
    ]

    static let rules: [SettingDefinition] = [
        .init("rules.thickness", .rules, "Thickness", .number(1),
              .variable("rule-thickness", unit: "px"), range: 0...8),
        .init("rules.style", .rules, "Style", .choice("solid"), .variable("rule-style"),
              choices: ["solid", "dashed", "dotted"]),
        .init("rules.colour", .rules, "Colour", .colour(""), .variable("rule-colour")),
        .init("rules.spacing", .rules, "Spacing", .number(2),
              .variable("rule-spacing", unit: "em"), range: 0...6),
    ]

    // MARK: - §6.2 Typography (global only)

    /// One entry per §6.2 rule, defaulting to that table's action. Structural
    /// dashes deliberately have no toggle: a `---` turned into an em dash
    /// destroys a thematic break or a front-matter fence.
    static let typography: [SettingDefinition] = TypographyRule.allCases.map { rule in
        .init("typography.\(rule.rawValue)", .typography, rule.label,
              .choice(TypographyRules.defaults[rule]?.rawValue ?? "off"), .local,
              choices: RuleAction.allCases.map(\.rawValue),
              note: note(for: rule))
    } + [
        .init("typography.confirmEach", .typography, "Fix Typography Mode",
              .choice("automatic"), .local, choices: ["automatic", "confirm"],
              // §6.4's two modes.
              note: "Automatic applies every clear-cut change at once. Confirm shows "
                  + "you each one first."),
        .init("typography.highlight", .typography, "Highlight Typography",
              .flag(false), .local,
              // §6.5: lexical only, so lower fidelity than §6.4's command.
              note: "Underlines what Fix Typography would change, as you type. It "
                  + "marks slightly less than the command itself finds."),
    ]

    static func note(for rule: TypographyRule) -> String? {
        switch rule {
        case .codeQuote, .codeDash:
            "Confirm by default: a string literal may legitimately hold a typographic dash."
        case .normaliseCurly:
            "Off by default, so the tool never fights a deliberate choice."
        case .frontMatterQuote:
            // §6.2.
            "Confirm by default: a quote in front matter is often part of the value."
        default: nil
        }
    }

    // MARK: - §8.4 Editor (global only)

    static let editor: [SettingDefinition] = [
        .init("editor.font", .editor, "Typeface", .choice("System Mono"), .local,
              choices: monoFontChoices,
              // §5 keeps the source pane a monospace grid.
              note: "Fixed-pitch faces only."),
        .init("editor.size", .editor, "Size", .number(13), .local, range: 9...28),
        .init("editor.lineHeight", .editor, "Line Height", .number(1.3), .local, range: 1...2.4),
        .init("editor.lineNumbers", .editor, "Line Numbers", .flag(false), .local,
              unavailable: "Not implemented yet — the source pane draws no line-number gutter."),
        .init("editor.softWrap", .editor, "Soft Wrap", .flag(true), .local),
        .init("editor.wrapGuide", .editor, "Wrap Guide Column", .number(0), .local, range: 0...200,
              note: "0 hides it.",
              unavailable: "Not implemented yet — the source pane draws no wrap guide."),
        .init("editor.invisibles", .editor, "Show Invisibles", .flag(false), .local,
              unavailable: "Not implemented yet — of the invisible characters, only a hard "
                + "line break is marked."),
        .init("editor.highlightLine", .editor, "Highlight Current Line", .flag(false), .local,
              unavailable: "Not implemented yet — the line holding the caret is not tinted."),
        .init("editor.syntaxTheme", .editor, "Syntax Colour Theme", .choice("system"),
              .local, choices: ["system"],
              unavailable: "Not implemented yet — the source pane has one palette, and it "
                + "follows the system appearance."),
        .init("editor.tabWidth", .editor, "Tab Width", .number(4), .local, range: 1...8),
        .init("editor.softTabs", .editor, "Insert Spaces", .flag(true), .local,
              unavailable: "Not implemented yet — Tab inserts a tab character."),
        .init("editor.autoPair", .editor, "Auto-pair Brackets", .flag(false), .local,
              unavailable: "Not implemented yet — nothing closes a bracket for you."),
        .init("editor.spellCheck", .editor, "Spell Check", .flag(false), .local),
        // §8.4: each substitution is individually toggleable, and each is off
        // because it damages syntax-bearing text with no model of markdown.
        .init("editor.smartQuotes", .editor, "Smart Quotes", .flag(false), .local,
              // §8.4: macOS's own substitution has no model of markdown.
              note: "macOS's own substitution. It has no idea what markdown is, and "
                  + "breaks link titles and reference definitions; Format ▸ Fix "
                  + "Typography does the same job safely."),
        .init("editor.smartDashes", .editor, "Smart Dashes", .flag(false), .local,
              // §8.4.
              note: "macOS's own substitution. It turns --- into a dash, destroying "
                  + "thematic breaks and front-matter fences."),
        .init("editor.textReplacement", .editor, "Text Replacement", .flag(false), .local),
        .init("editor.spellingCorrection", .editor, "Autocorrect", .flag(false), .local),
        .init("editor.smartInsertDelete", .editor, "Smart Insert and Delete", .flag(false), .local),
        .init("editor.textCompletion", .editor, "Text Completion", .flag(false), .local),
    ]

    // MARK: - §8.5 Application (global only)

    static let application: [SettingDefinition] = [
        .init("app.panes", .application, "Pane Arrangement", .choice("renderedLeft"), .local,
              choices: ["renderedLeft", "renderedRight"]),
        .init("app.splitRatio", .application, "Default Split", .number(0.5), .local, range: 0.2...0.8,
              unavailable: "Not implemented yet — the divider stays wherever you last "
                + "dragged it."),
        .init("app.viewMode", .application, "Default View", .choice("split"), .local,
              choices: ["split", "sourceOnly", "renderedOnly"]),
        .init("app.syncScroll", .application, "Synchronise Scrolling", .flag(true), .local),
        .init("app.syncCaret", .application, "Follow the Caret", .flag(false), .local,
              unavailable: "Not implemented yet — scrolling is synchronised, the caret is not."),
        .init("app.debounce", .application, "Preview Debounce", .number(120), .local,
              // §4.2's debounce.
              range: 0...600,
              note: "Milliseconds to wait after a keystroke before the preview "
                  + "re-renders."),
        .init("app.vaultRoot", .application, "Vault Root", .text(""), .local,
              // §9.4's index root.
              note: "[[Wiki-links]] are resolved against the markdown files beneath "
                  + "this folder."),
        .init("app.restoreTabs", .application, "Restore Tabs on Launch", .flag(true), .local),
        .init("app.exportDirectory", .application, "Default Export Folder", .text(""), .local,
              // §10.
              note: "Where Export as HTML opens its save panel. Empty means the "
                  + "document's own folder."),
    ]
}
