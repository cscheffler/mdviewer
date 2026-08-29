# MDViewer — Specification and Execution Plan

A native macOS markdown viewer and editor: two panes, synchronised scrolling,
rendered output on the left, syntax-highlighted source on the right.

Status: specification. Nothing below is built yet.
Derived from `BRIEF.md`; decisions recorded in [§15](#15-decision-log).

---

## 1. Goals and non-goals

### Goals

- Read markdown comfortably: proper typography, real tables, real maths,
  syntax-highlighted code, well-presented footnotes.
- Edit markdown as plain text with helpful colouring, without a WYSIWYG layer
  between the author and the source.
- Convert between straight and typographic quotes and dashes safely, in
  whichever direction each context actually requires.
- Export a rendered document as one self-contained HTML file.
- Remember rendering preferences globally *and* per document, surviving both
  renames and edits.

### Non-goals

- WYSIWYG or rich-text editing. The right pane is a text editor.
- Formatting toolbars, style menus, or insert-widgets. Typing only.
- Mermaid diagrams (explicitly excluded — revisit later if wanted).
- Collaboration, sync, publishing, or any network feature.
- Mac App Store distribution. This is a personal tool, ad-hoc signed.

### Definition of done

A document containing headings, nested lists, a table, inline and display
maths, footnotes in all three placement modes, fenced code in three
languages, callouts, a wiki-link and YAML front matter renders correctly,
scrolls in sync, exports to a self-contained HTML file that looks the same in
Safari, and reopens two weeks later — after being renamed and edited — with
its own settings intact.

---

## 2. Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│ Sources/MDViewer  —  @main App + Scenes only (thin)             │
└─────────────────────────────────────────────────────────────────┘
                                │
┌─────────────────────────────────────────────────────────────────┐
│ Sources/AppCore                                                 │
│                                                                 │
│   Workspace → TabModel[] → Document                             │
│                               │                                 │
│   ┌─────────────────────┬─────┴───────────────┐                 │
│   ▼                     ▼                     ▼                 │
│   SourceHighlighter     MarkdownPipeline      SettingsStore     │
│   line tokenizer        parse → AST → HTML    global +          │
│   synchronous           debounced, off-main   per-file          │
│   │                     │                     │                 │
│   ▼                     ▼                     ▼                 │
│   NSTextView            WKWebView + CSS       CSS variables     │
│   (right pane)          (left pane)                             │
│                                                                 │
│   └─────────────────────┘                                       │
│        ScrollSynchroniser                                       │
└─────────────────────────────────────────────────────────────────┘
```

### 2.1 Why a web view for the preview

The preview and the HTML export share **one** rendering path. The export is
literally the preview's DOM serialised with its assets inlined, so the two
cannot drift. Maths, syntax highlighting, table layout and margin-positioned
footnotes are all solved problems in CSS and unsolved ones in TextKit.

The editor stays native (`NSTextView`) because typing feel, undo, Services,
dictation and spell-check matter in a tool used daily.

### 2.2 Module layout

Per `CLAUDE.md`, everything real lives in `AppCore`; `Sources/MDViewer` holds
only the `@main` App and its Scenes.

```
Sources/AppCore/
  Model/          Document, TabModel, Workspace, FrontMatter
  Markdown/       Preprocessor, Parser, InlineExtensions, HTMLRenderer
  Editor/         SourceHighlighter, MarkdownTokenizer, EditorTextView
  Preview/        PreviewWebView, AssetSchemeHandler, PreviewBridge
  Sync/           ScrollSynchroniser, AnchorMap
  Typography/     ContextClassifier, SubstitutionRules, SubstitutionEngine
  Settings/       SettingsModel, SettingsStore, Fingerprint, SettingsView
  Export/         HTMLExporter, AssetInliner
  UI/             RootView, TabBar, SplitPane, Toolbar
App/Resources/
  katex/          katex.min.js, katex.min.css, fonts/*.woff2
  highlight/      highlight.min.js, themes/*.css
  preview/        base.css, print.css, bridge.js
```

### 2.3 Dependencies

| Dependency | Purpose | Notes |
|---|---|---|
| `apple/swift-markdown` | CommonMark + GFM parse to AST | verified: tables, strikethrough, task lists, source ranges |
| KaTeX (bundled) | maths rendering | OFL fonts, embeddable in exports |
| highlight.js (bundled) | code syntax highlighting | common-languages build |

No other third-party code. KaTeX and highlight.js ship as plain files in
`App/Resources/` (the template copies them verbatim into the bundle).

---

## 3. Markdown pipeline

`swift-markdown` covers less than the brief requires. Verified behaviour:

| Construct | `swift-markdown` | Our handling |
|---|---|---|
| Headings, lists, code, emphasis, links | native | use directly |
| Tables (with alignment) | native | use directly |
| Strikethrough | native | use directly |
| Task list items | native | use directly |
| Source ranges, block and inline | native | drives scroll sync |
| **YAML front matter** | **corrupts** the document | strip before parsing |
| **Footnotes** | not supported | extract before parsing |
| **Maths** | not supported | split `Text` nodes after parsing |
| **Callouts** | not supported | reinterpret `BlockQuote` after parsing |
| **Wiki-links** | not supported | split `Text` nodes after parsing |

> **Front matter is not a graceful degradation.** `---` parses as a thematic
> break and the line beneath it becomes a setext H2. A file starting with
> front matter renders as visible garbage unless it is stripped first.

### 3.1 Stage 1 — Preprocess (before `swift-markdown`)

Operates on raw text, extracting constructs the parser would mangle.

**The blank-line substitution rule.** Extracted lines are replaced with empty
lines, never deleted. This keeps the text handed to the parser line-for-line
aligned with the original source, so every `SourceRange` the parser returns
indexes the real file. Scroll sync depends on this invariant.

1. **Front matter.** If line 1 is exactly `---`, scan to the next `---` line.
   Capture the block, parse it as key/value pairs (a small scanner — no YAML
   dependency; nested structures are stored as raw text). Blank the lines.
2. **Footnote definitions.** Match `^\[\^([^\]]+)\]:\s*(.*)$` plus any
   subsequent indented continuation lines. Capture per identifier, blank the
   lines, and parse each captured body as its own sub-document so footnotes
   support full block markup.

Output: `PreprocessResult { text, frontMatter, footnoteDefinitions }`.

### 3.2 Stage 2 — Parse

`Document(parsing: preprocessed)`. Source ranges come free.

### 3.3 Stage 3 — Post-process the AST

Block level:

- **Callouts.** A `BlockQuote` whose first paragraph begins with
  `[!TYPE]` (`NOTE`, `TIP`, `IMPORTANT`, `WARNING`, `CAUTION`, case-insensitive)
  becomes a `Callout` node. An optional title follows on the same line;
  `[!NOTE]-` / `[!NOTE]+` mark it collapsed/expanded. Unrecognised types fall
  back to a plain blockquote.

Inline level — walk `Text` nodes only, so anything inside `InlineCode` or a
`CodeBlock` is untouched by construction:

- **Maths.** `$…$` and `\(…\)` inline; `$$…$$` and `\[…\]` display. A `$` opens
  maths only when not followed by whitespace and closed by a `$` not preceded
  by whitespace, and `\$` is a literal — so `costs $5 and $10` stays prose.
- **Footnote references.** `[^id]` becomes a `FootnoteReference`. Numbering is
  assigned by order of first appearance. A reference with no definition renders
  literally and is reported as a warning.
- **Wiki-links.** `[[Target]]` and `[[Target|Label]]` become `WikiLink`.

### 3.4 Stage 4 — Render HTML

A recursive walker emitting an HTML string.

- Every **block** element carries `data-src-line` (1-indexed start) and
  `data-src-end`. This is the scroll-sync anchor set and the export keeps it
  (harmless, and useful for debugging).
- Code blocks emit `<pre><code class="language-x">` for highlight.js.
- Maths emits `<span class="math-inline">` / `<div class="math-display">`
  holding the raw TeX; KaTeX renders it in the web view.
- Images resolve relative to the document's directory via the custom scheme.
- Wiki-links emit `<a class="wikilink" data-target="…">`, plus
  `class="wikilink broken"` when the vault index has no match.

### 3.5 Footnote placement

Three modes, all from the same DOM, differing only in CSS and a small amount
of positioning JavaScript.

| Mode | Mechanism |
|---|---|
| `endOfDocument` (default) | Definitions render in an ordered list in a trailing `<section class="footnotes">`, with back-links. Pure CSS. |
| `afterBlock` | Each definition renders in a `<aside class="footnote-inline">` immediately after the block element containing its *first* reference. Pure CSS. |
| `margin` | Definitions render as `<aside class="footnote-margin">` positioned in the right margin, vertically aligned to their reference. Requires JS to measure and to resolve collisions by pushing later notes down. Below a configurable window width the mode degrades automatically to `afterBlock`. |

The DOM contains every definition exactly once in all three modes; only
placement and styling change, so switching modes needs no re-parse.

---

## 4. Preview pane (left)

### 4.1 Asset loading

A `WKURLSchemeHandler` registered for `mdviewer://` serves:

- `mdviewer://app/…` → files from the bundle (KaTeX, highlight.js, CSS)
- `mdviewer://doc/…` → files relative to the current document's directory

This avoids temp files, works for unsaved documents, resolves images anywhere
on disk (the app is unsandboxed), and sidesteps `file://` origin restrictions.

### 4.2 Update strategy

Typing does **not** reload the web view. The pipeline runs off the main actor,
debounced 120 ms, and the resulting HTML is applied by `evaluateJavaScript`
replacing the body content, followed by KaTeX and highlight.js passes over
newly inserted nodes only.

Scroll position is preserved by re-anchoring: before the swap, record the
`data-src-line` of the topmost visible block and its sub-element offset;
after the swap, scroll back to that line. This is cheaper than DOM diffing and
sufficient. If flicker proves noticeable in practice, upgrade to a keyed morph
of block-level children.

### 4.3 Settings as CSS

Every rendering setting is a CSS custom property on `:root`. Changing a
setting sets properties via JavaScript — no re-render, no re-parse, and the
change is instant. The same property block is written into the export.

---

## 5. Source pane (right)

An `NSTextView` (TextKit 2) with a custom highlighter.

### 5.1 Highlighting rules

**Monospace throughout, at one single size.** The brief is explicit: no size
changes, so the grid stays a grid. Distinction comes only from colour, weight,
italic, underline and strikethrough.

| Construct | Treatment |
|---|---|
| ATX/setext headings | heading colour, bold; `#` markers dimmed |
| Bold `**x**` | bold; markers dimmed |
| Italic `*x*` | italic; markers dimmed |
| Bold-italic | bold italic |
| Strikethrough `~~x~~` | strikethrough attribute |
| Inline code | code colour, subtle background |
| Fenced code | code colour, subtle background across the block; info string tinted |
| Links / images | label in link colour, URL dimmed |
| Wiki-links | wiki-link colour |
| Lists | markers tinted; checkbox state coloured |
| Blockquote | quote colour; `>` dimmed |
| Callout tag `[!NOTE]` | tinted with that callout's accent |
| Table pipes and delimiter row | dimmed structural colour |
| Maths | maths colour; `$` delimiters dimmed |
| Footnote ref/def | footnote colour |
| Front matter block | dimmed as metadata |
| Hard line break (trailing spaces) | visible marker |

### 5.2 Performance

Highlighting is **not** the AST — waiting on a debounced full parse would make
typing feel laggy. A line-oriented tokenizer runs synchronously on
`NSTextStorage.processEditing`, re-scanning only the edited paragraph range
extended to enclosing block boundaries (blank lines, or the enclosing fence
when inside fenced code). Full scan on load only.

Target: under 16 ms per keystroke on a 10,000-line document.

---

## 6. Typographic substitution

Markdown wants straight quotes in some places and reads better with curly ones
in others. macOS cannot tell the difference (§8.4), so MDViewer supplies its
own substitution, driven by the context the source tokenizer already computes.

The tool is **bidirectional**: straight quotes become curly in prose, and curly
quotes become straight wherever markdown or an embedded language needs them.

### 6.1 Why the AST cannot classify context

The obvious implementation — walk the parsed tree, apply prose rules to `Text`
nodes — fails on exactly the cases that motivate the feature.

A link whose title has been smart-quoted **does not parse as a link**. It
parses as a paragraph of literal text (§8.4). An AST-driven classifier
therefore sees `[text](url “title”)` as prose, concludes the curly quotes
belong there, and leaves the damage in place.

> The errors this tool exists to repair are precisely the ones that destroy
> the structure a classifier would use to recognise them.

Classification is therefore **lexical first, AST second**:

- a **repair lexer** recognises *intended* constructs regardless of which quote
  characters they currently use — link and image titles, reference
  definitions, HTML tags with attributes, autolinks, code spans, fenced and
  indented code, maths, wiki-links, footnote labels;
- the AST and the preprocessor's recorded ranges (front matter, footnote
  definitions) corroborate it and supply block context;
- anything unclaimed is prose.

### 6.2 Contexts and rules

Every character offset resolves to exactly one context. Each rule is
individually toggleable, with a default action of **auto**, **confirm** or
**off**.

| Context | Quotes | Dashes | Default |
|---|---|---|---|
| Prose — paragraphs, headings, list items, table cells, blockquotes, footnote bodies | straight → curly, paired | `--` → `–`, `---` → `—` | auto |
| Link and image titles | curly → straight | untouched | auto |
| Reference definition titles | curly → straight | untouched | auto |
| HTML tag attributes | curly → straight | untouched | auto |
| Code spans and code blocks | curly → straight | `–` → `--`, `—` → `---` | **confirm** |
| Maths spans and blocks | untouched | untouched | off |
| YAML front matter | curly → straight | untouched | confirm |
| URLs, autolinks, wiki-link targets, footnote labels, callout tags | untouched | untouched | off |
| **Structural dashes** — thematic breaks, setext underlines, table delimiter rows, front-matter fences, list markers | untouched | **never** | not toggleable |

Three choices are deliberate:

- **Code is confirm, not auto.** Curly quotes in pasted code are usually
  damage, but a string literal may legitimately contain a typographic dash or
  quote. Show it; don't silently rewrite it.
- **Maths is untouched.** TeX gives `` ` `` and `'` their own meanings.
- **Structural dashes are inviolable**, and the toggle deliberately does not
  exist. A `---` turned into `—` silently destroys a thematic break or a
  front-matter fence — the corruption §3.1 exists to avoid.

### 6.3 Confidence

Some quotes are genuinely ambiguous. The tool says so rather than guessing.

| Case | Handling | Confidence |
|---|---|---|
| `don't`, `it's` — quote between two letters | apostrophe → `’` | high |
| whitespace before, letter after | opening quote | high |
| letter or digit before, whitespace or punctuation after | closing quote | high |
| `5'6"`, `a 30" monitor` — quote preceded by a digit | prime mark, leave straight | high |
| `'90s`, `'tis` — elision vs opening single quote | closing form proposed | **low** |
| unbalanced quote within a paragraph | best guess proposed | **low** |

Automatic mode applies **high-confidence substitutions only**. Low-confidence
ones always surface for confirmation, in both modes.

### 6.4 Mode 1 — the substitution command

**Format ▸ Fix Typography…** (⌃⌘T, provisional). Scope is the whole document,
or the selection when one exists — both are offered, with selection
preselected if there is one.

Two behaviours, remembered as a setting:

- **Apply automatically** — every high-confidence substitution in scope is
  applied as a *single* undoable action, followed by a summary:
  *"47 changes: 31 quotes, 16 dashes. 4 skipped as ambiguous."*
- **Confirm each** — a sheet walks the substitutions showing before/after in
  context, offering **Apply**, **Skip**, **Apply All Like This**, and
  **Ignore In This Document**.

Context is classified across the **whole document even when the scope is a
selection**: whether a line sits inside a fenced code block depends on lines
above it, which may lie outside the selection. Classify globally, filter the
resulting substitutions to the scope.

Substitutions are applied **back to front by offset** so earlier ranges stay
valid as lengths change (`--` → `–` shrinks by one, `–` → `--` grows by one).
No substitution alters the line count, so the §3.1 line-offset invariant and
scroll synchronisation are unaffected.

### 6.5 Mode 2 — live highlighting

A toggle, **View ▸ Highlight Typography**, marks every character the tool would
change, using a distinct underline that does not collide with the §5.1
attribute set. It is recomputed on the same incremental pass as syntax
highlighting (§5.2), so it costs no additional parse.

Per-occurrence interaction:

- click a mark → popover showing before/after, with **Fix** and **Ignore**;
- ⌃⌘] and ⌃⌘[ move to the next and previous suggestion;
- ⌃⌘⏎ applies the suggestion at the caret without leaving the keyboard;
- the toolbar carries a live count, which doubles as the *fix all* control.

This is the flow that makes the intended workflow work: type with straight
quotes, watch them get marked, convert them with a keystroke while editing.

Ignored occurrences are remembered per document (§9.1), so a deliberate choice
is not re-proposed on every keystroke.

### 6.6 Idempotence

`apply(apply(x)) == apply(x)` is a hard requirement, guaranteed by construction
and verified by test.

**By construction:**

1. Substitution is a **pure function of position**. Each candidate's
   replacement is computed from its context and neighbouring characters, never
   from an accumulating state machine, so a second run recomputes the same
   answer.
2. Replacements are **class-preserving**: a quote is only ever replaced by a
   quote, a dash by a dash. Nothing else is inserted or deleted, so no
   substitution can manufacture a new candidate elsewhere.
3. The characters a decision depends on — surrounding whitespace, letters,
   digits — are never themselves substituted, so no decision can change on the
   second pass.
4. Structural positions are excluded *before* any rule runs, so a substitution
   can never alter block structure and therefore never alter the classification
   of anything else.

One case legitimately changes classification between passes: a **repair**.
`[a](u “t”)` is prose on the first pass and a `Link` on the second. This
converges rather than oscillates — the repaired form is already correct in its
new context, so the second pass proposes nothing.

**By test** (§13):

- every fixture asserts `apply(apply(x)) == apply(x)`;
- a property test over generated documents mixing prose, code, links, maths and
  front matter asserts the same invariant;
- for documents that already parse cleanly, applying the tool leaves the AST
  structurally identical — repairs only ever *add* structure, never remove it;
- an explicit regression fixture covers `---` in every structural position.

---

## 7. Scroll synchronisation

### 7.1 Anchor map

After each render, JavaScript collects `[data-src-line]` elements into a
sorted array of `(line, offsetTop, height)` and hands it to Swift. The editor
side derives `(line, yOffset)` from TextKit layout.

### 7.2 Mapping

Both directions interpolate linearly between the two anchors bracketing the
current position, so scrolling stays smooth rather than snapping block to
block.

- **Editor → preview**: topmost visible line + fractional progress through its
  block → interpolate → set `scrollTop`.
- **Preview → editor**: `scrollTop` → interpolate → line → TextKit y-offset.

### 7.3 Loop prevention

A pane becomes the **driver** on direct user input and stays driver until
250 ms idle. The follower's scroll events are ignored while a programmatic
scroll is in flight (flag cleared on the next run-loop turn after the
animation completes). Without this, floating-point drift makes the panes
walk away from each other.

### 7.4 Settings

Sync on/off; optionally follow the caret as well as the viewport; unsynced
panes scroll independently.

---

## 8. Settings

### 8.1 Scope model

Two layers, resolved at read time:

```
effective = globalDefaults.merging(perFileOverrides)
```

Per-file records store **only overridden keys**, not snapshots. Changing a
global default therefore propagates to every document that hasn't explicitly
overridden that key — which is what you want, and what a snapshot model would
silently break.

**Rendering settings** (§8.3) are overridable per file. **Editor** and
**application** settings (§8.4, §8.5) are global only. Split ratio and view
mode are per-file *view state*, stored with the session rather than as
settings.

### 8.2 Settings UI

A scope selector at the top of the Settings window, always visible:

```
┌────────────────────────────────────────────────────────┐
│  Editing:  ( ) Global defaults   (•) This document      │
│                                  notes/report.md        │
├────────────────────────────────────────────────────────┤
│  Base font size        [ 16 ]  pt        ● Overridden ↺ │
│  Line height           [ 1.6 ]           ○ from global  │
└────────────────────────────────────────────────────────┘
```

- Overridden values are marked and carry a revert control.
- Inherited values render in a lighter style showing the global value.
- Editing a field while "This document" is selected creates an override; it
  never silently edits the global default.
- "Reset document to global" and "Save document settings as global defaults"
  are both available.
- Editor and application settings are visibly disabled (with a reason) when
  the scope is a document, rather than hidden.

### 8.3 Rendering settings

These drive both the preview and the export.

**Page** — theme (auto/light/dark); background and text colour per theme;
content max width; page padding; text alignment; hyphenation.

**Body text** — typeface; base size; line height; paragraph spacing;
first-line indent (off by default); letter spacing.

**Headings** — typeface (or inherit); sizing by modular scale ratio or explicit
per-level sizes; weight; colour; space above and below; line height; optional
automatic section numbering.

**Code** — monospace typeface; size relative to base; inline-code background,
padding, radius and colour; block background, border, radius and padding;
syntax theme (light and dark); line numbers; wrap vs horizontal scroll; tab
width.

**Lists** — item spacing; indent; nested spacing; marker style and colour;
marker-to-content gap; task checkbox style.

**Tables** — cell padding (horizontal and vertical); border style
(none / horizontal rules / full grid); border width and colour; header weight,
background and underline; zebra striping and colour; size relative to base;
overflow behaviour (scroll or wrap); caption style; space above and below.

**Blockquotes** — border width and colour; padding and indent; italic;
text colour; background.

**Callouts** — accent colour per type; icon on/off; radius; padding; title
weight; default collapsed state.

**Links** — colour; hover colour; underline (always / never / on hover);
external-link indicator; wiki-link colour; broken wiki-link colour.

**Images** — max width; alignment; caption from alt text; border, radius,
shadow.

**Maths** — display alignment (centred or left); size relative to base;
equation numbering; space above and below display maths.

**Footnotes** — **placement (margin / after-block / end-of-document)**; marker
style (superscript numerals, symbols, or letters); size relative to base;
colour; margin-note width; minimum window width before `margin` degrades;
separator rule; back-links; section heading text.

**Rules** — thickness, style, colour, spacing.

### 8.4 Editor settings (global)

Typeface; size; line height; line numbers; soft wrap; wrap guide column; show
invisibles; highlight current line; syntax colour theme; tab width; tabs vs
spaces; auto-pair brackets and quotes; spell check.

**macOS automatic substitutions default to off.** `NSTextView` applies quote,
dash and text substitution with no model of markdown, so it silently damages
syntax-bearing text while leaving prose untouched. Verified against the
parser:

| Substitution | Effect |
|---|---|
| `"` → `“ ”` in a link title | the **entire link** fails to parse and renders as literal `[text](url “title”)` |
| `"` → `“ ”` in a reference definition | definition is not recognised — the definition line becomes visible body text *and* every `[ref]` using it stays unresolved |
| `"` → `“ ”` inside code | markdown parses fine, but the code no longer runs once copied out |
| `--` → `–` and `---` → `—` | `---` stops being a thematic break or a front-matter fence; `--flag` in a code block becomes `–flag` |
| text replacement, autocorrect | arbitrary edits inside code blocks and identifiers |

Dash substitution is the more dangerous of the two: it can silently destroy a
front-matter fence, which §3.1 depends on finding.

Each substitution is individually toggleable for anyone who wants them back.
They are not merely disabled, though: §6 replaces them with a context-aware
equivalent that applies the same transformations where they are correct and
reverses them where they are not. Rule-level defaults live in §6.2.

### 8.5 Application settings (global)

Pane arrangement (rendered left — the default — or rendered right); default
split ratio; default view mode (split / source only / rendered only); scroll
sync on/off and mode; preview debounce; vault root; restore tabs on launch;
default export directory.

---

## 9. Persistence

```
~/Library/Application Support/MDViewer/
  settings.json      global defaults + application settings
  documents.json     per-file override records
  session.json       open tabs, order, active tab, scroll positions
  drafts/            crash-recovery buffers, one per dirty tab
```

All writes atomic (write-temp-then-rename) so a crash mid-write cannot corrupt
the store.

### 9.1 Per-file records

```json
{
  "id": "UUID",
  "path": "/Users/carl/notes/report.md",
  "fingerprint": ["a3f2…", "9c11…", "…"],
  "lineCount": 412,
  "lastOpened": "2026-08-24T10:00:00Z",
  "overrides": { "footnotePlacement": "margin", "baseFontSize": 17 }
}
```

### 9.2 Fingerprinting

Files get renamed and files get edited. Path alone is fragile; content alone
is fragile. Use path first, content as fallback.

**Computing.** Trim each line; drop empty lines; take the first 400 remaining;
hash each with SHA-256 truncated to 64 bits; keep the ordered de-duplicated
set.

**Matching.** Containment against the stored set:

```
score = |stored ∩ candidate| / |stored|
match  when score ≥ 0.80
```

Containment rather than Jaccard, deliberately: appending a large section to a
document leaves the stored lines fully present and still scores 1.0, whereas
Jaccard would fall below threshold and lose the settings.

**Resolution order** when opening a file:

1. Exact path match, if the record's path is this file → use it.
2. Otherwise the best fingerprint match at or above threshold; ties broken by
   most recently opened.
3. Otherwise global defaults, and a new record is created on first override.

Files with fewer than 5 distinct non-empty lines skip fingerprint matching
entirely — too little signal, and false positives across stub files would be
worse than a miss.

On open and on save the matched record's path, fingerprint and timestamp are
refreshed, so a file that is renamed *and* edited stays attached as long as
each individual change is caught.

Records are pruned LRU beyond 500 entries, preferring to drop records whose
path no longer exists and which hold no overrides.

### 9.3 Tabs, saving and external changes

**Tabs.** Custom strip: drag to reorder, close button, dirty dot, ⌘1–9 to
select, ⌘W to close, ⌘⇧[ / ⌘⇧] to cycle, overflow menu when crowded. Order
and selection persist across launches.

Choosing an in-app tab bar over `NSDocument` means autosave, Versions and
external-change detection are ours to implement. §9.3 is that work; it is not
optional polish. Recent Documents is the one exception — see §9.5.

**Saving.** ⌘S writes; nothing else touches the file. A dot marks unsaved
changes; closing a dirty tab prompts.

**Crash recovery.** Dirty buffers are journalled to `drafts/` 2 s after typing
stops, keyed to the origin path. A clean save deletes the draft. On launch,
surviving drafts restore as dirty tabs with a banner explaining why.

**External changes.** A `DispatchSourceFileSystemObject` watches each open
file. If the buffer is clean, reload silently and preserve scroll position. If
dirty, show a non-blocking banner offering *Reload and discard mine* or *Keep
mine*. Deleted or renamed files mark the tab detached and leave the buffer
untouched.

### 9.4 Vault

A configurable root folder. On launch, and on a filesystem-watch signal, index
`*.md` filenames beneath it to resolve `[[Target]]`. Resolution: exact stem
match, then case-insensitive, then unique suffix path match. Unresolved links
render as broken. Files outside the vault fall back to resolving against their
own directory.

---

### 9.5 Opening files

**Declaration.** `App/Info.plist` declares `CFBundleDocumentTypes` for
markdown. The type is `net.daringfireball.markdown` — verified system-declared,
non-dynamic, conforming to `public.plain-text`. There is no `public.markdown`;
do not reference one. Extensions covered: `md`, `markdown`, `mdown`, `mkd`,
`mkdn`, `mdwn`. Role is `Editor`, since MDViewer writes as well as renders.

**Handler rank is `Alternate`, deliberately.** MDViewer appears in *Open With*
without claiming ownership of `.md`. Something else almost certainly already
holds the association — Sublime Text, on the development machine, with eight
other applications also offering — and silently hijacking a file association is
hostile. A **Make MDViewer the Default for Markdown** action in Settings calls
`NSWorkspace.setDefaultApplication(at:toOpen:)` when the user actually wants it.

**Where an opened file lands.** There is exactly one window, so the file
becomes a **new tab in it**, made active, with the window brought forward and
the application activated. Every entry point behaves identically:

| Entry point | Route |
|---|---|
| Double-click or *Open With* in Finder | `application(_:open:)` |
| Drop on the Dock icon | same |
| Drop on the window or the tab strip | same, inserted at the drop position |
| `open -a MDViewer file.md` | same |
| File ▸ Open… and Recent Documents | same |

**Deduplication is required, not a nicety.** If the path is already open, the
existing tab is focused rather than a second one created. Two tabs over one
path would each journal drafts (§9.3) and each write on ⌘S, so the second save
would silently discard the first tab's edits. Identity is the resolved,
symlink-free path.

**Launch ordering.** `application(_:open:)` can fire before session restore has
finished. Incoming URLs are queued and processed only once the workspace has
restored — otherwise restore either overwrites them or buries them behind
restored tabs. A Finder-opened document always ends up the active tab. Opening
several files at once creates tabs in the order Finder supplies them, with the
first active.

**Recent Documents.**
`NSDocumentController.shared.noteNewRecentDocumentURL(_:)` populates the
standard Recents menu without adopting `NSDocument` anywhere, recovering one of
the capabilities §9.3 otherwise gives up.

## 10. HTML export

**The export is the preview.** An offscreen `WKWebView` renders the document
with the current effective settings, then the DOM is serialised and its
dependencies inlined. Preview and export cannot drift, because they are the
same artefact.

Produced file contains:

| Part | Treatment |
|---|---|
| Structure | serialised DOM, post-KaTeX, post-highlighting |
| Base CSS + settings | inlined in a single `<style>`, settings as `:root` custom properties |
| Body typefaces | **named font stacks, not embedded** — small files, and Apple's system fonts may not be redistributed |
| Maths | KaTeX markup plus **embedded KaTeX WOFF2 fonts** (~200 KB, OFL-licensed, only when the document contains maths) |
| Code highlighting | pre-rendered spans plus the theme CSS; no JavaScript needed |
| Local images | base64 data URIs |
| Remote images | left as URLs by default; option to fetch and inline |
| JavaScript | only for `margin` footnotes and collapsible callouts; omitted entirely when neither is present |

The result opens correctly from a file, an email attachment, or an archive,
with no network access and no sidecar files.

Also provided: **Copy as HTML** (fragment, for pasting into mail) and
**Print / Export as PDF** through the web view's print machinery with a
print stylesheet.

---

## 11. Appearance and accessibility

- The app follows the system appearance; the preview theme setting can force
  light or dark independently.
- Exports embed both palettes under `prefers-color-scheme` unless the theme is
  forced.
- Respect Reduce Motion (no smooth-scroll animation) and Increase Contrast.
- The editor is a standard `NSTextView`, so VoiceOver, Services, dictation and
  the Emoji picker work without special handling.
- Full keyboard operation: pane focus cycling, view-mode switching, tab
  navigation, settings.

---

## 12. Performance targets

| Operation | Target |
|---|---|
| Keystroke → source highlight, 10k lines | < 16 ms |
| Keystroke → preview updated, 5k lines | < 250 ms (120 ms debounce + render) |
| Open a 1 MB document | < 1 s to first paint |
| Scroll sync latency | < 1 frame at 60 Hz |
| Settings change → preview restyled | < 50 ms (CSS variables only) |
| Typography marks recomputed, 10k lines | within the §5.2 keystroke budget |
| Export a 5k-line document | < 2 s |

Parsing and HTML generation run off the main actor; only the final assignment
hops back, per the concurrency convention in `CLAUDE.md`.

---

## 13. Testing

`AppCore` is a library precisely so this is possible. swift-testing, run with
`make test`.

**Pipeline (golden files).** Fixture `.md` → expected `.html`, covering each
construct and each footnote mode. Fixtures live in `Tests/Fixtures/`.

**Preprocessor.** Front matter with and without trailing content; `---` that
is a genuine thematic break rather than front matter; footnote definitions with
multi-paragraph bodies; **the line-offset invariant** — for every fixture,
assert that each AST node's reported line matches the original file's line.

**Inline extensions.** Maths delimiters against adversarial input: currency
(`$5 and $10`), escaped `\$`, `$` inside code spans and fenced blocks, unclosed
delimiters, display maths spanning lines.

**Settings resolution.** Override merge; global change propagating to
non-overriding documents; revert-to-global; scope isolation.

**Fingerprinting.** Identical file; renamed; appended (must still match);
heavily edited (must fall below threshold); two unrelated files (must not
match); short files (skipped); the containment-vs-Jaccard case explicitly.

**Typographic substitution.** Context classification for every row of the
§6.2 table, including the broken-link case the AST misclassifies as prose.
Confidence assignment for each §6.3 case. **Idempotence** per §6.6: asserted on
every fixture, as a property test over generated documents mixing prose, code,
links, maths and front matter, as AST-stability for already-clean documents,
and as an explicit fixture for `---` in every structural position.

**Sync mathematics.** Interpolation as pure functions over synthetic anchor
maps, including empty and single-anchor edge cases.

**Visual.** `make shot` after each UI milestone, per `CLAUDE.md`.

---

## 14. Execution plan

Each milestone ends in something runnable and demonstrable.

### M0 — Shell
Replace the template's sample app. Single window, in-app tab bar (memory
only), split pane, `NSTextView` + `WKWebView`, open/save a file. Declare the
document types of §9.5 and route every entry point, with path deduplication.
**Done when:** a `.md` file opens from Finder, the Dock and `open`, lands as an
active tab, shows raw text both sides, saves — and opening it twice focuses the
existing tab instead of duplicating it.

### M1 — Pipeline core
`swift-markdown` integrated. Preprocessor with front-matter stripping and the
blank-line substitution rule. HTML renderer with `data-src-line`. Base CSS.
**Done when:** CommonMark, tables, strikethrough and task lists render
correctly; the line-offset invariant test passes.

### M2 — Extensions
Footnote extraction and all three placement modes. Maths via KaTeX. Callouts.
Wiki-links (unresolved for now). highlight.js.
**Done when:** the §1 definition-of-done document renders fully.

### M3 — Source highlighting
Line tokenizer, incremental re-highlight, the full §5.1 attribute table.
**Done when:** the same document is legibly coloured, monospace grid intact,
under the 16 ms keystroke target.

### M4 — Scroll sync
Anchor map, bidirectional interpolation, driver/follower loop prevention.
**Done when:** both directions track smoothly and cannot drift apart.

### M5 — Settings
Full §8.3–8.5 model, CSS custom-property mapping, scope-aware Settings UI,
live application.
**Done when:** every listed setting changes the preview immediately, and
global-vs-document scope is unambiguous on screen.

### M6 — Typographic substitution
Repair lexer and context classifier, the §6.2 rule table, confidence model,
the Fix Typography command in both automatic and confirm modes, and live
highlighting with per-occurrence fixes.
**Done when:** every §6.2 context classifies correctly — including a
smart-quoted link, which the AST reports as prose — and the idempotence
property test passes over the generated corpus.

### M7 — Persistence
Settings store, fingerprinting, session and tab restore, crash-recovery
drafts, external-change detection, vault index and wiki-link resolution,
and the per-document ignored-substitution list from §6.5.
**Done when:** a renamed *and* edited file reopens with its own settings, and
a force-quit loses nothing.

### M8 — Export
Offscreen render, DOM serialisation, asset inlining, KaTeX font embedding,
image base64. Copy as HTML; print stylesheet.
**Done when:** an exported file matches the preview in Safari with the network
off, and passes the §1 definition of done.

### M9 — Polish
Dark mode across both panes, performance pass against §12, accessibility
sweep, real app icon, keyboard shortcut review, error and empty states.

**Ordering rationale.** M1–M2 come before M3–M4 because the HTML anchor scheme
constrains the sync design. M6 needs both the source tokenizer from M3 and the
rule toggles from M5, so it cannot precede either. M5 before M7 because there
is no point persisting a settings model that is still changing shape. M8 is
last among features because it consumes the finished renderer rather than
duplicating it.

---

## 15. Decision log

| # | Decision | Rationale |
|---|---|---|
| 1 | `WKWebView` preview, native `NSTextView` editor | one rendering path shared with export; native typing feel retained |
| 2 | Single window, in-app tab bar | chosen for control over the tab strip; costs the `NSDocument` machinery listed in §9.3 |
| 3 | Extensions: front matter, callouts, wiki-links | Mermaid excluded (~1 MB of JS for an unneeded feature) |
| 4 | Export body fonts: named stacks, not embedded | small files; Apple system fonts are not redistributable |
| 5 | Wiki-links resolve against a configurable vault root | matches how the notes are actually organised |
| 6 | Export maths: embed KaTeX WOFF2 fonts | KaTeX HTML is unreadable without them; OFL permits embedding — the licensing objection in #4 does not apply |
| 7 | Explicit save plus crash-recovery drafts | only ⌘S touches the file; nothing is ever lost |
| 8 | Rendered pane on the **left** | as specified in the brief; a swap setting exists for the conventional arrangement |
| 9 | Per-file settings are sparse overrides, not snapshots | global changes propagate correctly |
| 10 | Fingerprint matching uses containment, not Jaccard | appending content must not lose a document's settings |
| 11 | Substitution classifies context lexically, not from the AST | the errors it repairs are the ones that destroy the AST structure (§6.1) |
| 12 | Substitution inside code defaults to confirm, not auto | a string literal may legitimately contain a typographic quote or dash |
| 13 | Structural dashes are excluded from substitution, with no toggle | `---` → `—` silently destroys thematic breaks and front-matter fences |
| 14 | Declares `net.daringfireball.markdown` at rank `Alternate`, not `Owner` | appears in *Open With* without hijacking `.md` from the editor that already holds it |

---

## 16. Risks and open questions

| Risk | Mitigation |
|---|---|
| Margin footnotes collide on dense pages | measure-and-push algorithm; automatic degradation to `afterBlock` below a width threshold |
| Preview flicker on every keystroke | anchor-restore first; keyed DOM morph if insufficient |
| Fingerprint false positives across boilerplate-heavy files | minimum-line floor; path always wins; containment tuned by test corpus |
| Web view scroll and TextKit layout use different coordinate models | interpolation isolated behind pure functions with dedicated tests |
| KaTeX cannot render some TeX | render the failure inline in red with the source visible, never silently blank |
| Substitution proposes a change the author meant to keep | per-document ignore list; low-confidence cases never auto-apply; a whole run is one undo step |
| Re-implementing `NSDocument` behaviour is underestimated | §9.3 scoped explicitly as M6 work, not polish |

**Open questions** — none blocking; sensible defaults chosen and recorded:

1. Equation numbering and `\ref` cross-references are out of scope for v1.
2. Maths delimiters default to all four forms; a setting can restrict to `$$`
   only if `$` proves troublesome in prose.
3. Table overflow defaults to horizontal scroll rather than shrinking text.
4. Remote images are not fetched during export by default (privacy, and it
   makes export offline-deterministic).
