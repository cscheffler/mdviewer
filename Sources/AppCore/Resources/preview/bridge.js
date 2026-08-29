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

  window.mdv = {
    apply(payload) {
      const keys = payload.keys || [];
      const lines = payload.lines || [];
      const html = payload.html || {};
      const anchor = topAnchor();
      const result = morph(keys, lines, html);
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
