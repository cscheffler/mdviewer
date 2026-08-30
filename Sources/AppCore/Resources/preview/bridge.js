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
            errorColor: "#c2410c",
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
    }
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
    for (const el of content().querySelectorAll("[data-src-line]")) {
      if (el.closest("[data-footnote]")) continue;
      const line = Number(el.getAttribute("data-src-line"));
      if (!Number.isFinite(line) || seen.has(line)) continue;
      seen.add(line);
      const box = el.getBoundingClientRect();
      out.push({ line, top: box.top + window.scrollY, height: box.height });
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
  const MARGIN_MIN_WIDTH = 660;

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
    const degraded = mode === "margin" && paneWidth < MARGIN_MIN_WIDTH;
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
    geometryTimer = setTimeout(() => typeset(placeFootnotes(requestedMode)), 80);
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

  let anchorCache = null;

  function anchorList() {
    if (!anchorCache) anchorCache = anchors();
    return anchorCache;
  }

  // Anything that moves content invalidates the map (§7.1). The events are
  // already funnelled through the morph and the geometry observer, so
  // invalidating there covers KaTeX, highlight.js, images, fonts and resizes.
  function invalidateAnchors() {
    anchorCache = null;
  }

  function offsetForLine(line, list) {
    if (!list.length) return null;
    const first = list[0];
    const last = list[list.length - 1];
    if (list.length === 1 || line <= first.line) return first.top;
    if (line >= last.line) return last.top;

    let low = 0;
    let high = list.length - 2;
    while (low < high) {
      const mid = (low + high + 1) >> 1;
      if (list[mid].line <= line) low = mid; else high = mid - 1;
    }
    const a = list[low];
    const b = list[low + 1];
    const width = b.line - a.line;
    if (width <= 0) return a.top;
    return a.top + ((line - a.line) / width) * (b.top - a.top);
  }

  function lineAtOffset(offset, list) {
    if (!list.length) return null;
    const first = list[0];
    const last = list[list.length - 1];
    if (list.length === 1 || offset <= first.top) return first.line;
    if (offset >= last.top) return last.line;

    let low = 0;
    let high = list.length - 2;
    while (low < high) {
      const mid = (low + high + 1) >> 1;
      if (list[mid].top <= offset) low = mid; else high = mid - 1;
    }
    const a = list[low];
    const b = list[low + 1];
    const height = b.top - a.top;
    if (height <= 0) return a.line;
    return a.line + ((offset - a.top) / height) * (b.line - a.line);
  }

  // Our own scrolls must not be reported back as user input, or the two panes
  // drive each other and drift (§7.3). Cleared on the next frame, once the
  // scroll event this caused has been delivered.
  let programmatic = 0;

  function scrollToLine(line) {
    const y = offsetForLine(line, anchorList());
    if (y === null) return;
    programmatic += 1;
    window.scrollTo(0, y);
    requestAnimationFrame(() => {
      requestAnimationFrame(() => { programmatic = Math.max(0, programmatic - 1); });
    });
  }

  window.addEventListener("scroll", () => {
    if (programmatic > 0) return;
    const line = lineAtOffset(window.scrollY, anchorList());
    if (line === null) return;
    window.webkit?.messageHandlers?.sync?.postMessage(line);
  }, { passive: true });

  window.mdv = {
    anchors,

    // §7: the page is driven by source line, not by pixels, so the panes stay
    // aligned across a re-render that changes block heights.
    scrollToLine,
    lineAtTop: () => lineAtOffset(window.scrollY, anchorList()),
    anchorCount: () => anchorList().length,
    // §13 compares this implementation of §7.2 against the Swift one, so both
    // are reachable from a test rather than only from the app.
    anchorsForTest: () => anchorList(),
    offsetForLineForTest: (line) => offsetForLine(line, anchorList()),

    apply(payload) {
      const keys = payload.keys || [];
      const lines = payload.lines || [];
      const html = payload.html || {};
      documentSaved = payload.documentSaved !== false;
      requestedMode = payload.footnoteMode || "endOfDocument";
      const anchor = topAnchor();
      const result = morph(keys, lines, html);
      invalidateAnchors();
      typeset(result.inserted);
      // Hoisting runs *after* the morph, over the post-morph tree: the morph
      // diffs freshly emitted HTML in which asides are still inline (§3.5).
      typeset(placeFootnotes(requestedMode));
      restore(anchor);
      const placeholder = document.getElementById("placeholder");
      if (placeholder) placeholder.hidden = keys.length > 0;
      // `inserted` is for KaTeX and highlight.js, which run over those nodes
      // only. `missing` means the sender's idea of the DOM was stale and it
      // should resend in full.
      return { inserted: result.inserted.length, missing: result.missing };
    },
  };
})();
