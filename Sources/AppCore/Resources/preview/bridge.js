// Preview bridge. Applies a rendered block list to the DOM by keyed morph,
// never by replacing the body (§4.2).
//
// The payload is `{ keys, lines, html }`: the key and line of every top-level
// block, but markup only for the blocks the DOM does not already hold. A
// one-block edit therefore crosses the bridge as one fragment plus two arrays,
// not as the whole document (§12).
(() => {
  const content = () => document.getElementById("content");

  // Identity is the content hash. Surviving nodes keep their DOM identity, so
  // an edit in one block leaves every other block's node — and its selection,
  // find state and (from M2) typeset maths — untouched.
  function morph(keys, lines, html) {
    const root = content();

    // A queue per key, not one node per key: §4.2 disambiguates identical
    // blocks by document order, and keeping only the first meant the Nth copy
    // of a repeated block was destroyed and rebuilt on every single render.
    const pool = new Map();
    for (const el of Array.from(root.children)) {
      const key = el.dataset.key;
      if (!key) { el.remove(); continue; }
      const queue = pool.get(key);
      if (queue) queue.push(el);
      else pool.set(key, [el]);
    }

    const inserted = [];
    let missing = 0;
    let cursor = root.firstElementChild;

    for (let index = 0; index < keys.length; index += 1) {
      const key = keys[index];
      const line = lines[index];
      const queue = pool.get(key);
      const survivor = queue && queue.length ? queue.shift() : null;

      if (survivor) {
        if (survivor === cursor) cursor = cursor.nextElementSibling;
        else root.insertBefore(survivor, cursor);
        // Same content means every nested line shifted by the same delta, so
        // the lines are patched arithmetically rather than by re-parsing HTML.
        shiftLines(survivor, line - Number(survivor.dataset.srcLine || line));
        continue;
      }

      const markup = html[key];
      if (!markup) { missing += 1; continue; }
      const holder = document.createElement("div");
      holder.innerHTML = markup;
      const node = holder.firstElementChild;
      if (!node) continue;
      node.dataset.key = key;
      // A key is sent once however many blocks share it, so a second copy
      // arrives carrying the first copy's lines.
      shiftLines(node, line - Number(node.dataset.srcLine || line));
      root.insertBefore(node, cursor);
      inserted.push(node);
    }

    for (const queue of pool.values()) {
      for (const orphan of queue) orphan.remove();
    }
    return { inserted, missing };
  }

  // `data-footnote-line` shifts with the rest. `contentKey` elides it so an
  // aside survives a line shift (§4.2), which is exactly why the surviving node
  // has to be patched: left alone it names the line the definition used to be
  // on, and that attribute exists for §7.2's reverse mapping and §10's export.
  // The delta is the *referring* block's, so an edit that falls between a
  // reference and its definition is only exact again when that block is next
  // re-emitted.
  const LINE_ATTRIBUTES = ["data-src-line", "data-src-end", "data-footnote-line"];

  function shiftLines(node, delta) {
    if (!delta) return;
    const selector = LINE_ATTRIBUTES.map((name) => "[" + name + "]").join(", ");
    const targets = [node, ...node.querySelectorAll(selector)];
    for (const el of targets) {
      for (const name of LINE_ATTRIBUTES) {
        const value = Number(el.getAttribute(name));
        if (el.hasAttribute(name) && !Number.isNaN(value)) {
          el.setAttribute(name, value + delta);
        }
      }
    }
  }

  // Re-anchor across the morph so an edit elsewhere does not jump the view.
  function topAnchor() {
    for (const el of content().querySelectorAll("[data-src-line]")) {
      const box = el.getBoundingClientRect();
      if (box.bottom > 0) return { el, line: Number(el.dataset.srcLine), offset: box.top };
    }
    return null;
  }

  function restore(anchor) {
    if (!anchor) return;
    // The morph has just rewritten data-src-line on every survivor, so looking
    // the anchor up by line finds a *different* block and the view jumps by
    // exactly the amount re-anchoring exists to prevent. Survivors keep their
    // nodes, so the node is the anchor; the line is the fallback for when it
    // was replaced.
    let el = anchor.el && anchor.el.isConnected ? anchor.el : null;
    if (!el) el = content().querySelector(`[data-src-line="${anchor.line}"]`);
    if (!el) return;
    window.scrollBy(0, el.getBoundingClientRect().top - anchor.offset);
  }


  // ── Typesetting ──────────────────────────────────────────────────────────
  // Runs over the morph's inserted nodes only. With a whole-body swap every
  // node is "inserted" and this would re-typeset the document on every
  // keystroke, which is why §4.2 insists the morph is keyed (§12).

  function typeset(nodes) {
    for (const node of nodes) {
      const maths = node.matches(".math-inline, .math-display")
        ? [node]
        : Array.from(node.querySelectorAll(".math-inline, .math-display"));
      for (const el of maths) {
        if (el.dataset.typeset) continue;
        const tex = el.textContent;
        try {
          // throwOnError:false renders a failure in red with the source still
          // legible, rather than blanking the equation (§16).
          katex.render(tex, el, {
            displayMode: el.classList.contains("math-display"),
            throwOnError: false,
            // Driven from the stylesheet's own property rather than a second
            // copy of the hex: KaTeX writes this into an inline `style`, which
            // out-specifies `.katex-error`, so a literal here would have been
            // the one error colour that never followed the appearance (§11).
            errorColor: "var(--error-colour)",
          });
        } catch (error) {
          el.classList.add("math-error");
          el.textContent = tex;
        }
        el.dataset.typeset = "1";
        // KaTeX lays its output out as inline-blocks, and a line break is
        // allowed after one whatever follows it — so a sentence ending in
        // maths could wrap its full stop onto a line of its own. U+2060 is the
        // "no break here" character, and joins the maths to whatever punctuation
        // comes next.
        if (!el.classList.contains("math-display")) {
          el.appendChild(document.createTextNode("\u2060"));
        }
      }

      const code = node.matches("pre > code")
        ? [node]
        : Array.from(node.querySelectorAll("pre > code"));
      for (const el of code) {
        if (el.dataset.highlighted) continue;
        try { hljs.highlightElement(el); } catch (error) { /* leave it plain */ }
      }
      const pres = node.matches("pre.line-numbers")
        ? [node]
        : Array.from(node.querySelectorAll("pre.line-numbers"));
      for (const pre of pres) gutter(pre);
    }
  }

  // §8.3 Code → Line Numbers. The numbers go in a *sibling* of `code`, never
  // inside it: highlight.js replaces `code`'s innerHTML wholesale, so anything
  // emitted within it disappears the moment the block is highlighted. Reading
  // textContent also means the count is right whether or not hljs ran.
  function gutter(pre) {
    const code = pre.querySelector("code");
    if (!code) return;
    // The trailing newline of a fenced block is not a line.
    const text = code.textContent.replace(/\n$/, "");
    const count = text.length === 0 ? 0 : text.split("\n").length;
    let column = pre.querySelector(":scope > .mdv-gutter");
    if (count === 0) { if (column) column.remove(); return; }
    if (!column) {
      column = document.createElement("span");
      column.className = "mdv-gutter";
      column.setAttribute("aria-hidden", "true");
      pre.insertBefore(column, code);
    }
    const wanted = Array.from({ length: count }, (_, i) => i + 1).join("\n");
    // Guarded so a re-typeset of an unchanged block writes nothing.
    if (column.textContent !== wanted) column.textContent = wanted;
  }


  // ── Anchor map (§7.1) ────────────────────────────────────────────────────
  // The array §7.2 interpolates over. A `[data-footnote]` aside contributes
  // nothing — neither itself nor its interior. Its body's lines are the
  // definition's, which normally sit at the foot of the file, so counting them
  // made the array run backwards on an ordinary document; and under
  // `endOfDocument` and `margin` the emitted aside is hidden anyway, so it has
  // no position to contribute at all. Nested blocks repeating their parent's
  // line collapse to one entry, which is what makes the array *strictly*
  // increasing rather than merely non-decreasing.

  function anchors() {
    const out = [];
    const seen = new Set();
    // Read once. Interleaving a scroll read with each element's box is what
    // turns one layout into one per anchor (§12).
    const scrolled = window.scrollY;
    for (const el of content().querySelectorAll("[data-src-line]")) {
      if (el.closest("[data-footnote]")) continue;
      const line = Number(el.getAttribute("data-src-line"));
      if (!Number.isFinite(line) || seen.has(line)) continue;
      seen.add(line);
      const end = Number(el.getAttribute("data-src-end"));
      const box = el.getBoundingClientRect();
      out.push({
        line,
        // The block's last source line, so §7.2 can scale the fraction inside
        // it by its own height instead of by the line gap to the next block.
        end: Number.isFinite(end) && end >= line ? end : line,
        top: box.top + scrolled,
        height: box.height,
      });
    }
    return out;
  }

  // ── Unresolved images (§4.1) ─────────────────────────────────────────────
  // `mdviewer://doc/…` fails closed for an untitled document, which has no
  // directory to resolve against. Say so instead of leaving a silent broken
  // image. Load errors do not bubble, so the listener captures.

  let documentSaved = true;

  window.addEventListener("error", (event) => {
    const el = event.target;
    if (!el || el.tagName !== "IMG" || el.dataset.unresolved) return;
    el.dataset.unresolved = "1";
    el.classList.add("unresolved");
    const source = el.getAttribute("src") || "";
    el.title = !documentSaved && source.startsWith("mdviewer://doc/")
      ? "This image is relative to the document's folder. Save the document first."
      : "Image not found: " + source;
  }, true);

  // ── Footnote placement (§3.5) ────────────────────────────────────────────
  // Definitions are emitted where `afterBlock` needs them, inside their own
  // block, and the other two modes present a copy elsewhere. Copying rather
  // than moving keeps the keyed tree authoritative: a hoisted node moved out
  // of #content would be orphaned the moment its block was replaced, and the
  // morph would never see it again.

  function host(id) {
    let el = document.getElementById(id);
    if (!el) {
      el = document.createElement("div");
      el.id = id;
      document.body.appendChild(el);
    }
    return el;
  }

  // §3.5: the threshold is the *pane's* content width, and a pane is about
  // half the window — so the old 900 px was unreachable on a laptop and the
  // mode was permanently degraded. This is the body padding plus a readable
  // text column plus the note column.
  // Only reached if the stylesheet itself is missing, which means the page is
  // broken in more fundamental ways. `base.css` declares the real default and
  // the setting overrides it — this used to be a second copy of the number,
  // and it was the copy that never got lowered.
  const MARGIN_MIN_WIDTH_DEFAULT = 520;

  // §8.3 lets the reader move the width at which margin notes stop fitting.
  // Read from the custom property rather than passed separately, so there is
  // one path for every §8.3 value and no second message to keep in step.
  function marginMinWidth() {
    const raw = getComputedStyle(document.documentElement)
      .getPropertyValue("--footnote-margin-minimum");
    const parsed = parseFloat(raw);
    return Number.isFinite(parsed) && parsed > 0 ? parsed : MARGIN_MIN_WIDTH_DEFAULT;
  }

  // What the last pass produced. Hoisting is "a post-morph pass over changed
  // blocks only" (§3.5): a note whose aside did not change keeps its hoisted
  // node, and any selection inside it. Rebuilding every copy on every apply
  // cost 147 ms for 200 notes in endOfDocument and 1612 ms in margin, on a
  // one-word edit elsewhere in the document, against §12's 250 ms for the
  // whole update.
  const placed = { mode: null, ids: [], refs: "", html: new Map(), copies: new Map() };

  // One back-link per *reference* (§3.5). With one link for a note cited
  // twice, returning from the second citation lands you at the first.
  function addBackLinks(target, id) {
    const refs = Array.from(
      content().querySelectorAll('[data-footnote-ref="' + CSS.escape(id) + '"]')
    );
    // Into the last paragraph, not after it: appended as a sibling the link
    // becomes the last child, the paragraph stays block-level, and the arrow
    // drops onto a line of its own.
    const tail = target.lastElementChild;
    const anchor = tail && tail.tagName === "P" ? tail : target;
    refs.forEach((ref, index) => {
      const back = document.createElement("a");
      back.className = "footnote-back";
      back.href = "#" + ref.id;
      back.textContent = refs.length > 1 ? "↩" + (index + 1) : "↩";
      anchor.appendChild(back);
    });
  }

  function listItem(id, aside) {
    const item = document.createElement("li");
    item.id = "fn-" + id;
    item.dataset.footnoteCopy = id;
    item.innerHTML = aside.innerHTML;
    addBackLinks(item, id);
    return item;
  }

  function marginNote(id, aside) {
    const note = aside.cloneNode(true);
    note.classList.add("margin-note");
    note.id = "fn-" + id;
    note.dataset.footnoteCopy = id;
    return note;
  }

  // Measure everything, then write everything: one layout serves every note.
  // Interleaving a read with each `top` write forced a layout per note —
  // measured at 2233 ms for 400 notes, against §12's 250 ms.
  function layoutMargin(notes) {
    if (!notes.length) return;
    const marginHost = host("margin-notes");
    const hostTop = marginHost.getBoundingClientRect().top;
    // First occurrence wins: a note aligns with the citation it was numbered
    // by, not with whichever one the DOM happens to yield last.
    const refTops = new Map();
    for (const ref of content().querySelectorAll("[data-footnote-ref]")) {
      const id = ref.getAttribute("data-footnote-ref");
      if (!refTops.has(id)) refTops.set(id, ref.getBoundingClientRect().top - hostTop);
    }
    const measured = notes.map(({ id, node }) => ({
      node,
      want: refTops.has(id) ? refTops.get(id) : null,
      height: node.offsetHeight,
    }));

    let floor = 0;
    for (const note of measured) {
      // Push later notes down rather than letting them overlap (§3.5).
      const top = Math.max(note.want === null ? floor : note.want, floor);
      note.node.style.top = top + "px";
      floor = top + note.height + 12;
    }
  }

  // Brings `container`'s children into `wanted` order, moving only the nodes
  // that are actually out of place.
  function reconcile(container, wanted) {
    let cursor = container.firstElementChild;
    for (const node of wanted) {
      if (node === cursor) cursor = cursor.nextElementSibling;
      else container.insertBefore(node, cursor);
    }
    while (cursor) {
      const next = cursor.nextElementSibling;
      cursor.remove();
      cursor = next;
    }
  }

  function placeFootnotes(mode) {
    const root = content();
    const asides = Array.from(root.querySelectorAll("aside.footnote"));
    const ids = asides.map((aside) => aside.getAttribute("data-footnote"));
    const html = new Map();
    for (const aside of asides) html.set(aside.getAttribute("data-footnote"), aside.innerHTML);
    // A second citation of an unchanged note changes its back-links without
    // changing its body, so the reference sequence is part of the signature.
    const refs = Array.from(root.querySelectorAll("[data-footnote-ref]"))
      .map((ref) => ref.id).join(" ");

    // §3.5 measures the PANE, not the text column: #content is capped by
    // --measure, so testing that would degrade at every width and margin mode
    // would never appear.
    const paneWidth = document.documentElement.clientWidth;
    const degraded = mode === "margin" && paneWidth < marginMinWidth();
    const effective = degraded ? "afterBlock" : mode;
    document.body.dataset.footnotes = effective;
    // The notice explains where the notes went, so a document with none has
    // nothing to explain — it read as a complaint about a setting that was not
    // affecting it.
    document.body.dataset.footnoteDegraded = degraded && asides.length ? "1" : "";

    // Only the copy actually on screen may own `fn-…`; two elements sharing
    // it would break the reference link.
    if (effective === "afterBlock") {
      for (const aside of asides) aside.id = "fn-" + aside.getAttribute("data-footnote");
    } else {
      for (const aside of asides) aside.removeAttribute("id");
    }

    const unchanged =
      placed.mode === effective &&
      placed.refs === refs &&
      placed.ids.length === ids.length &&
      ids.every((id, index) => placed.ids[index] === id && placed.html.get(id) === html.get(id));

    if (unchanged) {
      // Nothing to rebuild. Margin mode still re-measures: an edit anywhere
      // above a reference moves it, and the notes follow.
      if (effective === "margin") {
        layoutMargin(
          ids.map((id) => ({ id, node: placed.copies.get(id) })).filter((note) => note.node)
        );
      }
      return [];
    }

    const section = host("footnotes");
    const marginHost = host("margin-notes");
    if (placed.mode !== effective) {
      section.replaceChildren();
      marginHost.replaceChildren();
      placed.copies.clear();
    }

    const fresh = [];
    // Rebuild only the ids whose aside — or whose citations — actually changed.
    function copy(id, aside, build) {
      let node = placed.copies.get(id);
      const stale = !node || !node.isConnected
        || placed.html.get(id) !== html.get(id) || placed.refs !== refs;
      if (!stale) return node;
      node = build(id, aside);
      placed.copies.set(id, node);
      fresh.push(node);
      return node;
    }

    if (effective === "afterBlock") {
      // The emitted position is the final one; nothing is hoisted.
      section.replaceChildren();
      marginHost.replaceChildren();
      placed.copies.clear();
    } else if (effective === "endOfDocument") {
      marginHost.replaceChildren();
      if (!asides.length) {
        // The list itself has to go, not just its items. §3.5's separator is
        // painted by `#footnotes:not(:empty)`, and an empty `<ol>` left behind
        // is enough to keep the host non-empty — a hairline rule under the
        // last block of a document that has no footnotes at all.
        section.replaceChildren();
      } else {
        let list = section.querySelector("ol.footnote-list");
        if (!list) {
          list = document.createElement("ol");
          list.className = "footnote-list";
          section.replaceChildren(list);
        }
        reconcile(list, asides.map(
          (aside) => copy(aside.getAttribute("data-footnote"), aside, listItem)
        ));
      }
    } else {
      section.replaceChildren();
      const notes = asides.map((aside) => {
        const id = aside.getAttribute("data-footnote");
        return { id, node: copy(id, aside, marginNote) };
      });
      reconcile(marginHost, notes.map((note) => note.node));
      layoutMargin(notes);
    }

    for (const id of Array.from(placed.copies.keys())) {
      if (!html.has(id)) placed.copies.delete(id);
    }
    placed.mode = effective;
    placed.ids = ids;
    placed.refs = refs;
    placed.html = html;
    return fresh;
  }

  // ── Geometry (§3.5, §7.1) ────────────────────────────────────────────────
  // Placement is not a render-time decision. §3.5's threshold measures the
  // *pane*, so dragging the split or resizing the window changes the answer
  // with no render in sight: a pane widened out of the degraded state kept its
  // notice until the next keystroke, and a narrowed one left the notes in a
  // margin that no longer existed. Margin mode also has to re-measure — the
  // reference a note aligns with moves when the text rewraps.
  //
  // §7.1 asks for a `ResizeObserver` on the content element for the same
  // reason, so this is the one observer both use; the anchor map is read
  // straight off the DOM by `anchors()`, so there is nothing of it to rebuild
  // here yet.

  // The mode as *requested*. `placed.mode` is the effective one, so re-running
  // from that would leave a degraded pane in `afterBlock` for ever.
  let requestedMode = "endOfDocument";
  let geometryTimer = 0;

  function geometryChanged() {
    invalidateAnchors();
    // A live drag delivers a notification per frame, and placement measures
    // every reference and every note (§12).
    clearTimeout(geometryTimer);
    geometryTimer = setTimeout(() => withoutReporting(() => {
      typeset(placeFootnotes(requestedMode));
      reassertHeld();
    }), 80);
  }

  const geometry = new ResizeObserver(geometryChanged);
  // The root element, because the threshold is the pane's width and #content
  // stops growing at --measure; the content element, because §7.1 rebuilds on
  // anything that moves it, an image or a font arriving included.
  geometry.observe(document.documentElement);
  geometry.observe(content());


  // ── Scroll synchronisation (§7) ──────────────────────────────────────────
  // Interpolation runs here rather than in Swift: sending a target line costs
  // one message, while pulling the whole anchor map across would cost a round
  // trip per frame (§7.2).

  // The map is a list of *knots*: a block's first line at its top, and the
  // first line past it at its bottom. Between the two the fraction runs over
  // the block's own extent, which is what makes a paragraph written on one
  // source line follow smoothly instead of stalling and then lurching; between
  // one block's bottom knot and the next block's top knot it runs over the gap
  // the source spends its blank lines on. The last block's bottom knot is the
  // terminal anchor, without which everything below the last block's top is
  // unmapped and the final block breaks in both directions.
  //
  // `ScrollMap` in Swift is the same construction over the same anchors, and
  // §13 asserts the two agree.
  let knotCache = null;
  let rebuildScheduled = false;

  function knots(list) {
    const out = [];
    for (const a of list) {
      out.push({ line: a.line, offset: a.top });
      out.push({ line: Math.max(a.end, a.line) + 1, offset: a.top + Math.max(0, a.height) });
    }
    out.sort((x, y) => (x.line === y.line ? x.offset - y.offset : x.line - y.line));

    // Nested blocks repeat and overlap their parent's span (§7.1) — a list's
    // closing knot sits past every one of its items — so the sequence is
    // filtered into a monotone one rather than trusted. Where two blocks share
    // a line the lower one wins: the next sibling's top, not the previous
    // sibling's bottom.
    const kept = [];
    for (const knot of out) {
      const last = kept[kept.length - 1];
      if (!last) { kept.push(knot); continue; }
      if (knot.line === last.line) {
        if (knot.offset >= last.offset) kept[kept.length - 1] = knot;
      } else if (knot.offset >= last.offset) {
        kept.push(knot);
      }
    }
    return kept;
  }

  function knotList() {
    if (!knotCache) knotCache = knots(anchors());
    return knotCache;
  }

  // Anything that moves content invalidates the map (§7.1). The events are
  // already funnelled through the morph and the geometry observer, so
  // invalidating there covers KaTeX, highlight.js, images, fonts and resizes.
  //
  // The rebuild is one pass over every block element — 6 ms on a 10k-line
  // document — so it is scheduled rather than left for whoever asks next: on
  // the scroll path it cost a frame per invalidation, against a warm lookup
  // under 0.005 ms (§12). A scroll that beats the callback still rebuilds
  // synchronously; correctness first.
  function invalidateAnchors() {
    knotCache = null;
    if (rebuildScheduled) return;
    rebuildScheduled = true;
    soon(() => {
      rebuildScheduled = false;
      if (!knotCache) knotCache = knots(anchors());
    }, 30);
  }

  // The next rendering opportunity — or a timer, if there is not going to be
  // one. `requestAnimationFrame` never fires in a web view that is not being
  // composited (verified: zero callbacks in 300 ms, while scroll events kept
  // arriving), and neither a `programmatic` counter that never comes back down
  // nor a map that is never rebuilt can be allowed to depend on that.
  function soon(work, fallback) {
    let done = false;
    const once = () => { if (done) return; done = true; work(); };
    requestAnimationFrame(() => requestAnimationFrame(once));
    setTimeout(once, fallback);
  }

  // Index of the last knot at or before the query, which both directions need.
  function span(list, key, value) {
    let low = 0;
    let high = list.length - 2;
    while (low < high) {
      const mid = (low + high + 1) >> 1;
      if (list[mid][key] <= value) low = mid; else high = mid - 1;
    }
    return low;
  }

  function offsetForLine(line, list) {
    if (!list.length) return null;
    const first = list[0];
    const last = list[list.length - 1];
    if (line <= first.line) return first.offset;
    if (line >= last.line) return last.offset;

    const index = span(list, "line", line);
    const a = list[index];
    const b = list[index + 1];
    const width = b.line - a.line;
    if (width <= 0) return a.offset;
    return a.offset + ((line - a.line) / width) * (b.offset - a.offset);
  }

  function lineAtOffset(offset, list) {
    if (!list.length) return null;
    const first = list[0];
    const last = list[list.length - 1];
    if (offset <= first.offset) return first.line;
    if (offset >= last.offset) return last.line;

    const index = span(list, "offset", offset);
    const a = list[index];
    const b = list[index + 1];
    const height = b.offset - a.offset;
    if (height <= 0) return a.line;
    return a.line + ((offset - a.offset) / height) * (b.line - a.line);
  }

  function scrollMax() {
    return Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
  }

  // Our own scrolls must not be reported back as user input, or the two panes
  // drive each other and drift (§7.3). Cleared on the next frame, once the
  // scroll event this caused has been delivered.
  let programmatic = 0;

  // …and where we last put the page, because that frame may never come.
  //
  // `release` is deferred by `soon`, whose fallback timer is the only half of
  // it that runs in a web view that is not being composited — and on a loaded
  // machine the scroll event our own scroll caused can be delivered *after*
  // that timer. The counter is back at zero by then, so the page reports a
  // scroll it made itself, `shouldDrive` falls through to the idle clock and
  // the preview takes the wheel: the exact drift the counter exists to stop.
  // Measured at db78127, where this line did not exist: full `swift test` runs
  // failed on `reAnchoringDoesNotSeizeTheWheel` three times in four, always
  // with a single report carrying `user: 0` at the offset the re-anchor had
  // just moved to. Removing this line again and running under matched load —
  // two other copies of the suite alongside — reproduces it two runs in four,
  // against four clean runs with it.
  //
  // A position is not a clock. A scroll that lands exactly where we last put
  // the page is ours however long it took to arrive; the reader's lands
  // somewhere else, and clears this besides (`noteUserInput`).
  let ourOffset = null;

  function release() {
    ourOffset = window.scrollY;
    soon(() => { programmatic = Math.max(0, programmatic - 1); }, 120);
  }

  // Everything the *page* does to its own scroll position, as opposed to the
  // reader: re-anchoring across a morph, and any placement or restyle that
  // shortens the document and makes the browser clamp `scrollY`. All of it
  // fires the scroll listener, and all of it read as the reader taking the
  // wheel — switching footnotes to margin mode drove the source pane from line
  // 357 to 338, and an edit above the viewport moved it about 300 lines.
  function withoutReporting(work) {
    programmatic += 1;
    try { return work(); } finally { release(); }
  }

  function scrollToLine(line) {
    const y = offsetForLine(line, knotList());
    if (y === null) return;
    programmatic += 1;
    window.scrollTo(0, y);
    release();
  }

  // §7.2: sync aligns tops, so the pane needing fewer pixels per line runs out
  // of document first and its last sections are unreachable from the other
  // pane. When the driver is at its own limit, the follower goes to its limit.
  function scrollToEnd() {
    programmatic += 1;
    window.scrollTo(0, scrollMax());
    release();
  }

  // A line to hold while the page settles — the mirror of the editor's held
  // target (§7.1). A tab switch reloads the shell, so the page comes back at
  // the top while the source pane restores its own position; the line is
  // re-asserted after each morph, typeset and placement pass, all of which move
  // everything that was just measured.
  let heldLine = null;
  let holdUntil = 0;

  function holdLine(line) {
    heldLine = line;
    holdUntil = performance.now() + 2000;
    scrollToLine(line);
  }

  function reassertHeld() {
    if (heldLine === null) return;
    if (performance.now() > holdUntil) { heldLine = null; return; }
    scrollToLine(heldLine);
  }

  // §7.3 needs to know which scrolls the reader made. A `scroll` event says
  // nothing about its cause, so the gesture behind it is stamped as it arrives;
  // the listener runs a frame or more later, hence a freshness window rather
  // than a flag.
  let lastUserInput = -Infinity;

  function noteUserInput() {
    lastUserInput = performance.now();
    // Their scroll is theirs; stop re-asserting ours over it, and stop
    // treating our last resting offset as an excuse to swallow a report.
    heldLine = null;
    ourOffset = null;
  }

  for (const name of ["wheel", "keydown", "mousedown", "touchstart", "pointerdown"]) {
    window.addEventListener(name, noteUserInput, { passive: true, capture: true });
  }

  window.addEventListener("scroll", () => {
    if (programmatic > 0) return;
    if (ourOffset !== null && Math.abs(window.scrollY - ourOffset) < 1) return;
    const line = lineAtOffset(window.scrollY, knotList());
    if (line === null) return;
    const max = scrollMax();
    window.webkit?.messageHandlers?.sync?.postMessage({
      line,
      atEnd: max > 0 && window.scrollY >= max - 1,
      user: performance.now() - lastUserInput < 400,
    });
  }, { passive: true });

  window.mdv = {
    anchors,

    // §7: the page is driven by source line, not by pixels, so the panes stay
    // aligned across a re-render that changes block heights.
    scrollToLine,
    scrollToEnd,
    lineAtTop: () => lineAtOffset(window.scrollY, knotList()),
    anchorCount: () => anchors().length,
    // §13 compares this implementation of §7.2 against the Swift one, so both
    // are reachable from a test rather than only from the app. The anchors are
    // the input both sides build their map from.
    anchorsForTest: () => anchors(),
    offsetForLineForTest: (line) => offsetForLine(line, knotList()),
    lineAtOffsetForTest: (offset) => lineAtOffset(offset, knotList()),
    knotsForTest: () => knotList(),
    // §13: the rebuild must have happened off the scroll path, so a map nobody
    // has asked for yet is already warm.
    mapIsWarmForTest: () => knotCache !== null,

    // §4.3: a settings change that is only a custom property never
    // re-renders. The properties are set on the root element, so they beat the
    // stylesheet's `:root` defaults without touching a single node.
    style(vars) {
      const root = document.documentElement;
      const seen = new Set();
      let changed = false;
      // §7: where the reader is, *before* the properties move every block.
      // Base size is the single likeliest live settings edit, and it changes
      // the height of everything while the page keeps its pixel scrollTop:
      // measured, 16 → 24 px moved the preview three sections away from the
      // source, and 24 → 15 px moved it seven — 28% of the document. The
      // `ResizeObserver` below invalidates the anchor map but re-asserts
      // nothing, because `heldLine` is null outside the 2 s window `apply()`
      // opens. So the line is captured here and held after.
      const held = lineAtOffset(window.scrollY, knotList());
      for (const name in vars) {
        seen.add(name);
        if (root.style.getPropertyValue(name) !== vars[name]) {
          root.style.setProperty(name, vars[name]);
          changed = true;
        }
      }
      // An unset colour arrives as an *absent* key rather than an empty value,
      // so a property that was set and is now cleared has to be removed here —
      // otherwise reverting a colour would leave the old one in force.
      for (const name of Array.from(root.style)) {
        if (name.startsWith("--") && !seen.has(name)) {
          root.style.removeProperty(name);
          changed = true;
        }
      }
      // Margin notes are positioned in script against a width the settings can
      // move, so a restyle has to re-place them. Every other mode is laid out
      // by CSS alone and needs nothing here.
      if (changed && requestedMode === "margin") typeset(placeFootnotes(requestedMode));
      if (changed && held !== null) {
        // The map describes the old heights; measuring after the properties
        // are set is what makes the new offset for the same line.
        knotCache = knots(anchors());
        // `holdLine` rather than a single scroll: fonts and the observer's own
        // re-placement land over the next few frames, and each one moves what
        // was just measured (§7.1).
        withoutReporting(() => holdLine(held));
      }
      return changed;
    },

    // The syntax theme is the one ⚙ setting the page can serve by itself: both
    // stylesheets are already loaded, so this only decides which one applies.
    syntaxTheme(name) {
      const light = document.getElementById("hl-light");
      const dark = document.getElementById("hl-dark");
      if (!light || !dark) return false;
      if (name === "github") {
        light.media = "all";
        dark.media = "not all";
      } else if (name === "github-dark") {
        light.media = "not all";
        dark.media = "all";
      } else {
        light.media = "(prefers-color-scheme: light)";
        dark.media = "(prefers-color-scheme: dark)";
      }
      return true;
    },

    // §10, first half: every URL the rendered document holds, read off the DOM
    // so the values are the *decoded* ones. Swift used to scan the emitted
    // markup for `src="` instead, which yields `mdviewer://doc/a&amp;b.png`
    // while `getAttribute("src")` yields `mdviewer://doc/a&b.png` — the two
    // sides could never agree, and every filename containing `&`, `<`, `>` or
    // `"` silently exported as a dead custom-scheme URL. Swift resolves these
    // and hands the map straight back to `exportSnapshot`, so its keys are by
    // construction the strings the lookups below will use.
    exportURLs() {
      const root = content();
      const attribute = (selector, name) =>
        Array.from(root.querySelectorAll(selector))
          .map((el) => el.getAttribute(name))
          .filter((value) => value);
      return {
        images: attribute("img[src]", "src"),
        links: attribute("a[href]", "href"),
        // Where each wiki-link's target actually resolved (§4.4). Built from
        // the resolved path rather than the target as written, which named the
        // same file two different ways for `[[Deep]]` and `[[notes/Deep]]`.
        wiki: attribute("a.wikilink[data-target-path]", "data-target-path"),
      };
    },

    // §10: what the exporter serialises. The page is deliberately left in
    // `afterBlock` while this runs, because that is the *pre-hoist* DOM —
    // §3.5's asides can only move outward, so a serialised post-hoist document
    // could never be degraded back to after-the-block by a narrow browser
    // window, and margin mode would be frozen into the file for ever.
    exportSnapshot(replacements) {
      // A clone, so nothing here can disturb the page it was taken from. The
      // rewrites below are destructive and this entry point shares its file
      // with the live preview.
      const root = content().cloneNode(true);
      const maps = replacements || {};
      const embedded = maps.images || {};
      const unresolved = maps.unresolved || {};
      const links = maps.links || {};
      const wiki = maps.wiki || {};

      // §10 embeds local images. Swift reads them from disk and passes them in
      // here, so the src is rewritten on the *element* rather than by patching
      // the serialised string — attribute quoting and escaping are the DOM's
      // problem, not a regular expression's.
      for (const img of Array.from(root.querySelectorAll("img"))) {
        const source = img.getAttribute("src");
        if (!source) continue;
        // §4.1's marker records what *this* page made of the image, and this
        // page is not the reader's browser: the export CSP is `img-src
        // mdviewer: data:`, so every remote image failed here and shipped
        // pre-labelled "Image not found" to a reader for whom it loads
        // perfectly. Swift decides instead — it is holding the bytes — so the
        // offscreen render's verdict is scrubbed and only its own is applied.
        // A title the author wrote is already gone at this point: the error
        // listener overwrote it in the live DOM before the clone was taken.
        if (img.dataset.unresolved) {
          delete img.dataset.unresolved;
          img.classList.remove("unresolved");
          img.removeAttribute("title");
        }
        if (source in embedded) img.setAttribute("src", embedded[source]);
        if (source in unresolved) {
          img.dataset.unresolved = "1";
          img.classList.add("unresolved");
          img.title = unresolved[source];
        }
      }

      // §3.4 rewrites every relative destination to `mdviewer://doc/…`, link as
      // well as image, and that scheme resolves nowhere outside this app: an
      // ordinary `[see other](other.md)` used to export as a link the reader's
      // browser could not follow at all.
      for (const link of Array.from(root.querySelectorAll("a[href]"))) {
        const href = link.getAttribute("href");
        if (href in links) link.setAttribute("href", links[href]);
      }

      // §10: a wiki-link becomes a relative href with `.md` rewritten to
      // `.html`; an unresolved one becomes a `<span>`, never a dead link the
      // reader can click into nothing.
      for (const link of Array.from(root.querySelectorAll("a.wikilink"))) {
        if (link.classList.contains("broken")) {
          const span = document.createElement("span");
          span.className = link.className;
          span.textContent = link.textContent;
          link.replaceWith(span);
          continue;
        }
        const path = link.getAttribute("data-target-path");
        if (path in wiki) link.setAttribute("href", wiki[path]);
        link.removeAttribute("data-target");
        link.removeAttribute("data-target-path");
      }

      return {
        content: root.innerHTML,
        // Each decides whether a dependency is worth shipping: KaTeX's fonts
        // are ~200 KB, and a document with no maths should not carry them.
        hasMath: !!root.querySelector(".math-inline, .math-display"),
        hasCode: !!root.querySelector("pre code"),
        hasFootnotes: !!root.querySelector("aside.footnote"),
        // §10's invariant, counted here rather than by searching the serialised
        // string: an app-only URL left in a `src` or an `href` is a reference
        // the reader can never resolve, and a `mdviewer://file/…` one carries
        // the author's home directory into a document they are mailing. Asking
        // the DOM keeps a document that merely *writes about* the scheme —
        // this project's own spec does — from being called a failure.
        stragglers: Array.from(root.querySelectorAll('[src^="mdviewer:"], [href^="mdviewer:"]'))
          .map((el) => el.getAttribute("src") || el.getAttribute("href")),
      };
    },

    // The exported file's own entry point. Placement runs once on load; the
    // `ResizeObserver` above then re-runs it on every resize, which is what
    // lets margin mode degrade in a browser window the author never saw.
    standalone(mode) {
      requestedMode = mode || "endOfDocument";
      typeset(placeFootnotes(requestedMode));
      return true;
    },

    apply(payload) {
      const keys = payload.keys || [];
      const lines = payload.lines || [];
      const html = payload.html || {};
      documentSaved = payload.documentSaved !== false;
      requestedMode = payload.footnoteMode || "endOfDocument";
      // Re-anchoring is right for an edit below the fold and wrong for a block
      // prepended *above* a reader who is at the top: §8.3's Front Matter ▸
      // Show as Metadata inserts at index 0, and the restore then scrolled the
      // page down by exactly the new block's height to keep the old first block
      // still — so the setting looked completely inert. Verified in a real web
      // view with the app's own shell: scrollY went 0 → 89 and every metadata
      // row landed above the viewport. At the top there is nothing to preserve;
      // the top is the position.
      const anchor = window.scrollY <= 1 ? null : topAnchor();
      const result = withoutReporting(() => {
        const morphed = morph(keys, lines, html);
        invalidateAnchors();
        typeset(morphed.inserted);
        // Hoisting runs *after* the morph, over the post-morph tree: the morph
        // diffs freshly emitted HTML in which asides are still inline (§3.5).
        typeset(placeFootnotes(requestedMode));
        restore(anchor);
        // Only when there is a line to put back: the map is one pass over
        // every block element, and this is the keystroke path (§12).
        if (payload.restoreLine != null || heldLine !== null) {
          knotCache = knots(anchors());
          if (payload.restoreLine != null) holdLine(payload.restoreLine);
          else reassertHeld();
        }
        return morphed;
      });
      const placeholder = document.getElementById("placeholder");
      if (placeholder) placeholder.hidden = keys.length > 0;
      // `inserted` is for KaTeX and highlight.js, which run over those nodes
      // only. `missing` means the sender's idea of the DOM was stale and it
      // should resend in full.
      return { inserted: result.inserted.length, missing: result.missing };
    },
  };
})();
