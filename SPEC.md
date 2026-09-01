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
maths, footnotes in all three placement modes, fenced code in three languages,
callouts, a wiki-link and YAML front matter renders correctly — front matter
per the §3.4 setting, hidden by default — scrolls in sync, exports to a
self-contained HTML file that looks the same in Safari on a machine that has
the chosen typefaces, and reopens two weeks later, after being renamed and
edited, with its own settings intact. A *copy* of it opens with its own.

The same document can also be created from nothing: ⌘N, type, ⌘S, and every
mechanism above applies to it from that moment on.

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
  Markdown/       Preprocessor, Parser, RenderTree, Lowering, HTMLRenderer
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

### 2.4 Core types and ownership

M0 builds three types the rest of the spec refers to but never defines.
Settling them here removes most of M0's guesswork.

| Type | Isolation | Owns |
|---|---|---|
| `Workspace` | `@MainActor @Observable` | the single window: tab array, active tab, vault index, session save and restore |
| `TabModel` | `@MainActor @Observable` | one open document: its `Document`, scroll state, view mode, split ratio, **render generation** (§3.6) |
| `Document` | `@MainActor` | one file: text storage, path, encoding, line ending, dirty state, undo, resolved settings, draft journalling |

**`NSTextStorage` is the single source of truth for text.** There is no
parallel model string kept in sync beside it. `Document` owns the storage;
`TabModel` observes `processEditing` and drives both the synchronous
highlighter (§5.2) and the debounced render (§3.6).

**An external reload (§9.3) replaces the buffer with one
`replaceCharacters(in:with:)` inside a single coalesced undo group**, so a
reload costs one undo step rather than thousands. It invalidates the
highlighter's per-line entry-state cache wholesale rather than patching it, and
resets the render generation.

Views read `Workspace` and `TabModel` via `@Environment`, shadowing with
`@Bindable` for two-way bindings, per `CLAUDE.md`.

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
| **Maths** | not supported | extract in the preprocessor (§3.1) |
| **Footnote references** | not supported | extract in the preprocessor (§3.1) |
| **Wiki-links** | not supported | extract in the preprocessor (§3.1) |
| **Callouts** | not supported | recognised while lowering (§3.3) |
| Smart punctuation | **on by default** | switched off with `.disableSmartOpts` (§3.2) |
| Custom node types | **impossible** — `Markup` has internal requirements | lower to a render tree instead (§3.3) |

> **Front matter is not a graceful degradation.** `---` parses as a thematic
> break and the line beneath it becomes a setext H2. A file starting with
> front matter renders as visible garbage unless it is stripped first.

> **`Text` nodes are not raw source.** cmark decodes backslash escapes and
> character entities before a `Text` node exists, so `\$`, `&dollar;` and `$`
> all become the single character `$` in `Text.string` — and the string is
> shorter than the source it came from. Verified: `Escaped \$5 and $x^2$ real.
> Also \[not\] and a\*b and &dollar;9.` yields one `Text` node of 53 characters
> reported over a 64-column span. **Never scan `Text.string` for custom
> syntax.** §3.1 and §3.3 work from the original source instead.

### 3.1 Stage 1 — Preprocess (before `swift-markdown`)

**Everything MDViewer adds to markdown is extracted here, in raw source,
before the parser sees it.** Nothing custom is recovered from the AST
afterwards; §3.3 only restores what this stage recorded.

**Encoding.** A byte-order mark is read first and is conclusive. It has to be:
a UTF-16 file whose text is ASCII is half NUL bytes, so any binary heuristic
that runs *before* the BOM check refuses exactly the files it should open.
Failing a BOM, the file is read as UTF-8, then retried with a detected encoding
and opened with a banner naming it.

> **A detection result is only accepted when it also looks like text.**
> `NSString.stringEncoding(for:)` answers for any bytes at all — verified, 64
> random bytes in 0x80–0xFF come back as windows-1251 with
> `usedLossyConversion` false and not one replacement character. The lossy flag
> is necessary and nowhere near sufficient. A result carrying control
> characters, replacement characters, or no ASCII at all — no spaces, no line
> breaks, no markdown punctuation, which no real document of any language
> lacks — is refused as not decodable text rather than opened as mojibake.

**Line endings.** The BOM and the original terminators are recorded on the
document and reproduced on save, so ⌘S never rewrites every line of a CRLF
file. **Terminators are recorded individually when they disagree.** A uniform
file records its one style; a file with *mixed* terminators records the whole
sequence and replays it, because normalising it on ⌘S would rewrite every line
— the damage this recording exists to prevent, in the file where it is least
expected. Lines typed after the recorded ones take the file's dominant style.
Everything downstream sees LF only.

**A write is lossless or it does not happen.** `allowLossyConversion: true`
turns `café 😀` into `caf? ??` on the way to Latin-1, and an encode that fails
outright must never be papered over with empty `Data` — that truncates the
user's document to nothing and then clears its dirty flag. A character the
recorded encoding cannot represent stops the save, leaves the file exactly as
it was, and offers UTF-8 instead.

**Block state is computed first.** Before any extraction, the line-oriented
lexer of §5.2 runs once and labels each line with the block state it begins in:
in-fence, in-front-matter, in-HTML-block, or none. **Every** step below skips
lines not in the `none` state. Without this a line shaped like a footnote
definition inside a fenced block — routine in a document *about* markdown —
would be captured and blanked, deleting a line from the code block and
inventing a footnote.

**The offset-preservation rule.** Extracted constructs are replaced in place,
never deleted:

- extracted whole **lines** become empty lines;
- extracted **inline spans** are overwritten with filler of **equal UTF-8 byte
  length**, keeping the original delimiter bytes at each edge.

> **Columns are UTF-8 byte offsets, and the filler must be one byte.**
> Verified: `abcé *x*` reports emphasis at column 7 where `abcd *x*` reports 6.
> A multi-byte filler cannot pad a span of arbitrary byte length; a three-byte
> one shifts every later column on the line. The filler is **U+0011**, one
> byte, which cmark passes through verbatim.
>
> **The delimiters must survive too.** cmark decides emphasis from the
> punctuation class of the characters flanking a delimiter run, so replacing a
> maths span wholesale with letter-like filler silently destroys adjacent
> emphasis: `a $x$_em_ b` yields an `Emphasis`, but with a private-use run in
> place of the maths it collapses to one flat `Text` node. Keeping the literal
> `$` at both edges and filling only the interior reproduces the original
> ranges exactly — verified.

Extraction steps, all skipping non-`none` block states:

1. **Front matter.** If line 1 is exactly `---`, scan to the next `---` line.
   Capture the block and parse it as key/value pairs (a small scanner — no YAML
   dependency; nested structures are kept as raw text). Blank the lines.
2. **Footnote definitions.** Match `^\[\^([^\]]+)\]:\s*(.*)$` plus subsequent
   indented continuation lines. Capture per identifier, blank the lines, and
   parse each captured body as its own sub-document — recording the definition's
   **origin line**, which §3.3 needs to rebase the sub-document's coordinates.
3. **Inline constructs** — maths, footnote references and wiki-links — scanned
   in one pass and recorded as `(byteRange, kind, payload)`:
   - **Maths.** `$…$` and `\(…\)` inline; `$$…$$` and `\[…\]` display. A `$`
     opens maths only when not followed by whitespace and closes on a `$` not
     preceded by whitespace, so `costs $5 and $10` stays prose.
   - **Footnote references.** `[^id]`.
   - **Wiki-links.** `[[Target]]` and `[[Target|Label]]`.

   Scanning additionally skips code spans, link and image destinations,
   reference definitions, autolinks and inline-HTML tags. Without the
   destination exclusion, `[a](http://x/$y$/z)` would take a placeholder inside
   its URL and be corrupted with no warning.

   **Display maths spanning lines** is a line-range extraction, not an inline
   one: interior lines are blanked, a single placeholder run remains on the
   first line, and the record carries `(startLine, endLine, tex)`.

Recording wiki-links and footnote references *here* — rather than recovering
them from `Text` nodes later — also sidesteps a problem with no clean solution.
To emit HTML you must split a `Text` node, but its `string` is decoded and
shorter than the source it came from, so a source offset cannot index it and
cmark exposes no per-character map.

Output: `PreprocessResult { text, frontMatter, footnoteDefinitions,
inlineSpans, lineEnding, encoding }`.

### 3.2 Stage 2 — Parse

`Document(parsing: preprocessed, options: .disableSmartOpts)`.

> **cmark's SMART option is on by default and must be switched off.** Without
> `.disableSmartOpts`, `He said "hello" -- really --- ok...` parses to
> `He said “hello” – really — ok…` — verified. The preview and the export would
> then show curly punctuation whatever the source held, silently rewriting the
> author's text on export and making §6.5's "type straight, watch them get
> marked" flow invisible. **§6 must be the only thing in the system that ever
> changes a quote or a dash.**

Source ranges come free. Their columns are UTF-8 byte offsets (§3.1).

### 3.3 Stage 3 — Lower into the render tree

**swift-markdown's node types cannot be extended.** `Markup` carries an
internal `_data: _MarkupData` requirement, so no conforming type can be
declared outside the module — verified: `struct Callout: BlockMarkup {}` fails
with *"type 'Callout' does not conform to protocol 'Markup'"*. There is
therefore no `Callout`, `WikiLink` or `Math` **node**, and the renderer does
not walk the AST.

This stage lowers the AST into a **render tree**: a plain `Sendable` value type
that §3.4 walks, that the export reuses, and that may cross actor boundaries
freely — unlike the AST (§3.6).

```swift
indirect enum Block: Sendable {
    case heading(level: Int, inlines: [Inline], line: Int)
    case paragraph(inlines: [Inline], line: Int)
    case codeBlock(language: String?, code: String, line: Int)
    case list(ordered: Bool, tight: Bool, items: [[Block]], line: Int)
    case table(alignments: [Alignment], head: [[Inline]], rows: [[[Inline]]], line: Int)
    case blockQuote(blocks: [Block], line: Int)
    case callout(kind: CalloutKind, title: String?, collapsed: Bool?, blocks: [Block], line: Int)
    case mathDisplay(tex: String, line: Int)
    case footnoteDefinition(id: String, blocks: [Block], line: Int)
    case thematicBreak(line: Int)
    case htmlBlock(String, line: Int)
}

indirect enum Inline: Sendable {
    case text(String)
    case emphasis([Inline]), strong([Inline]), strikethrough([Inline])
    case code(String)
    case link(destination: String, title: String?, label: [Inline])
    case image(source: String, title: String?, alt: [Inline])
    case wikiLink(target: String, label: String?, resolved: Bool)
    case footnoteReference(id: String, number: Int)
    case mathInline(tex: String)
    case inlineHTML(String)
    case softBreak, lineBreak
}
```

Lowering does three things beyond the mechanical mapping:

- **Callouts.** A `BlockQuote` whose first paragraph begins with `[!TYPE]`
  (`NOTE`, `TIP`, `IMPORTANT`, `WARNING`, `CAUTION`, case-insensitive) becomes
  `.callout`. An optional title follows on the same line; `[!NOTE]-` and
  `[!NOTE]+` mark it collapsed or expanded. Unrecognised types stay
  `.blockQuote`.
- **Placeholder restoration.** Each inline span recorded in §3.1 is matched **by
  its byte offset**, never by scanning for filler runs — two adjacent spans
  would be indistinguishable — and emitted as `.mathInline`,
  `.footnoteReference` or `.wikiLink`. Footnote numbering is by order of first
  appearance; a reference with no definition lowers to `.text` and is reported
  as a warning.
- **Footnote bodies are rebased.** Each definition body was parsed as its own
  sub-document, so its blocks report lines from 1. Every `line` in a lowered
  footnote body has the definition's origin line (§3.1 step 2) added to it.
  Without this a footnote block claiming line 2 would land after a block at
  line 900, and §7.1's anchor array — which must be strictly monotonic for
  interpolation to work — would be corrupted.

### 3.4 Stage 4 — Render HTML

A recursive walker emitting an HTML string.

- Every **block** element carries `data-src-line` (1-indexed start) and
  `data-src-end`. This is the scroll-sync anchor set, and the export keeps it.
- **A footnote aside is not an anchor.** It is marked `data-footnote`, and
  §7.1's collector skips it *and* its interior — not merely the interior. The
  aside is emitted beside its reference but its body's lines are the
  definition's, which normally sit at the foot of the file, so counting it made
  the anchor array run backwards on an ordinary document; and under
  `endOfDocument` and `margin` the emitted aside is hidden, so it has no
  position to contribute at all. The aside's own `data-src-line` /
  `data-src-end` are therefore the *referring* block's, so the document's
  attribute sequence never goes backwards either, and the definition's real
  line is carried separately as `data-footnote-line` for §7.2's reverse mapping
  and the export; §4.2's morph shifts it along with `data-src-line` when a
  surviving aside moves. The aside also carries `data-footnote-number` (§3.5).
  Footnote-body blocks keep their rebased lines (§3.3).
- Code blocks emit `<pre><code class="language-x">` for highlight.js.
- Maths emits `<span class="math-inline">` / `<div class="math-display">`
  holding the raw TeX; KaTeX renders it in the web view.
- **Images and links resolve against the document's directory** over §4.1's
  custom scheme: a destination with no scheme and no leading `/` is rewritten
  to `mdviewer://doc/…` while rendering. Left alone it would resolve against
  the shell's own origin, so `![](pic.png)` would ask the app bundle for
  `pic.png` and 404. An absolute path or a `file://` URL becomes
  `mdviewer://file/…`; a fragment is left alone, and so is anything else with a
  scheme.
- Wiki-links emit `<a class="wikilink" data-target="…">`, plus
  `class="wikilink broken"` when the vault index has no match.
- **Front matter** renders per the `frontMatterDisplay` setting (§8.3):
  `hidden` (default), or `metadata` — a definition list in a
  `<header class="front-matter">` above the first block. A recognised `title`
  key sets the tab label, the exported `<title>` and the print header, and the
  filename moves to the tab's tooltip — which is then the only place left that
  says which file the tab holds. The title arrives with the render, so a tab
  that has not been shown yet still reads as its filename. No other key carries
  meaning in v1.
- **Raw HTML is preserved, less one element.** `<meta http-equiv="refresh">`
  navigates with no script and no click behind it, which is one
  `NSWorkspace.open` away from a previewed file opening a URL in the user's
  browser (§4.4). It is dropped; everything else the author wrote survives.

### 3.5 Footnote placement

Three modes. **This is the one rendering setting that changes the DOM rather
than the CSS**, so it does not travel §4.3's custom-property path and carries
its own latency budget in §12. Switching modes re-runs the whole pipeline: §3.6
discards the AST before returning, so there is nothing cached to re-render
from. That is affordable — a release-build parse of a 10,000-line document
takes tens of milliseconds, well inside §12's structural budget — and it keeps
the concurrency rule absolute rather than carving an exception into it.

Definitions are always *emitted* where `afterBlock` needs them — immediately
after the block holding each definition's first reference. The other two modes
hoist from there in JavaScript. Emitting at the deepest position and moving
outward is the only workable direction: CSS cannot reparent, and an element
that must end up inside a list item cannot be hoisted *into* one from a
trailing section.

| Mode | Mechanism |
|---|---|
| `endOfDocument` (default) | JS moves every `<aside>` into a trailing `<section class="footnotes">` as an ordered list, adding back-links. |
| `afterBlock` | No movement; the emitted position is the final one. |
| `margin` | JS moves each `<aside>` into the right margin, aligned to its reference, pushing later notes down to resolve collisions. |

**Where `afterBlock` places a nested reference.** An `<aside>` cannot sit
between `<tr>`s or usefully inside a `<td>` — nor between two `<li>`s, which is
not valid content for a list. The rule: insert after the nearest ancestor block
that is a direct child of the body — except inside a list item or blockquote,
where it goes at the end of the containing `<li>` or at the end of the
`<blockquote>`. A reference anywhere in a table places after the whole
`<table>`. A callout counts as a blockquote, including a reference in its own
title.

The position is therefore a **path** — the top-level block index plus the
chain of list items and blockquotes enclosing the reference — not a single
index, and it is read off the *finished* render tree rather than recorded while
lowering: a callout restructures the blocks it was built from, so an index
noted on the way down points at the wrong child. This matters beyond
`afterBlock`, because it is the position the other two modes hoist *from*.

**A note referenced only from another note's body** is discovered by lowering
that body, so both the body lowering and the placement pass iterate to a fixed
point. A note that refers to itself terminates on the first pass.

**Hoisting runs after the morph, not before it.** §4.2 diffs freshly emitted
HTML — in which asides are still at their `afterBlock` positions — against the
live DOM, where `endOfDocument` and `margin` have already moved them. Diffing
those directly would duplicate or delete the footnotes section. So the keyed
block set **excludes** hoisted asides and the footnotes section, hoisting is a
post-morph pass over changed blocks only, and any change to the *sequence* of
references (which renumbers) promotes the update to the structural path.

"Changed blocks only" is literal: hoisted copies are **keyed by footnote id**,
an unchanged note keeps its existing node — and any selection inside it — and
only ids whose aside or whose citations changed are rebuilt. When neither the
mode nor any note changed, the pass does nothing at all. Rebuilding every copy
on every apply cost 147 ms for 200 notes in `endOfDocument` and 1612 ms in
`margin` on a one-word edit elsewhere in the document, against §12's 250 ms for
the whole update. In `margin` mode the reads are batched: every reference
position and note height is measured, *then* every `top` is written, so one
layout serves the whole set rather than one per note (400 notes: 2233 ms
before).

**The trailing section is emptied, not just cleared of items.** Its separator
rule is painted by `#footnotes:not(:empty)`, so an empty `<ol
class="footnote-list">` left behind after the last note is deleted — or built
eagerly for a document that never had one — is enough to keep the host
non-empty and draw a hairline under the last block of a document with no
footnotes at all.

**Only `endOfDocument` gets its numbering from the `<ol>` it builds**, so the
other two modes carry the note's number on the aside itself, as
`data-footnote-number`, set while lowering and surfaced by a `::before`. The
margin clone is a copy of the aside, so it carries the number across. Without
it a block followed by several notes gave no way at all to tell which body
belonged to which superscript.

**A note cited twice gets one anchor and one back-link per citation.** The
first reference keeps the bare `fnref-<id>`; later ones are `fnref-<id>-2` and
so on, and each is marked `data-footnote-ref="<id>"`. Those ids are
**de-duplicated against the ones already emitted**: `fnref-a-2` is both the
second citation of `a` and the first citation of a note named `a-2`, and one
document may hold both — a collision takes the next free suffix. Two elements sharing one
id is invalid HTML — it would reach §10's export — and with a single back-link
returning from the second citation lands you at the first. `margin` mode aligns
a note with the **first** citation, the one it was numbered by.

**The `margin` threshold measures the preview pane's content width, not the
window's**, since the preview is roughly half the window in the default split.
The threshold is **660 px**: the body padding, a readable text column and the
note column with its gutter. It has to be a width a *half-window* pane actually
reaches — on a laptop a maximised window leaves the preview well under 900 px,
which would degrade the mode permanently and make one of the three settings
unreachable in practice. Below the threshold the mode degrades to `afterBlock`
and the pane shows a quiet indicator saying so — otherwise the setting simply
looks broken. The indicator explains where the notes went, so a document with
no notes to place does not show it.

**The threshold is re-tested on resize, not only on render.** Dragging the
split or resizing the window changes the answer with no render in sight, so
placement runs again — debounced — from §7.1's `ResizeObserver`, against the
mode as *requested* rather than the effective one: re-running from the
effective mode would leave a widened pane degraded for ever. Margin mode
re-measures on the same event, since the reference a note aligns with moves
whenever the text rewraps. The export (§10) renders at a stated fixed width and
emits margin-positioning JS that does the same on load and on resize in the
reader's browser, so an exported document degrades responsively instead of
freezing at export-time geometry.

### 3.6 Concurrency boundary

`Document` and every `Markup` type are **not `Sendable`** — verified under
Swift 6 language mode: *"type 'Document' does not conform to the 'Sendable'
protocol"*. No AST value may cross an actor boundary.

The whole pipeline — preprocess, parse, post-process, render — therefore runs
inside one `nonisolated` function that builds the AST, uses it, and discards it
before returning. Only a `Sendable` value crosses back to the main actor:

```swift
struct RenderResult: Sendable {
    let html: String
    let anchors: [Anchor]              // (line, elementID) for §7
    let frontMatter: [String: String]
    let warnings: [Warning]
}
```

The render tree of §3.3 *is* `Sendable`, so it is what crosses back inside
`RenderResult` and what the export reuses.

This also settles §6.1: where that section says the AST corroborates the lexer,
it means the classifier re-parses on its own side. It never receives nodes from
the render pipeline.

**Ordering and cancellation.** `TabModel` owns a monotonically increasing
**render generation**. Each debounce fires a `Task` stamped with the current
generation; a new edit cancels the in-flight task and increments it. A
`RenderResult` arriving with a stale generation is dropped. Without this, a
slow render of an older revision can land after a fast render of a newer one
and morph the DOM backwards — a race that only appears on large documents, and
so is stated in M1's done-when rather than left to be discovered.

---

## 4. Preview pane (left)

### 4.1 Asset loading

A `WKURLSchemeHandler` registered for `mdviewer://` serves:

- `mdviewer://app/…` → files from the bundle (KaTeX, highlight.js, CSS)
- `mdviewer://doc/…` → files relative to the current document's directory
- `mdviewer://file/…` → an absolute path the document named itself

This avoids temp files, resolves images anywhere on disk (the app is
unsandboxed), and sidesteps `file://` origin restrictions.

**A `doc` path must not escape the document's directory.** Both the root and
the candidate are put through `resolvingSymlinksInPath()` *before* they are
compared, and compared by path component: `standardizedFileURL` folds `..`
lexically but follows no link, so one symlink under the document's directory
would otherwise serve any file on disk, and a raw string prefix puts
`/…/notes-private` inside `/…/notes`. The `file` host carries no such check —
the author wrote that path out, and it is not a relative reference escaping
upward.

Assets are read **off the main actor** and capped at 64 MB. A synchronous read
on the main actor blocks the UI for as long as the volume takes to answer,
which for a network mount is unbounded; a stop can arrive while the read is in
flight, so the task is re-checked for liveness before it is replied to.

For an **untitled document** (§9.6) there is no directory to resolve against.
`mdviewer://doc/…` then fails closed: relative images render as a placeholder
with a tooltip explaining that the document must be saved first. Absolute paths
and `file://` URLs — which §3.4 rewrites to the `file` host — still resolve.

**The shell is served with a Content-Security-Policy header.** A markdown file
is untrusted input and §3.3 preserves its raw HTML, so a document can put any
element it likes into the DOM; and one web view serves every tab, so script a
document manages to run would outlive a tab switch while the doc root re-points
at the next document. The policy is `default-src 'none'` with `script-src`
naming the app host and **no `'unsafe-inline'`** — which is what makes an
`<img onerror=…>` inert — `connect-src 'none'`, `img-src mdviewer: data:`, and
`style-src` keeping `'unsafe-inline'` because KaTeX positions every glyph with
a `style` attribute. It arrives as a header rather than a `<meta>` tag, which
is honoured only once the parser reaches it. The shell is also **reloaded on a
tab switch**, so nothing one document ran survives into the next.

### 4.2 Update strategy

Typing does **not** reload the web view. The pipeline runs off the main actor
(§3.6), debounced 120 ms.

**Updates are a keyed morph of top-level blocks, not a body replacement.**

**Identity is the content hash alone.** `data-src-line` is explicitly *not*
part of the key: pressing Return shifts the line of every block below the
caret, so a line-derived key would mark the entire remainder of the document
changed on one of the commonest keystrokes — producing exactly the whole-body
re-typeset the morph exists to prevent.

The update is an LCS (Myers) diff over the sequence of content hashes.
Surviving blocks keep their DOM nodes and have `data-src-line` patched as a
cheap attribute write; only genuine inserts, removals and replacements touch
the DOM. Two identical blocks with the same hash are disambiguated by document
order, which the diff supplies. This is specified as the
primary strategy rather than an optimisation, because everything else in this
section depends on it:

- KaTeX and highlight.js run over **replaced blocks only** — with a whole-body
  swap every node is newly inserted, so both would re-typeset the entire
  document on every keystroke and the §12 budget would be unreachable;
- the §7.1 anchor map is patched for the changed range instead of rebuilt;
- preview text selection, the browser's find state, collapsed-callout state
  and margin-footnote layout all survive an edit elsewhere in the document,
  where a body swap would silently destroy them.

Scroll position is preserved by re-anchoring across the morph: before applying,
record the `data-src-line` of the topmost visible block and the offset within
it; after applying, scroll back to it.

A **structural change** — switching footnote placement (§3.5), toggling code
line numbers or image captions, or changing the highlight.js theme — re-emits
the whole body and accepts the loss, since these are deliberate user actions
rather than keystrokes. §12 budgets them separately. **Save As is one of
them**: it re-points `mdviewer://doc/…` at a new directory, and the morph reuses
the very nodes holding the images that failed against the old one, so nothing
short of reloading the page fetches them again (§4.1).

**Everything the app believes about the DOM is dropped when a load starts.**
A tab switch is a load, and two switches a few milliseconds apart leave two of
them in flight: the superseded load's `didFinish` arrives against a page the
next one is about to discard. Recording what had been applied to it left the
arriving page looking up to date, and the pane stayed blank for the rest of the
session. So the record of applied keys is cleared on
`didStartProvisionalNavigation`, a `didFinish` for a superseded navigation is
ignored, and the one that is not re-sends the document in full.

### 4.3 Settings as CSS, and the settings that are not

Most rendering settings are CSS custom properties on `:root`. Changing one sets
properties via JavaScript — no re-render, no re-parse, instant. The same
property block is written into the export.

**Five settings are not custom properties** and must not be routed through
this path, because they change the DOM or swap a whole stylesheet:

| Setting | Why |
|---|---|
| Footnote placement | moves elements between parents (§3.5) |
| Front-matter display | inserts or removes a `<header>` (§3.4) |
| Code block line numbers | adds or removes per-line elements |
| Image captions from alt text | inserts or removes `<figcaption>` |
| Syntax highlighting theme | an entire stylesheet, not a variable |

These trigger the structural-change path in §4.2. §8.3 marks them, and §12
gives them their own budget.

### 4.4 Navigation policy

A `WKWebView` navigates in place by default, so without a policy a single click
on an external link replaces the rendered document and the app has no way back.
A `WKNavigationDelegate` therefore allows **only the shell document itself and
in-page fragments of it**. `mdviewer://` is not blanket-allowed: §3.4 rewrites
a relative link to `mdviewer://doc/…`, and letting that navigate would throw
the rendered document away just as surely as an external one. Everything else
is cancelled, and only a link the reader actually **clicked**
(`navigationType == .linkActivated`) is then routed anywhere. A document is
untrusted input and the CSP has no say over `<meta http-equiv="refresh">`,
which navigates with no script and no click and arrives as `.other`: without
that check, previewing a file was enough to open any URL in the user's browser.
§3.4 also drops meta-refresh elements from the raw HTML it preserves, so the
navigation is never attempted at all. What survives the check is routed:

| Target | Behaviour |
|---|---|
| `http(s)://…` | opened in the default browser via `NSWorkspace.open`; the preview never navigates |
| `#fragment` | scrolls within the preview; also the footnote back-link mechanism |
| `mdviewer://doc/…` | the file it names opens as a tab per §9.5, including deduplication |
| Wiki-link, resolved | opens that file as a tab per §9.5, including deduplication |
| Wiki-link, unresolved | offers to create the file at the vault-relative path, then opens it |
| `mailto:` and other schemes | handed to `NSWorkspace.open` |

In the **exported** HTML there is no app to route to, so wiki-links emit a
relative `href` to the target's path with the `.md` extension rewritten to
`.html`, on the assumption that a linked set is exported together. An
unresolved wiki-link exports as a `<span>`, never a dead `<a>`.

---

## 5. Source pane (right)

An `NSTextView` (TextKit 2) with a custom highlighter.

**Plain text only.** `NSTextView` defaults to rich text, so a paste from Pages,
Word or a browser would carry that source's fonts, sizes and colours straight
into the buffer — visibly breaking the brief's "no font size changes on the
right". The view sets `isRichText = false`, `importsGraphics = false` and
`allowsImageEditing = false`, and every paste is a plain-text paste. The only
attributes in the text storage are the base attributes below and the ones the
highlighter puts there.

**The base attributes are the editor's, not the file's.** A decoded file is a
plain `String`, so its storage arrives with no attributes at all — and text
carrying no `.foregroundColor` is drawn in black, which against
`textBackgroundColor` on a dark appearance measured 1.26:1 against WCAG's 4.5:1
(§11). One editor serves every tab (§2.4), so a colour set once on the *view*
reaches only whichever document happened to be bound at the time: the base font
and `NSColor.textColor` are stamped onto the storage on every bind that
repaints instead. They are semantic colours, so they re-resolve when the
appearance changes with no redraw hook in the path, and being attribute-only
edits they neither bump `revision` nor dirty the document. §5.1's tokenizer
layers its per-construct attributes over these, so it never has to name a
colour for "no token here".

The floor is what covers the lines the highlighter has not settled yet (§5.2):
a character with no `.font` at all falls back to 12-point Helvetica, which is
both the wrong colour and the wrong line height. A bind that *reuses* the
per-document cache skips it, because stamping attributes over the whole storage
flattens it to one run and would wipe exactly the colouring the cache exists to
keep.

**Find is enabled** (`usesFindBar = true`) — but that only puts the bar in the
scroll view. SwiftUI contributes no Find menu, so the app supplies its own
⌘F / ⌘G / ⌘⇧G / ⌘E, each sending `performTextFinderAction:` down the responder
chain with the action in the sender's tag; without them nothing could open the
bar at all. This is navigation, not formatting — the brief excluded formatting
toolbars and insert-widgets — and a tool targeting 10,000-line documents needs
some way to move around one. Find covers the **source pane only**: the menu
items are disabled in Rendered Only, where no `NSTextView` exists to answer
them. (This paragraph previously claimed ⌘F in the preview routes to
`WKWebView.find(_:configuration:)`. It never did — the whole-app review found
an enabled menu item with nothing behind it — so the claim is withdrawn rather
than left standing. Searching rendered text is a real gap, deferred, not a
non-goal.) A heading outline is out of scope for v1.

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

**Every block-level decision is `LineScanner`'s.** Fence open and close, front
matter, HTML blocks, thematic breaks and setext underlines are decided by the
same state machine the preprocessor runs (§3.1), not by a second set of
predicates in the tokenizer: two implementations of "is this a fence?" disagree
sooner or later, and when they do the two panes disagree in front of the user.
A setext underline is the one construct a line-local pass cannot see on its own
— `---` under a paragraph is a heading, `---` anywhere else is a rule — so the
scanner's open-paragraph flag is threaded in with the block state, and the
highlighter repaints the title line above once the underline turns up.

**The dimmed colour is content.** It carries heading hashes, emphasis markers,
fence markers, table pipes, delimiter rows and link URLs, so it clears §11's
3:1 against `textBackgroundColor` like every other colour here — measured
composited over the background, since a partly transparent colour scores
absurdly well against it otherwise.

### 5.2 Performance and invalidation

Highlighting is **not** driven by the AST — waiting on the debounced parse
would make typing feel laggy. A line-oriented tokenizer runs synchronously on
`NSTextStorage.processEditing`.

**Per-line entry state.** Every line caches the block state it *begins* in:
in-fence (with the fence token and its indent), in-front-matter, in-HTML-block,
in-list-continuation, or none. Re-scanning only the edited paragraph is wrong
whenever an edit opens or closes a fence — opening a fenced block at the top of
a file changes the class of every line beneath it, and with no carried state
the rest of the document keeps stale colouring indefinitely. The same bug would
reach typography marks (§6.5), which ride this pass.

The rule is therefore: **re-scan forward from the edited line until the
recomputed entry state matches the cached one, then stop.** In the common case
that terminates within a line or two.

Three things bound that rule, and each of them is a bug without the others:

- **The whole edited range is invalidated, not its first line.** A paste
  rewrites every line it covers, and the cached state of a rewritten line is
  meaningless — left in place, the scan converges inside its own edit and the
  rest of the pasted text is never painted at all.
- **The convergence test is "past the edit *and* against a known state".**
  Lines spliced in by an edit carry no state rather than a default one, which a
  converged line is otherwise indistinguishable from.
- **Convergence does not retire unpainted lines.** Matching states prove the
  lines below are *consistent*, not that anything ever drew them, so a pass that
  began with an unfinished tail goes on painting it. There is no scroll hook to
  rescue those lines later.

**The line model is spliced, not rebuilt.** Line starts are recomputed only
between the line above the edit and its end, and the tail is shifted by the
change in length: rebuilding the table over the whole buffer puts an O(n)
prefix in front of an O(1) scan, which measured 35 ms per keystroke on 40,000
lines. Lines break on LF, CRLF and a lone CR — the three `LineScanner` and
cmark honour — because a CR left inside a line body stops a fence from ever
closing and paints the rest of the file as code.

**Front-matter extent is invalidation.** The block's bounds are not part of any
line's state, so a change to where it opens or closes repaints from line 0;
front matter is bounded (§13), so that is cheap.

The worst case — a fence toggled at line 1 of a 10,000-line file — re-scans
everything, so it is kept off the keystroke path: the visible range is scanned
synchronously, and the remainder in chunks across subsequent run-loop turns,
each chunk bounded by elapsed time rather than a line count. A fence toggle
therefore repaints what the user can see immediately and settles the rest
without blocking typing.

**The cache belongs to the document (§2.4), and a tab switch reuses it.**
Discarding it on every bind makes the cache worthless: a 5 MB document then
repaints on every switch, which froze the main thread for about four seconds
inside `NSMutableRLEArray`. Painting merges each line's overlapping tokens into
one dictionary per run and sets each run once, for the same reason — layering
them with `addAttributes` splits the storage's run array once per token.

Full scan on load only.

Target: under 16 ms per keystroke for the synchronous visible-range pass on a
10,000-line document. Lines beyond a few thousand UTF-16 units get block-level
treatment only: the inline pass's close-delimiter searches are linear in the
line, and one pathological line would otherwise be re-tokenized on every
keystroke.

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
| **punctuation before, letter after** (`he said--"hello"`) | opening quote | high |
| **punctuation before, whitespace after** | closing quote | high |
| `'90s`, `'tis` — elision vs opening single quote | closing form proposed | **low** |
| unbalanced quote within a paragraph | best guess proposed | **low** |

The two punctuation rows exist because a dash substitution can change the
character immediately before a quote; without them that quote would be
unclassified before *and* after, which §6.6 relies on not happening.

Automatic mode applies **high-confidence substitutions only**. Low-confidence
ones always surface for confirmation, in both modes.

**Pairing.** Quote direction is derived from the character classes on either
side, per the table — not from an open/closed counter walking the paragraph.
This matters for §6.6: a positional function gives the same answer on a second
pass, whereas a counter would drift once any quote in the paragraph changed
form. Already-curly quotes are read as quotes for the purpose of classifying
their neighbours, but are not themselves rewritten unless the optional
*normalise existing curly quotes* rule is enabled (off by default, so the tool
never fights a deliberate choice).

### 6.4 Mode 1 — the substitution command

**Format ▸ Fix Typography…** (⌃⌘T, provisional). Scope is the whole document,
or the selection when one exists — both are offered, with selection
preselected if there is one.

Two behaviours, remembered as a setting:

- **Apply automatically** — every high-confidence substitution in scope is
  applied as a *single* undoable action, followed by a summary:
  *"47 changes: 31 quotes, 16 dashes. 4 skipped as ambiguous."*
- **Confirm each** — a sheet walks the substitutions showing before/after in
  context, offering **Apply**, **Skip**, **Apply All Like This** (same rule and
  same context type), and **Ignore In This Document**.

Context is classified across the **whole document even when the scope is a
selection**: whether a line sits inside a fenced code block depends on lines
above it, which may lie outside the selection. Classify globally, filter the
resulting substitutions to the scope.

Substitutions are applied **back to front by offset** so earlier ranges stay
valid as lengths change (`--` → `–` shrinks by one, `–` → `--` grows by one),
and **dashes are applied before quotes**, so quote classification sees final
neighbouring characters. No substitution alters the line count, so §3.1's
offset-preservation invariant and scroll synchronisation are unaffected.

### 6.5 Mode 2 — live highlighting

A toggle, **View ▸ Highlight Typography**, marks every character the tool would
change, using a distinct underline that does not collide with the §5.1
attribute set. It rides the incremental pass of §5.2 — including that section's
per-line entry state, without which a mark inside a fence would be misclassified.

**Live marks are purely lexical.** §6.1's AST corroboration is unavailable
here: the AST is produced by the debounced off-main pipeline and, per §3.6,
never crosses back. Live marks therefore use the repair lexer alone and are
*lower fidelity than the command's* — specifically, a construct the lexer only
recognises with AST agreement is not marked live. The command in §6.4 remains
the authority, and the count in the toolbar is the count of lexer-confident
marks only. Saying this plainly is better than implying a parity the
architecture cannot deliver.

Per-occurrence interaction:

- click a mark → popover showing before/after, with **Fix** and **Ignore**;
- ⌃⌘] and ⌃⌘[ move to the next and previous suggestion;
- ⌃⌘⏎ applies the suggestion at the caret without leaving the keyboard;
- the toolbar carries a live count, which doubles as the *fix all* control.

This is the flow that makes the intended workflow work: type with straight
quotes, watch them get marked, convert them with a keystroke while editing.

**Ignores are keyed by content, not position.** A character offset is
invalidated by the first applied substitution — dashes change length — and by
any edit above it, so offset-keyed ignores would silently expire and
re-propose, breaking idempotence in practice. An ignore is stored as `(rule id, the exact character, a normalised window of
16 characters either side)` and matches anywhere that window recurs.

**Normalisation is class-folding, and it is what makes the guarantee hold.**
Every quote character in the window folds to one sentinel, every dash run to
another, and whitespace collapses. Without this the window is *not* invariant
under the tool's own output: applying a substitution near an ignored occurrence
would rewrite that occurrence's window, the ignore would stop matching, and the
suggestion would be re-proposed — so `apply(apply(x)) ≠ apply(x)` exactly in
the non-empty-ignore-list case §6.6 claims to verify. Folding precisely the
classes substitution can alter is what §6.6's premise 2 already establishes for
classification, applied here to keys. The list lives in the §9.1
record as `ignoredSubstitutions`.

### 6.6 Idempotence

`apply(apply(x)) == apply(x)` is a hard requirement, guaranteed by construction
and verified by test.

**By construction:**

1. Substitution is a **pure function of position**. Each candidate's
   replacement is computed from its context and the character classes around
   it, never from an accumulating state machine (§6.3), so a second run
   recomputes the same answer.
2. Replacements are **class-preserving**: a quote is only ever replaced by a
   quote, a dash by a dash, and no character of any other class is inserted or
   deleted. Length *may* change — `--` → `–` shrinks by one — so the invariant
   is not "the text length is stable" but the stronger and more useful **no
   substitution changes the character class of any position a classifier
   consults**.
3. Because a dash *is* a character a quote classifier consults, dashes are
   substituted before quotes (§6.4) and §6.3 carries explicit
   punctuation-before rows. A dash-adjacent quote therefore classifies
   identically before and after the dash changes, and the second pass agrees
   with the first.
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
- the invariant is asserted with a **non-empty ignore list**, not only on
  virgin text, since ignores are part of the function's input;
- dashes abutting quotes on either side are a dedicated fixture, being the case
  premise 3 exists to cover;
- for documents that already parse cleanly, applying the tool leaves the AST
  structurally identical — repairs only ever *add* structure, never remove it;
- an explicit regression fixture covers `---` in every structural position.

---

## 7. Scroll synchronisation

### 7.1 Anchor map

**Preview side.** JavaScript collects `[data-src-line]` elements into a sorted
array of `(line, endLine, offsetTop, height)`, skipping any `[data-footnote]`
aside entirely — the aside itself as well as its interior (§3.4). Nested blocks
that repeat their parent's line collapse to one entry. The array must be
strictly monotonic; §13 asserts it on a footnote-heavy fixture, in every
placement mode.

**The extent is part of the anchor, not decoration.** `endLine` comes from
`data-src-end` and `height` from the rendered box, and §7.2 needs both: a
block's own height is what the fraction *inside* it is scaled by. Collecting
the height and interpolating on `top` alone maps a paragraph written on one
source line — the normal style for anyone who does not hard-wrap — onto a
fraction of one line gap, so the follower stalls and then lurches; measured at
roughly a 50:1 swing in follow velocity.

The map is not built once "after each render" — several things move content
*without* a render, and each one silently invalidates it:

| Event | Why it moves content |
|---|---|
| KaTeX finishes typesetting | equations resize from raw TeX to laid-out maths |
| highlight.js finishes | code blocks gain elements and can rewrap |
| An image finishes loading | images stream in asynchronously over the custom scheme |
| A web font finishes loading | metrics change document-wide |
| A CSS custom property changes (§4.3) | restyles with no render at all |
| Margin footnotes reposition (§3.5) | notes displace surrounding content |

Map maintenance is therefore **event-driven, not render-driven**: it is
invalidated by each keyed morph (§4.2), by KaTeX and highlight completion, by
`ResizeObserver` of the content element, by image and font load, and by applying
CSS variables — and rebuilt off the scroll path, below. Patching only the
morph's changed range is the further optimisation the 6 ms measurement does not
yet make necessary; the invalidation points are the same either way.

**One observer serves both this
and §3.5's placement threshold** — it watches the root element as well as the
content element, because the threshold measures the pane while `#content` stops
growing at `--measure` — and its callback is debounced, since a live drag
delivers a notification per frame. A rebuild is one pass over block
elements — 6 ms on a 10,000-line document — so the correctness cost of
rebuilding too often is far below the cost of scrolling against a stale map.
It is nevertheless **scheduled off the scroll path**: an invalidation queues the
rebuild for the next rendering opportunity (falling back to a timer, because
`requestAnimationFrame` does not fire in a web view that is not being
composited), so the scroll handler finds a warm map instead of paying 6 ms
inside a frame. A scroll that beats the callback still rebuilds synchronously;
correctness first.

**Editor side.** Deriving `(line, yOffset)` from TextKit 2 is *not* free, and
the spec should not pretend otherwise: `NSTextLayoutManager` lays out lazily
around the viewport and reports estimated geometry elsewhere, so on a
10,000-line document an arbitrary line's y-offset is neither O(1) nor exact.

The editor therefore maintains its own cache of `(line, yOffset)` for the
laid-out region, built by enumerating layout fragments and extended on demand
with `ensureLayout` for the small range interpolation actually needs. Outside
the laid-out region, estimated geometry is used and the result is treated as
approximate — acceptable, because the target of a scroll is by definition about
to be laid out.

One layout fragment is one source line, and its frame is that line's own extent,
so the editor's cache has exactly the shape the preview's map has: a block, then
the gap to the next. Both sides therefore run **the same interpolation over the
same kind of array** — `ScrollMap` in Swift, its mirror in `bridge.js` — which
is what makes §13's parity assertion mean anything. A parity test against an
interpolator the app does not use proves nothing.

The window is invalidated on an edit, on a rebind, on a change of container
width, and on each pass of §7.3's settling loop, where the whole point is that
the fragments have moved.

### 7.2 Mapping

Both directions interpolate linearly, so scrolling stays smooth rather than
snapping block to block. The map is a list of **knots**: a block's first line at
its top, and the first line *past* it at its bottom. Inside a block the fraction
runs over the block's own `[top, top + height]`; between blocks it runs over the
gap, which is what the source spends its blank lines on. The two rules meet at a
shared point, so the map is one continuous piecewise-linear function.

The last block's bottom knot is the **terminal anchor**. Without it everything
below the last block's top is unmapped, and the final block breaks in both
directions: a document ending in a 400-line fence reports the fence's first line
for any position inside it, and a one-block document pins the editor at line 1
for ever.

Nested blocks repeat and overlap their parent's span, and a block inside a
collapsed callout is `display: none` and reports a zero box, so the knot
sequence is **filtered into a monotone one** rather than trusted. Where two
blocks share a line the lower one wins — the next sibling's top, not the
previous sibling's bottom.

- **Editor → preview**: topmost visible line + fractional progress through its
  block → interpolate → set `scrollTop`.
- **Preview → editor**: `scrollTop` → interpolate → line → editor y-offset.

**The line crossing the bridge is 1-indexed**, the origin of `data-src-line`
(§3.4). The editor's own line *index* counts from zero, and handing that across
leaves every line one out in both directions — stable, so no round-trip test can
see it. §13 asserts on the text on screen instead.

**Both ends are aligned, not just the tops.** Sync aligns tops, so the pane
needing fewer pixels per line runs out of document first and its last sections
are unreachable from the other pane — measured at four whole sections. When the
driver is at its own scroll limit it asks the follower for *its* limit rather
than for a line. The source pane also clamps every target it is given:
`NSClipView.scroll(to:)` does not constrain the origin, and an unclamped target
strands the last line mid-pane above empty space, a position the reader cannot
produce.

**Every line the page can emit must be reachable in the editor**, the terminal
one past the last block included. A line starting at the very end of the storage
has no layout fragment to measure; the end of the pane is the answer there,
rather than ignoring the request.

**Interpolation runs inside the web view for the editor-driven direction.**
Sending a target line over the JS bridge and letting the page interpolate costs
one message; pulling the whole anchor map across to interpolate in Swift costs
a round trip per frame. The bridge crossing is the reason §12 states sync as a
bounded lag rather than a sub-frame guarantee.

### 7.3 Loop prevention

A pane becomes the **driver** on direct user input. The follower's scroll events
are ignored while a programmatic scroll is in flight. Without this, floating-point
drift makes the panes walk away from each other.

**Genuine user input takes the wheel immediately**; the 250 ms idle timer is
kept only as a backstop for events neither pane can classify. A gesture refused
inside the window was dropped and never reconciled, so the panes stayed wherever
the refusal left them — and trackpad momentum holds the wheel far longer than
250 ms anyway. Each pane therefore says what it knows about the event behind the
scroll:

- the **source pane** stamps the reader's input from `scrollWheel` (momentum
  frames included), the live-scroll notifications a scroller drag posts, and
  `keyDown`/`mouseDown`. The bounds notification arrives after the event that
  caused it, so the verdict is a short freshness window rather than a flag;
- the **page** stamps `wheel`, `keydown` and the pointer events, and reports
  `user` with each scroll.

**A pane must not report its own scroll**, and a flag alone cannot say so: the
bounds notification is delivered on the same run-loop turn the flag is cleared
on, and whichever wins is a matter of load. The source pane therefore also
remembers the offset it last asked for, and a bounds change that lands on it is
its own whenever it arrives.

**Nor may a pane report a scroll the *content* caused.** Re-anchoring across a
morph (§4.2), and any placement or restyle that shortens the document and makes
the browser clamp `scrollY`, fire the page's scroll listener with nothing
programmatic in flight: the page became driver and moved the source pane
although nobody had touched the preview — switching footnotes to margin mode
drove the editor from line 357 to 338. The programmatic counter is therefore
raised around all of it.

**A held target belongs to the reader to cancel.** The source pane re-asserts a
target it was given while TextKit's estimates settle (§7.1); the reader's own
input releases it at once, *before* the driver test rather than after, since the
test can refuse — with sync off (§7.4) it always does — and a target that
survives the refusal simply undoes their scroll. Motion that is not the reader's
does not release it: laying an incoming document out clamps the clip origin
repeatedly, and treating that as the reader cancelled the tab-switch restore
described next.

**A tab switch re-asserts the line, not the pixels.** The shell is reloaded on a
switch, so the preview starts at the top while the source restores its own
position; the driving pane's line is stashed on the tab and re-asserted in both
panes once the first render has been applied. It has to be a *line*: TextKit 2
re-estimates heights while a tab is away, so the same offset read as line 183.5
going out and 151.1 coming back. The clamps a rebind provokes are delivered
synchronously, from inside the rebind, and must not be stashed over the position
about to be restored.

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

**Scope follows the active tab.** Settings is a separate window from the tabbed
main window, so switching tabs re-targets the selector live and the document
name in the header updates with it. An in-progress edit is committed to the
document it was made against before the switch, never carried across. Settings
opens with **Global defaults** selected — the safer default, since the
alternative silently creates per-document overrides the user did not intend.

### 8.3 Rendering settings

These drive both the preview and the export.

Five settings below are marked ⚙: they change the DOM rather than a CSS
variable, so they take §4.2's structural-change path and §12's separate latency
budget instead of §4.3's instant custom-property path.

**Every typeface setting resolves to a CSS font *stack*, not a bare family
name.** A locally-installed face named alone would export a stack no other
machine can satisfy, and the reader's browser would fall back silently —
breaking §1's promise that the export matches the preview. The picker offers a
curated list (system serif, sans and mono, plus the common Apple faces), each
mapped to a vetted stack ending in a generic family; the generated stack is
shown and editable as free text for anything else. §1's "looks the same in
Safari" holds unconditionally only on a machine that has the chosen face.

**Page** — theme (auto/light/dark); background and text colour per theme;
content max width; page padding; text alignment; hyphenation; front-matter
display ⚙ (`hidden` by default, or `metadata`, per §3.4).

**Body text** — typeface; base size; line height; paragraph spacing;
first-line indent (off by default); letter spacing.

**Headings** — typeface (or inherit); sizing by modular scale ratio or explicit
per-level sizes; weight; colour; space above and below; line height; optional
automatic section numbering.

**Code** — monospace typeface; size relative to base; inline-code background,
padding, radius and colour; block background, border, radius and padding;
syntax theme ⚙ (light and dark); line numbers ⚙; wrap vs horizontal scroll;
tab width.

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

**Images** — max width; alignment; caption from alt text ⚙; border, radius,
shadow.

**Maths** — display alignment (centred or left); size relative to base;
equation numbering; space above and below display maths.

**Footnotes** — **placement ⚙ (margin / after-block / end-of-document)**; marker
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
| smart insert/delete | a space is added or removed around a pasted word — inside `[label](url)`, a code span or a maths span, that is a syntax change |
| automatic text completion | inserts a whole word into identifiers, link destinations and TeX |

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
  "overrides": { "footnotePlacement": "margin", "baseFontSize": 17 },
  "ignoredSubstitutions": [
    { "rule": "prose-quote", "char": "\"", "window": "…the word \"as-is\" stays…" }
  ]
}
```

`ignoredSubstitutions` holds §6.5's content-keyed ignores. A record exists only
for a document that has been saved at least once — see §9.6.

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
   most recently opened — then disambiguated by the copy test below.
3. Otherwise global defaults, and a new record is created on first override.

**Copy versus rename.** A fingerprint match is ambiguous: the file may be the
record's document under a new name, or a *copy* of it. Duplicating a template,
or `report.md` → `report-v2.md`, matches just as strongly as a rename. Blindly
reassigning the record's path would transfer the original's settings to the
copy — and reopening the original would steal them back, leaving two documents
fighting over one record forever and neither able to hold distinct settings.

Before adopting a match, therefore, **stat the record's stored path**:

- the stored path still exists and still fingerprint-matches its own record →
  this is a **copy**. Clone the record: new UUID, new path, same overrides, and
  leave the original untouched.
- the stored path is gone → this is a **rename**. Reassign as before.
- the stored path exists but no longer matches its own record → also treat the
  opened file as a **copy** and clone. This arises whenever the original was
  edited externally since the record was written, which §9.3 permits without a
  save. Cloning is the conservative branch: it never strips settings from a
  file that is still there.

A record's fingerprint is also refreshed after an external reload (§9.3), not
only on open and save, so this third case stays rare rather than becoming the
norm for any file edited elsewhere.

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
and selection persist across launches. **Selecting a tab scrolls it into
view**, wherever the selection came from — with the strip full, cycling moved
the document with no visible selected tab at all.

Choosing an in-app tab bar over `NSDocument` means autosave, Versions and
external-change detection are ours to implement. §9.3 is that work; it is not
optional polish. Recent Documents is the one exception — see §9.5.

**Saving.** ⌘S writes; nothing else touches the file. A dot marks unsaved
changes; closing a dirty tab prompts. **The dot means "differs from the file",
not "has been edited"**: it is a comparison against the state last read or
written — a length and a hash — so undoing every change clears it, and ⌘W stops
warning about changes that no longer exist. The length is compared first, so an
ordinary keystroke, which changes it, never hashes the buffer. The write reproduces the document's
recorded encoding, BOM and line-ending style (§3.1), so saving a CRLF file does
not rewrite every line of it.

**⌘Q reviews every dirty tab in turn**, and a cancel anywhere cancels the quit.
`NSSupportsSuddenTermination` and `NSSupportsAutomaticTermination` are both
**off** for the same reason: either one lets the system end the process with
unsaved buffers in memory and without calling `applicationShouldTerminate`.
Both can be turned back on once the draft journal below exists.

**Crash recovery.** Dirty buffers are journalled to `drafts/` 2 s after typing
stops, keyed to the origin path. A clean save deletes the draft. On launch,
surviving drafts restore as dirty tabs with a banner explaining why.

**External changes.** A `DispatchSourceFileSystemObject` watches each open
file. If the buffer is clean, reload silently and preserve scroll position. If
dirty, show a non-blocking banner offering *Reload and discard mine* or *Keep
mine*.

> **A vnode watch does not survive the saves it exists to detect.**
> `DispatchSourceFileSystemObject` is bound to an inode through an open file
> descriptor, not to a path. Almost every editor saves by write-temp-then-
> rename — including MDViewer itself, since this section mandates atomic
> writes — which unlinks the watched inode. The watcher fires `.delete` or
> `.rename`, and a naive rule would mark the tab *detached* on exactly the
> ordinary external edit the brief cares about, then go deaf.

So `.delete` and `.rename` are **not** conclusive. On either, re-stat the
original path after a short settle:

- a file is there → treat it as an external modification (clean → reload,
  dirty → banner), close the stale descriptor and re-arm a fresh watch on the
  new inode;
- nothing is there → *then* mark the tab detached.

The app's own writes are suppressed by recording the inode and mtime it just
wrote and ignoring the next event that matches.

**Detached** means the buffer is intact but has no backing file. The tab keeps
its content and its dirty state, the title gains a struck-through path, and ⌘S
opens a Save As sheet defaulted to the old location rather than silently
recreating the file.

§9.4's recursive vault watch uses **FSEvents**, not `DispatchSource` — watching
a whole tree by descriptor does not scale and has the same rename blindness.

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
non-dynamic, and conforming to `public.plain-text`. There is no
`public.markdown`; do not reference one. Role is `Editor`, since MDViewer
writes as well as renders.

**That type covers only two extensions.** Verified on macOS 26:

| Extension | Resolves to |
|---|---|
| `.md`, `.markdown` | `net.daringfireball.markdown` — declared, conforming |
| `.mdown`, `.mkd`, `.mkdn`, `.mdwn` | dynamic UTIs (`dyn.ah62d4rv4ge…`), undeclared, **not** conforming to `public.plain-text` |

An `LSItemContentTypes` binding therefore routes `.md` and `.markdown` and
silently ignores the rest. To cover the other four, `Info.plist` also carries a
`UTImportedTypeDeclarations` entry conforming to `net.daringfireball.markdown`
that claims them as `public.filename-extension` tags.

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

### 9.6 New and untitled documents

⌘N creates an **untitled document**: a new tab, an empty buffer, no path, and
no §9.1 record. The persistence design is path-keyed throughout, so every
path-dependent mechanism needs an explicit answer for this state.

| Mechanism | Behaviour with no path |
|---|---|
| §9.1 record | none exists; the document uses global settings |
| §8.2 settings scope | document scope is available, but overrides are held in memory until first save |
| §9.2 fingerprint | not computed; nothing to match against |
| §9.3 draft journal | keyed by the tab's UUID instead of an origin path |
| §4.1 `mdviewer://doc/…` | fails closed; relative images show a placeholder saying the document must be saved first |
| §9.3 external-change watch | none; there is no file to watch |
| §10 export | permitted; the sheet defaults to the last export directory |
| Tab title | *Untitled*, *Untitled 2*, …, replaced by the filename on save |

**⌘S on an untitled document opens a Save As sheet.** On save, in order:

1. the file is written at the chosen path, with LF endings and no BOM;
2. a §9.1 record is created, adopting any in-memory overrides;
3. the fingerprint is computed for the first time;
4. the UUID-keyed draft is deleted and journalling re-keys to the path;
5. the tab title, the §9.3 watch and `mdviewer://doc/…` all attach to the path.

**Save As on a document that already has a path** writes to the new location
and re-points the tab. The original file is left as it was, and the record
follows the tab — with §9.2's copy test correctly treating the original as a
separate document should it be reopened later.

**Save As onto a path already open in another tab** would break §9.5's
one-tab-per-path invariant, and with it the guarantee that two tabs cannot
journal drafts and save over each other. The sheet therefore refuses the
destination, naming the tab that holds it and offering to switch to it. The
same invariant is enforced at launch: drafts are merged into restored tabs
**by path before any tab is created**, so a draft and a session entry for one
file never produce two tabs.

**Empty state.** Closing the last tab leaves the window open on an empty state
— app icon, the shortcuts for New and Open, and a Recents list — rather than
closing the window or quitting. ⌘W on the last tab empties it; ⌘Q quits. This
matters because one window holds all session state, so closing it would discard
the session.

An untitled document that is still empty and unedited closes without a prompt.
Any content makes it dirty, and closing prompts to save.

## 10. HTML export

**The export is the preview.** An offscreen `WKWebView` renders the document
with the current effective settings, then the DOM is serialised and its
dependencies inlined. Preview and export cannot drift, because they are the
same artefact.

Produced file contains:

| Part | Treatment |
|---|---|
| Structure | serialised DOM, post-KaTeX, post-highlighting — but **pre-hoist** for footnotes (see below) |
| Base CSS + settings | inlined in a single `<style>`, settings as `:root` custom properties |
| Body typefaces | **named font stacks, not embedded** — small files, and Apple's system fonts may not be redistributed |
| Maths | KaTeX markup plus **embedded KaTeX WOFF2 fonts** (~200 KB, OFL-licensed, only when the document contains maths) |
| Code highlighting | pre-rendered spans plus the theme CSS; no JavaScript needed |
| Local images | base64 data URIs |
| Remote images | left as URLs by default; option to fetch and inline |
| Wiki-links | relative `href` with `.md` rewritten to `.html` (§4.4); unresolved ones emit a `<span>`, never a dead link |
| Front matter | per §3.4's `frontMatterDisplay` setting — omitted under `hidden`, emitted as a `<header>` under `metadata`; a recognised `title` becomes the document `<title>` in both |
| JavaScript | only for `margin` footnotes and collapsible callouts; omitted entirely when neither is present |

**Render width.** The offscreen web view renders at a fixed, stated width
(1100 px content box) so export is deterministic and independent of the user's
current window size.

**Footnotes are serialised before hoisting.** §3.5 establishes that asides can
only be moved *outward*: an aside that belongs inside an `<li>` cannot be
hoisted back into one. So serialising the post-hoist DOM would freeze margin
mode permanently — the reader's browser could never degrade it to `afterBlock`
on a narrow window, because that requires moving asides inward. The export
therefore serialises the DOM with asides still at their `afterBlock` positions
and ships the same hoisting JavaScript the preview uses, run on load and on
resize. The reader's browser then performs the identical outward-only hoist,
and degrades by simply not hoisting. An exported document reflows properly on a
phone, and `endOfDocument` and `margin` both survive the round trip.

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
- **Nothing in the preview scrolls the document sideways.** `pre`, `table` and
  display maths each scroll in their own box; prose breaks instead, since one
  150-character URL is otherwise enough to push every other block off screen.
  Inline maths is joined to the punctuation after it — KaTeX lays its output
  out as inline-blocks, and a break is allowed after one whatever follows, so a
  sentence ending in maths could wrap its full stop onto a line of its own.
- The editor is a standard `NSTextView`, so VoiceOver, Services, dictation and
  the Emoji picker work without special handling.
- Full keyboard operation: pane focus cycling, view-mode switching, tab
  navigation, settings.

---

## 12. Performance targets

| Operation | Target |
|---|---|
| Keystroke → source highlight, visible range, 10k lines | < 16 ms |
| Fence toggle → visible range correct, 10k lines | < 16 ms; remainder settles incrementally (§5.2) |
| Tab switch → source pane | no repaint at all: the line-state cache lives on the document (§2.4) |
| Keystroke → preview updated, 10k lines with maths | < 250 ms (120 ms debounce + keyed morph of changed blocks) |
| Open a 1 MB document | < 1 s to first paint |
| Scroll sync lag | < 2 frames at 60 Hz, bounded not guaranteed — one JS bridge crossing is in the path (§7.2) |
| Settings change → preview restyled (CSS variables) | < 50 ms |
| Settings change → structural (the five ⚙ settings, §4.3) | < 400 ms; a full re-emit, not a restyle |
| Typography marks recomputed, 10k lines | within the §5.2 keystroke budget |
| Export a 5k-line document | < 2 s |

The preview budget is stated at 10k lines *with maths* deliberately: it is only
reachable because §4.2 morphs changed blocks rather than replacing the body, so
KaTeX and highlight.js touch a handful of blocks per keystroke instead of the
whole document. If the morph is ever bypassed, this row is unachievable.

Parsing and HTML generation run off the main actor inside the single
`nonisolated` function of §3.6; only the `Sendable` `RenderResult` hops back.

---

## 13. Testing

`AppCore` is a library precisely so this is possible. swift-testing, run with
`make test`.

**Pipeline (golden files).** Fixture `.md` → expected `.html`, covering each
construct and each footnote mode. Fixtures live in `Tests/Fixtures/`.

**Preprocessor.** Front matter with and without trailing content; `---` that
is a genuine thematic break rather than front matter; footnote definitions with
multi-paragraph bodies; **the offset-preservation invariant** — for every
fixture, assert that each AST node's reported line *and column* match the
original file's, including after maths placeholder substitution.

**Offsets and placeholders.** Assert columns are treated as UTF-8 bytes: a
fixture with non-ASCII text *and* non-ASCII inside a maths span must round-trip
with identical ranges before and after placeholder substitution. Assert that
maths adjacent to emphasis (`a $x$_em_ b`) still parses as emphasis after
substitution — the failure a letter-like filler causes. Assert two adjacent
inline spans are recovered by byte offset, not by scanning filler runs.

**Smart punctuation.** A golden-file test asserting straight quotes, `--` and
`...` survive parsing into the emitted HTML unchanged, so §6 remains the only
thing that rewrites them.

**Fence awareness.** A fenced block containing a line shaped like a footnote
definition, a line shaped like front matter, and a `$…$` span must all render
verbatim; nothing is extracted from inside a fence.

**Anchor monotonicity.** On a footnote-heavy fixture, assert the collected
anchor array is strictly increasing, in all three placement modes — the
property footnote-body rebasing (§3.3) and the aside-skipping rule (§3.4)
exist to preserve.

**Footnotes and callouts, by behaviour rather than by existence.** A fixture of
one markup-free note at top level cannot tell a working placement from a broken
one. Assert instead the properties §3.3 and §3.5 actually name: a note
referenced from a list item satisfies `li > aside.footnote` and one from a
blockquote sits last inside the `<blockquote>`; a callout titled
`A *fancy* title` keeps "fancy title" in the `<summary>` and out of the body; a
note cited twice yields one element per `[id^=fnref-]` and one back-link per
citation; and an edit elsewhere in the document rebuilds no hoisted copy.

**Preview containment and script.** Assert both doc-root bypasses are closed —
a symlink under the document's directory pointing outside it, and a sibling
directory whose path merely starts with the root's. Assert an inline event
handler in a document does not execute, and that a second document opened in a
new tab renders: a model-level tab test cannot catch a pane that fails to
rebind.

**Morph identity.** Insert a line at the top of a 200-block fixture and assert
no block below it is replaced, only its `data-src-line` attribute updated.

**Render ordering.** A slow render followed by a fast one must not morph the
DOM backwards: assert the stale generation's result is dropped.

**Encoding and line endings.** CRLF, lone-CR and *mixed*-terminator fixtures
through the whole pipeline; a BOM; a UTF-16 file in both byte orders; a file
that is not decodable text, including one with no NUL byte in it; an encode the
recorded encoding cannot represent losslessly; and a round-trip assertion that
opening and saving an unmodified file of each kind leaves the bytes
byte-identical.

**Inline extensions.** Maths delimiters against adversarial input: currency
(`$5 and $10`), escaped `\$`, `&dollar;`, `$` inside code spans and fenced
blocks, unclosed delimiters, display maths spanning lines and spanning inline
markup (`$a *b* c$`), and `$…$` inside a link destination — which must be left
alone. Since §3.1 extracts every custom construct before parsing, the assertion
is that **no placeholder ever survives into the render tree**: any filler byte
reaching §3.4 is a recovery bug, and a test walks the tree for one.

**Settings resolution.** Override merge; global change propagating to
non-overriding documents; revert-to-global; scope isolation.

**Fingerprinting.** Identical file; renamed; appended (must still match);
heavily edited (must fall below threshold); two unrelated files (must not
match); short files (skipped); the containment-vs-Jaccard case explicitly; and
**a copied file must not steal the original's record** — open a copy, assert
the original keeps its overrides and the copy gets a cloned record (§9.2).

**Typographic substitution.** Context classification for every row of the
§6.2 table, including the broken-link case the AST misclassifies as prose.
Confidence assignment for each §6.3 case. **Idempotence** per §6.6: asserted on
every fixture, as a property test over generated documents mixing prose, code,
links, maths and front matter, as AST-stability for already-clean documents,
and as an explicit fixture for `---` in every structural position.

**Source tokenizer invalidation.** Toggling a fence at line 1 of a long
fixture must recolour every following line; the same for opening and closing a
front-matter fence and an HTML block. Assert the entry-state cache terminates
the rescan early in the common case.

**Highlighting, differentially.** The property that makes §5.2's convergence
rule safe to trust: for a seeded corpus of generated documents and edit
sequences — insertions, deletions, replacements, multi-line pastes, edits at
the very start and the very end, fence and front-matter edits, line splits and
joins, and every terminator style including mixed — applying the edits one at a
time must leave attributes *identical* to a full rebuild of the final text.
Asserted both with everything visible and with a two-line viewport once the
off-screen pass has settled, since the two paint by different routes. A
screenshot cannot see any of this, and four distinct classes of divergence hid
behind "it looks right".

**Sync mathematics.** Interpolation as pure functions over synthetic anchor
maps, including empty and single-anchor edge cases, a block spanning many source
lines, the terminal anchor past the last block, and a nested-and-hidden set that
is only monotone after filtering. Anchor-map invalidation is tested on a
maths-and-image-heavy fixture, not a text-only one — asserting the map is
rebuilt after KaTeX, after image load, and after a CSS-variable change.

The JavaScript and Swift interpolations are cross-checked in both directions, on
anchors read out of a real page — over a fixture with **uneven blocks**, since a
document of nothing but one-line blocks cannot tell a map that reads the extent
from one that ignores it. The check is worth something only because the Swift
map is the one the source pane itself runs on.

**The line the panes share, by the text on screen.** Driving one pane from the
other's number and asserting the two numbers agree proves nothing: a 0-versus-1
origin is stable in both directions. Assert instead that the paragraph at the
top of the preview is the paragraph on the source pane's top line, read out of
each pane's own geometry rather than from the number under test.

**Sync wiring.** Each pane's registration must survive a rebind to a *second*
tab — one editor and one web view serve every tab — asserted by rebinding a
coordinator and then driving it, not by calling the setup path directly. Plus:
the reader beating a held target while the driver test refuses; a tab switch
restoring the line; a switch away from the end of a long document restoring the
short one; every line reachable; and the driver at its limit asking for the
follower's limit.

**Editor behaviour.** Pasting styled, smart-quoted text from a rich-text source
leaves only characters and the highlighter's own attributes in the text
storage (§5).

**Document lifecycle.** ⌘N then ⌘S creates a record and re-keys the draft;
Save As on a saved document leaves the original file and lets §9.2 treat it as
a separate document; closing the last tab leaves the window on the empty state
(§9.6).

**Visual.** `make shot` after each UI milestone, per `CLAUDE.md`.

---

## 14. Execution plan

Each milestone ends in something runnable and demonstrable.

### M0 — Shell
Replace the template's sample app. Single window, in-app tab bar (memory
only), split pane, `NSTextView` + `WKWebView`, open/save a file. Declare the
document types of §9.5 and route every entry point, with path deduplication.
Also the document lifecycle of §9.6: ⌘N, untitled tabs, Save As, and the
empty state. This cannot be deferred — the persistence model of M6 is path-keyed
throughout and cannot absorb pathless documents after the fact.
**Done when:** a `.md` file opens from Finder, the Dock and `open`, lands as an
active tab, shows raw text both sides, saves — opening it twice focuses the
existing tab instead of duplicating it — and ⌘N, Save As, and closing the last
tab all behave as §9.6 specifies.

### M1 — Pipeline core
`swift-markdown` integrated behind the `nonisolated` boundary of §3.6, returning
a `Sendable RenderResult`. Preprocessor with encoding and line-ending handling,
front-matter stripping and the offset-preservation rule. HTML renderer with
`data-src-line`. Base CSS. The keyed block morph of §4.2 — specified here, not
deferred, because §12's preview budget is unreachable without it.
**Done when:** CommonMark, tables, strikethrough and task lists render
correctly; the offset-preservation invariant holds for line *and* UTF-8 byte
column, including through a CRLF fixture and one with non-ASCII inside a maths
span; straight quotes and `--` survive into the HTML; inserting a line at the
top of a 200-block fixture replaces no block below it; and a stale render
generation is dropped rather than morphing the DOM backwards.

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

### M6 — Persistence
Settings store, fingerprinting with the copy-versus-rename test, session and
tab restore, crash-recovery drafts, external-change detection with the
re-stat-and-re-arm rule of §9.3, vault index and wiki-link resolution.
**Done when:** a renamed *and* edited file reopens with its own settings, a
*copied* file does not steal them, an external save from another editor
reloads rather than detaching, and a force-quit loses nothing.

### M7 — Export
Offscreen render at the fixed width, DOM serialisation, asset inlining, KaTeX
font embedding, image base64, wiki-link rewriting. Copy as HTML; print
stylesheet.
**Done when:** an exported file matches the preview in Safari with the network
off, reflows on a narrow window, and passes the §1 definition of done.

### M8 — Typographic substitution
Repair lexer and context classifier, the §6.2 rule table, confidence model,
the Fix Typography command in both automatic and confirm modes, live
highlighting with per-occurrence fixes, and the content-keyed ignore list
(§6.5) added to the §9.1 record.
**Done when:** every §6.2 context classifies correctly — including a
smart-quoted link, which the AST reports as prose — and the idempotence
property test passes over the generated corpus with a non-empty ignore list.

### M9 — Polish
Dark mode across both panes, performance pass against §12, accessibility
sweep, real app icon, keyboard shortcut review, error and empty states.

**Ordering rationale.** M1–M2 come before M3–M4 because the HTML anchor scheme
constrains the sync design. M5 before M6 because there is no point persisting a
settings model that is still changing shape. M7 consumes the finished renderer
rather than duplicating it, so it follows everything that shapes the DOM.

M8 is last among features deliberately. Typographic substitution needs the
source tokenizer from M3 and the rule toggles from M5, so it could in principle
land earlier — but it is the one feature not requested in `BRIEF.md`, and
sequencing it ahead of per-file settings (M6) and self-contained export (M7),
both explicit requirements, would put discretionary work in front of the brief.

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
| 15 | Maths is extracted in the preprocessor, not from `Text` nodes | cmark decodes escapes and entities before a `Text` node exists, so `\$` is unrecoverable there (§3.1) |
| 16 | The whole pipeline runs in one `nonisolated` function returning a `Sendable` result | `Document` is not `Sendable` under Swift 6 — verified (§3.6) |
| 17 | Preview updates by keyed block morph, not body replacement | the only way KaTeX and highlight.js stay incremental and selection survives an edit (§4.2) |
| 18 | Footnote definitions are emitted at the `afterBlock` position and hoisted outward | CSS cannot reparent, and hoisting *into* a list item is impossible (§3.5) |
| 19 | A fingerprint match clones the record when the stored path still exists | otherwise a copied file steals the original's settings, permanently (§9.2) |
| 20 | `.delete` and `.rename` from the file watch are not conclusive | atomic write-temp-then-rename saves unlink the watched inode, so this is the common case (§9.3) |
| 21 | Live typography marks are lexical-only, and said to be lower fidelity | the AST never crosses back from the render pipeline, so parity is unachievable (§6.5) |
| 22 | Typographic substitution sequenced last among features | it is the one feature not in `BRIEF.md`; the brief's own deliverables ship first (§14) |
| 23 | Inline placeholders pad by UTF-8 **byte** length with a 1-byte filler, keeping literal delimiters | cmark columns are byte offsets, and letter-like filler changes emphasis flanking — both verified (§3.1) |
| 24 | Parse with `.disableSmartOpts` | cmark's SMART is on by default and would rewrite the author's punctuation before §6 ever saw it (§3.2) |
| 25 | The renderer walks a `Sendable` render tree, not the AST | `Markup` has internal requirements, so no custom node type can exist (§3.3) |
| 26 | All custom inline syntax is extracted in the preprocessor | a decoded `Text.string` cannot be indexed by a source offset, so splitting nodes later is unsound (§3.1) |
| 27 | Morph identity is the content hash; the line is a patched attribute | a line-keyed morph re-renders the whole tail on every Return (§4.2) |
| 28 | Footnotes are serialised pre-hoist in the export | hoisting is outward-only, so a post-hoist DOM could never degrade on a narrow window (§10) |

---

## 16. Risks and open questions

| Risk | Mitigation |
|---|---|
| Margin footnotes collide on dense pages | measure-and-push algorithm; automatic degradation to `afterBlock` below a width threshold |
| Preview flicker on every keystroke | anchor-restore first; keyed DOM morph if insufficient |
| Fingerprint false positives across boilerplate-heavy files | minimum-line floor; path always wins; containment tuned by test corpus |
| Web view scroll and TextKit layout use different coordinate models | interpolation isolated behind pure functions with dedicated tests |
| KaTeX cannot render some TeX | render the failure inline in red with the source visible, never silently blank |
| A newly written spec section is where the next defect lives | two review rounds found most defects in the freshest text; M1 begins with the pipeline invariants under test, not after them |
| A fence toggled at the top of a huge file blows the keystroke budget | visible range scanned synchronously, remainder incrementally across run-loop turns (§5.2) |
| The keyed morph proves harder than a body swap | it is M1 scope rather than a deferred optimisation, precisely so this is discovered early (§4.2) |
| Margin-footnote JS misbehaves in a reader's browser | it re-measures on load and resize and degrades to `afterBlock` below the threshold, rather than baking in export-time geometry (§10) |
| Substitution proposes a change the author meant to keep | per-document ignore list; low-confidence cases never auto-apply; a whole run is one undo step |
| Re-implementing `NSDocument` behaviour is underestimated | §9.3 scoped explicitly as M6 work, not polish |

**Open questions** — none blocking; sensible defaults chosen and recorded:

1. Equation numbering and `\ref` cross-references are out of scope for v1.
2. Maths delimiters default to all four forms; a setting can restrict to `$$`
   only if `$` proves troublesome in prose.
3. Table overflow defaults to horizontal scroll rather than shrinking text.
4. Remote images are not fetched during export by default (privacy, and it
   makes export offline-deterministic).
