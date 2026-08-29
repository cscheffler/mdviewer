// Preview bridge. Applies a rendered block list to the DOM by keyed morph,
// never by replacing the body (§4.2).
(() => {
  const content = () => document.getElementById("content");

  // Identity is the content hash. Surviving nodes keep their DOM identity, so
  // an edit in one block leaves every other block's node — and its selection,
  // find state and (from M2) typeset maths — untouched.
  function morph(blocks) {
    const root = content();
    const existing = new Map();
    for (const el of Array.from(root.children)) {
      const key = el.dataset.key;
      if (key && !existing.has(key)) existing.set(key, el);
      else el.remove();
    }

    const inserted = [];
    let cursor = root.firstElementChild;

    for (const block of blocks) {
      const survivor = existing.get(block.key);
      if (survivor) {
        existing.delete(block.key);
        if (survivor === cursor) {
          cursor = cursor.nextElementSibling;
        } else {
          root.insertBefore(survivor, cursor);
        }
        // Same content means every nested line shifted by the same delta, so
        // the lines are patched arithmetically rather than by re-parsing HTML.
        shiftLines(survivor, block.line - Number(survivor.dataset.srcLine || block.line));
      } else {
        const holder = document.createElement("div");
        holder.innerHTML = block.html;
        const node = holder.firstElementChild;
        if (!node) continue;
        node.dataset.key = block.key;
        root.insertBefore(node, cursor);
        inserted.push(node);
      }
    }

    for (const orphan of existing.values()) orphan.remove();
    return inserted;
  }

  function shiftLines(node, delta) {
    if (!delta) return;
    const targets = [node, ...node.querySelectorAll("[data-src-line]")];
    for (const el of targets) {
      const value = Number(el.getAttribute("data-src-line"));
      if (!Number.isNaN(value)) el.setAttribute("data-src-line", value + delta);
    }
  }

  // Re-anchor across the morph so an edit elsewhere does not jump the view.
  function topAnchor() {
    for (const el of content().querySelectorAll("[data-src-line]")) {
      const box = el.getBoundingClientRect();
      if (box.bottom > 0) return { line: Number(el.dataset.srcLine), offset: box.top };
    }
    return null;
  }

  function restore(anchor) {
    if (!anchor) return;
    const el = content().querySelector(`[data-src-line="${anchor.line}"]`);
    if (!el) return;
    window.scrollBy(0, el.getBoundingClientRect().top - anchor.offset);
  }

  window.mdv = {
    apply(blocks) {
      const anchor = topAnchor();
      const inserted = morph(blocks);
      restore(anchor);
      const placeholder = document.getElementById("placeholder");
      if (placeholder) placeholder.hidden = blocks.length > 0;
      // Returned for M2: KaTeX and highlight.js run over these nodes only.
      return inserted.length;
    },
  };
})();
