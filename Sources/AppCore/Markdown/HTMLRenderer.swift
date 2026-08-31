import Foundation

/// Render tree to HTML (§3.4). Every block carries `data-src-line` and
/// `data-src-end`, which are the scroll-sync anchor set (§7) and survive into
/// the export.
final class HTMLRenderer {
    /// Every `fnref-…` this render has emitted. §3.5 numbers a repeat citation
    /// `fnref-<id>-2`, which is the same string as the *first* citation of a
    /// note named `<id>-2`: `A[^a] B[^a] C[^a-2]` emitted `fnref-a-2` twice.
    /// Two elements sharing an id is invalid HTML, and it reaches §10's export,
    /// where the second note's back-link returns to the wrong citation.
    ///
    /// One renderer renders one document, which is what makes this a set rather
    /// than something the caller has to thread through.
    private var emittedIDs: Set<String> = []

    /// §8.3's structural settings. The renderer is created per render, so this
    /// is a stored property rather than a parameter on every method.
    private let options: RenderOptions

    init(options: RenderOptions = RenderOptions()) {
        self.options = options
    }

    /// Top-level blocks are emitted separately so §4.2 can diff them by content
    /// hash. Nested blocks are inlined into their parent's fragment.
    func render(_ blocks: [Block]) -> [RenderedBlock] {
        blocks.map { block in
            let html = fragment(block)
            return RenderedBlock(key: Self.contentKey(html), line: block.line, html: html)
        }
    }

    /// Hashes the fragment with every source-line attribute elided — including
    /// an aside's `data-footnote-line`, which moves whenever a line is inserted
    /// above the definitions and would otherwise re-key every footnote.
    ///
    /// Hashing the raw HTML would fold the line number into the key, so
    /// pressing Return would re-key every block below the caret — the whole
    /// document re-typeset the morph exists to prevent (§4.2). Lines are
    /// patched onto surviving nodes as a cheap attribute write instead.
    static func contentKey(_ html: String) -> String {
        let markers = [
            Array(" data-src-line=\"".utf8), Array(" data-src-end=\"".utf8),
            Array(" data-footnote-line=\"".utf8),
        ]
        let bytes = Array(html.utf8)
        var kept: [UInt8] = []
        kept.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if let marker = markers.first(where: { marker in
                index + marker.count <= bytes.count
                    && Array(bytes[index..<(index + marker.count)]) == marker
            }) {
                index += marker.count
                while index < bytes.count, bytes[index] != UInt8(ascii: "\"") { index += 1 }
                index += 1                      // closing quote
                continue
            }
            kept.append(bytes[index])
            index += 1
        }
        return hash(String(decoding: kept, as: UTF8.self))
    }

    /// FNV-1a: deterministic across processes, unlike Swift's seeded `Hasher`,
    /// so a morph key means the same thing in a test as in the app.
    static func hash(_ string: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            value ^= UInt64(byte)
            value &*= 0x0000_0100_0000_01B3
        }
        return String(value, radix: 36)
    }

    // MARK: - Destinations

    /// §3.4: images and links resolve relative to the *document's* directory,
    /// which the preview reaches over §4.1's custom scheme. Left alone they
    /// resolve against the shell's own origin instead, so `![](pic.png)` asks
    /// for `mdviewer://app/pic.png` and 404s inside the app bundle.
    ///
    /// Only scheme-less, non-absolute destinations are rewritten. An absolute
    /// path goes to the `file` host, which §4.1 serves without the doc-root
    /// containment check — the author wrote the path out, so it is not a
    /// relative reference escaping upward.
    static func assetURL(_ destination: String) -> String {
        let trimmed = destination.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return destination }
        // A fragment is in-page: the footnote back-link mechanism (§4.4).
        if trimmed.hasPrefix("#") { return destination }
        // Protocol-relative; leave it to be blocked by the CSP rather than
        // silently turned into a document-relative path.
        if trimmed.hasPrefix("//") { return destination }
        if trimmed.hasPrefix("/") { return "\(PreviewSchemeHandler.scheme)://file" + encoded(trimmed) }
        if let scheme = scheme(of: trimmed) {
            guard scheme == "file" else { return destination }
            let path = URL(string: trimmed)?.path ?? String(trimmed.dropFirst("file://".count))
            return "\(PreviewSchemeHandler.scheme)://file" + encoded(path)
        }
        return "\(PreviewSchemeHandler.scheme)://doc/" + encoded(trimmed)
    }

    /// `scheme:` per RFC 3986, which is also what tells `C:\x` (not a scheme)
    /// from `mailto:x`.
    private static func scheme(of destination: String) -> String? {
        guard let colon = destination.firstIndex(of: ":") else { return nil }
        let candidate = destination[destination.startIndex..<colon]
        guard let first = candidate.first, first.isLetter else { return nil }
        let allowed = candidate.allSatisfy { $0.isLetter || $0.isNumber || "+-.".contains($0) }
        return allowed ? candidate.lowercased() : nil
    }

    /// Spaces are the one thing markdown authors routinely leave unencoded in a
    /// destination; everything else is passed through so existing escapes are
    /// not double-encoded.
    private static func encoded(_ path: String) -> String {
        path.replacingOccurrences(of: " ", with: "%20")
    }

    /// §3.5: the first reference keeps the bare `fnref-<id>`, so an existing
    /// link to it still lands; later ones are numbered.
    static func referenceID(_ id: String, _ occurrence: Int) -> String {
        occurrence <= 1 ? "fnref-\(id)" : "fnref-\(id)-\(occurrence)"
    }

    /// …and the result is claimed, so a collision with a note whose id merely
    /// looks like a numbered citation takes the next free suffix instead.
    private func claimReferenceID(_ id: String, _ occurrence: Int) -> String {
        let candidate = Self.referenceID(id, occurrence)
        var claimed = candidate
        var suffix = 2
        while !emittedIDs.insert(claimed).inserted {
            claimed = "\(candidate)-\(suffix)"
            suffix += 1
        }
        return claimed
    }

    /// §3.3 preserves a document's raw HTML, and §4.1's CSP has no say over
    /// `<meta http-equiv="refresh">`: it navigates with no script and no click.
    /// §4.4's policy refuses the navigation, and this makes sure it is never
    /// attempted — the two together are what stops a file opening a URL in the
    /// user's browser just by being previewed.
    static func withoutMetaRefresh(_ raw: String) -> String {
        guard raw.range(of: "<meta", options: .caseInsensitive) != nil else { return raw }
        var out = ""
        var rest = Substring(raw)
        while let open = rest.range(of: "<meta", options: .caseInsensitive) {
            out += rest[..<open.upperBound]
            rest = rest[open.upperBound...]
            // `<metadata>` is not a meta tag.
            guard let delimiter = rest.first,
                  delimiter == ">" || delimiter == "/" || delimiter.isWhitespace,
                  let close = rest.firstIndex(of: ">")
            else { continue }
            let tag = rest[..<rest.index(after: close)].lowercased()
            if tag.contains("http-equiv"), tag.contains("refresh") {
                out.removeLast("<meta".count)
                rest = rest[rest.index(after: close)...]
            }
        }
        return out + rest
    }

    // MARK: - Blocks

    /// §3.4: every block element carries its start *and* end line. §7's
    /// interpolation reads the extent, not just the anchor point.
    static func anchor(_ lines: LineSpan) -> String {
        " data-src-line=\"\(lines.start)\" data-src-end=\"\(lines.end)\""
    }

    /// A paragraph holding one image and nothing else, as a captioned figure.
    /// Returns nil when the paragraph has any other content, so ordinary prose
    /// with an inline image is untouched.
    /// The single image a paragraph consists of, or nil if the paragraph holds
    /// anything else.
    ///
    /// CSS cannot ask this question. `p > img:only-child` counts *element*
    /// children only, so it matches an image with a sentence wrapped around it
    /// — which is how "block-level only where the image is the paragraph"
    /// still broke every inline image. Only the renderer knows.
    private func soleImage(_ inlines: [Inline]) -> (source: String, title: String?, alt: [Inline])? {
        var image: (source: String, title: String?, alt: [Inline])?
        for inline in inlines {
            switch inline {
            case .image(let source, let title, let alt):
                if image != nil { return nil }          // two images: not a figure
                image = (source, title, alt)
            case .text(let text) where text.trimmingCharacters(in: .whitespaces).isEmpty:
                continue
            default:
                return nil
            }
        }
        return image
    }

    private func figureFragment(_ inlines: [Inline], line: String) -> String? {
        guard let image = soleImage(inlines) else { return nil }
        let caption = plainText(image.alt)
        let rendered = render(Inline.image(source: image.source, title: image.title, alt: image.alt))
        // No alt text is no caption — but still a figure, so the layout does
        // not jump when a caption is added to one image among several.
        let figcaption = caption.isEmpty ? "" : "<figcaption>\(escape(caption))</figcaption>"
        return "<figure\(line)>\(rendered)\(figcaption)</figure>"
    }

    func fragment(_ block: Block) -> String {
        let line = Self.anchor(block.lines)
        switch block {
        case .heading(let level, let inlines, _):
            return "<h\(level)\(line)>\(render(inlines))</h\(level)>"

        case .paragraph(let inlines, _):
            // A caption only makes sense for an image that *is* the paragraph.
            // Wrapping an inline image mid-sentence would put a `<figure>`
            // inside a `<p>`, which the parser closes the paragraph to escape —
            // splitting the sentence around it.
            if options.imageCaptions, let figure = figureFragment(inlines, line: line) {
                return figure
            }
            // Marked for the stylesheet, which cannot detect this itself: only
            // a paragraph that *is* an image gets a block image box, and so
            // §8.3's alignment. Everything else stays inline, mid-sentence.
            let cls = soleImage(inlines) != nil ? " class=\"image-block\"" : ""
            return "<p\(cls)\(line)>\(render(inlines))</p>"

        case .codeBlock(let language, let code, _):
            let cls = language.map { " class=\"language-\(escape($0))\"" } ?? ""
            // The gutter is built in the page, not here: highlight.js replaces
            // this element's innerHTML, so numbers emitted inside it would be
            // thrown away the moment the block is highlighted.
            let gutter = options.lineNumbers ? " class=\"line-numbers\"" : ""
            return "<pre\(gutter)\(line)><code\(cls)>\(escape(code))</code></pre>"

        case .list(let ordered, let start, let tight, let items, _):
            let name = ordered ? "ol" : "ul"
            let startAttr = ordered && start != 1 ? " start=\"\(start)\"" : ""
            let cls = tight ? " class=\"tight\"" : ""
            let body = items.map { item -> String in
                let task = item.checkbox != nil ? " class=\"task\"" : ""
                return "<li\(task)>\(itemContent(item, tight: tight))</li>"
            }.joined()
            return "<\(name)\(line)\(startAttr)\(cls)>\(body)</\(name)>"

        case .table(let alignments, let head, let rows, _):
            func cell(_ tag: String, _ inlines: [Inline], _ column: Int) -> String {
                let alignment = column < alignments.count ? alignments[column] : .none
                let style = alignment == .none ? "" : " style=\"text-align:\(alignment.rawValue)\""
                return "<\(tag)\(style)>\(render(inlines))</\(tag)>"
            }
            let header = head.isEmpty ? "" :
                "<thead><tr>\(head.enumerated().map { cell("th", $1, $0) }.joined())</tr></thead>"
            let body = rows.map { row in
                "<tr>\(row.enumerated().map { cell("td", $1, $0) }.joined())</tr>"
            }.joined()
            return "<table\(line)>\(header)<tbody>\(body)</tbody></table>"

        case .blockQuote(let blocks, _):
            return "<blockquote\(line)>\(blocks.map(fragment).joined())</blockquote>"

        case .callout(let kind, let title, let collapsed, let blocks, _):
            // `nil` means the source said nothing — `> [!NOTE]` rather than
            // `[!NOTE]-` or `[!NOTE]+` — so the setting decides. An explicit
            // marker in the document always wins over the default.
            let startsClosed = collapsed ?? options.calloutsCollapsed
            let openAttr = startsClosed ? "" : " open"
            // The title is a run of inlines, not a string: `[!TIP] A *fancy*
            // title` must keep its emphasis in the summary rather than have
            // everything past the first markup demoted into the body (§3.3).
            let heading = title.map { render($0) } ?? escape(kind.rawValue.capitalized)
            return """
            <div class="callout callout-\(kind.rawValue)"\(line)>\
            <details\(openAttr)><summary>\(heading)</summary>\
            \(blocks.map(fragment).joined())</details></div>
            """

        case .mathDisplay(let tex, _):
            return "<div class=\"math-display\"\(line)>\(escape(tex))</div>"

        case .footnoteDefinition(let id, let number, let blocks, _):
            // No `id` here: §3.5 presents the definition inline, in a trailing
            // section, or in the margin, and only the copy actually on screen
            // may own `fn-…` — two elements sharing it would break the
            // reference link. The bridge assigns it after placement.
            //
            // `data-src-line` is where the aside *sits* — beside its reference —
            // so the anchor sequence never runs backwards; the definition's own
            // line is kept separately for §7.2's reverse mapping and the export
            // (§3.4).
            //
            // The number is the aside's own because `afterBlock` and `margin`
            // have no `<ol>` to take it from; §3.5's CSS surfaces it there and
            // the margin clone carries it across (§3.5).
            let origin = blocks.first.map { " data-footnote-line=\"\($0.lines.start)\"" } ?? ""
            return """
            <aside class="footnote" data-footnote="\(escape(id))" \
            data-footnote-number="\(number)"\(origin)\(line)>\
            \(blocks.map(fragment).joined())</aside>
            """

        case .thematicBreak:
            return "<hr\(line)>"

        case .htmlBlock(let raw, _):
            return "<div class=\"raw-html\"\(line)>\(Self.withoutMetaRefresh(raw))</div>"
        }
    }

    /// In a tight list, CommonMark renders item paragraphs without `<p>`.
    private func unwrapped(_ block: Block) -> String {
        if case .paragraph(let inlines, _) = block { return render(inlines) }
        return fragment(block)
    }

    /// A task checkbox goes *inside* the item's first paragraph, not before it.
    /// A loose list wraps items in `<p>`, and a checkbox emitted outside that
    /// block sits on its own line.
    private func itemContent(_ item: ListItem, tight: Bool) -> String {
        let box: String = switch item.checkbox {
        case .checked: "<input type=\"checkbox\" checked disabled> "
        case .unchecked: "<input type=\"checkbox\" disabled> "
        case nil: ""
        }
        guard !box.isEmpty, let first = item.blocks.first,
              case .paragraph(let inlines, let lines) = first
        else {
            return box + item.blocks.map { tight ? unwrapped($0) : fragment($0) }.joined()
        }
        let head = tight
            ? box + render(inlines)
            : "<p\(Self.anchor(lines))>\(box)\(render(inlines))</p>"
        let rest = item.blocks.dropFirst().map { tight ? unwrapped($0) : fragment($0) }.joined()
        return head + rest
    }

    // MARK: - Inlines

    func render(_ inlines: [Inline]) -> String {
        inlines.map(render).joined()
    }

    func render(_ inline: Inline) -> String {
        switch inline {
        case .text(let s):             escape(s)
        case .emphasis(let c):         "<em>\(render(c))</em>"
        case .strong(let c):           "<strong>\(render(c))</strong>"
        case .strikethrough(let c):    "<del>\(render(c))</del>"
        case .code(let s):             "<code>\(escape(s))</code>"
        case .link(let destination, let title, let label):
            "<a href=\"\(escape(Self.assetURL(destination)))\"\(title.map { " title=\"\(escape($0))\"" } ?? "")>\(render(label))</a>"
        case .image(let source, let title, let alt):
            "<img src=\"\(escape(Self.assetURL(source)))\" alt=\"\(escape(plainText(alt)))\"\(title.map { " title=\"\(escape($0))\"" } ?? "")>"
        case .wikiLink(let target, let label, let path):
            // `data-target-path` is where the target actually resolved, which
            // is what §10's export builds its href from. `data-target` stays as
            // the target the author wrote, because that is what §4.4's
            // "unresolved — offer to create it" needs to name the new file.
            "<a class=\"wikilink\(path == nil ? " broken" : "")\"\(path.map { " data-target-path=\"\(escape($0))\"" } ?? "") data-target=\"\(escape(target))\">\(escape(label ?? target))</a>"
        case .footnoteReference(let id, let number, let occurrence):
            // One id per *occurrence* (§3.5): two references sharing `fnref-a`
            // is invalid HTML, and the back-link from the second one lands on
            // the first.
            "<sup class=\"footnote-ref\"><a href=\"#fn-\(escape(id))\" id=\"\(escape(claimReferenceID(id, occurrence)))\" data-footnote-ref=\"\(escape(id))\">\(number)</a></sup>"
        case .mathInline(let tex):     "<span class=\"math-inline\">\(escape(tex))</span>"
        case .inlineHTML(let raw):     Self.withoutMetaRefresh(raw)
        case .softBreak:               "\n"
        case .lineBreak:               "<br>"
        }
    }

    func plainText(_ inlines: [Inline]) -> String {
        inlines.map { inline in
            switch inline {
            case .text(let s), .code(let s), .mathInline(let s): s
            case .emphasis(let c), .strong(let c), .strikethrough(let c): plainText(c)
            case .link(_, _, let c), .image(_, _, let c): plainText(c)
            case .wikiLink(let target, let label, _): label ?? target
            case .footnoteReference(_, let n, _): String(n)
            case .softBreak: " "
            case .lineBreak: " "
            case .inlineHTML: ""
            }
        }.joined()
    }

    func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for character in s {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.append(character)
            }
        }
        return out
    }
}
