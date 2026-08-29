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

  function shiftLines(node, delta) {
    if (!delta) return;
    const targets = [node, ...node.querySelectorAll("[data-src-line], [data-src-end]")];
    for (const el of targets) {
      for (const name of ["data-src-line", "data-src-end"]) {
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

  const MARGIN_MIN_WIDTH = 900;   // §3.5: measured on the pane, not the window

  function placeFootnotes(mode) {
    const root = content();
    const section = host("footnotes");
    const margin = host("margin-notes");
    section.replaceChildren();
    margin.replaceChildren();

    const asides = Array.from(root.querySelectorAll("aside.footnote"));
    for (const aside of asides) aside.removeAttribute("id");

    // §3.5 measures the PANE, not the text column: #content is capped by
    // --measure, so testing it would degrade at every width and margin mode
    // would never appear.
    const paneWidth = document.documentElement.clientWidth;
    const degraded = mode === "margin" && paneWidth < MARGIN_MIN_WIDTH;
    const effective = degraded ? "afterBlock" : mode;
    document.body.dataset.footnotes = effective;
    document.body.dataset.footnoteDegraded = degraded ? "1" : "";

    if (effective === "afterBlock" || asides.length === 0) {
      for (const aside of asides) aside.id = "fn-" + aside.dataset.footnote;
      return [];
    }

    const copies = [];
    if (effective === "endOfDocument") {
      const list = document.createElement("ol");
      list.className = "footnote-list";
      for (const aside of asides) {
        const id = aside.dataset.footnote;
        const item = document.createElement("li");
        item.id = "fn-" + id;
        item.innerHTML = aside.innerHTML;
        const back = document.createElement("a");
        back.className = "footnote-back";
        back.href = "#fnref-" + id;
        back.textContent = "↩";
        // Into the last paragraph, not after it: appended as a sibling the
        // link becomes the last child, the paragraph stays block-level, and
        // the arrow drops onto a line of its own.
        const tail = item.lastElementChild;
        if (tail && tail.tagName === "P") tail.appendChild(back);
        else item.appendChild(back);
        list.appendChild(item);
        copies.push(item);
      }
      section.appendChild(list);
    } else {
      let floor = 0;
      for (const aside of asides) {
        const id = aside.dataset.footnote;
        const note = aside.cloneNode(true);
        note.classList.add("margin-note");
        note.id = "fn-" + id;
        margin.appendChild(note);
        copies.push(note);

        const reference = root.querySelector('[id="fnref-' + CSS.escape(id) + '"]');
        const top = reference
          ? reference.getBoundingClientRect().top + window.scrollY - margin.getBoundingClientRect().top - window.scrollY
          : floor;
        // Push later notes down rather than letting them overlap (§3.5).
        const placed = Math.max(top, floor);
        note.style.top = placed + "px";
        floor = placed + note.offsetHeight + 12;
      }
    }
    return copies;
  }

  window.mdv = {
    apply(payload) {
      const keys = payload.keys || [];
      const lines = payload.lines || [];
      const html = payload.html || {};
      const anchor = topAnchor();
      const result = morph(keys, lines, html);
      typeset(result.inserted);
      // Hoisting runs *after* the morph, over the post-morph tree: the morph
      // diffs freshly emitted HTML in which asides are still inline (§3.5).
      typeset(placeFootnotes(payload.footnoteMode || "endOfDocument"));
      restore(anchor);
      const placeholder = document.getElementById("placeholder");
      if (placeholder) placeholder.hidden = keys.length > 0;
      // `inserted` is for M2: KaTeX and highlight.js run over those nodes only.
      // `missing` means the sender's idea of the DOM was stale and it should
      // resend in full.
      return { inserted: result.inserted.length, missing: result.missing };
    },
  };
})();
