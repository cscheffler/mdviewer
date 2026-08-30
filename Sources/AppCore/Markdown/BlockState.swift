import Foundation

/// The block context a line *begins* in.
///
/// Computed once per document and consulted by every preprocessor step (§3.1),
/// so that a line shaped like front matter or a footnote definition inside a
/// fenced block is left alone. M3's highlighter and M8's typography classifier
/// consume the same states.
public enum BlockState: Equatable, Sendable {
    case none
    case frontMatter
    case fence(marker: Character, length: Int, indent: Int)
    case htmlBlock
    /// Four spaces (or a tab) past the enclosing container's content column.
    /// Without this state the preprocessor fills placeholders into indented
    /// code — the filler reaches the HTML, and every later span on the page
    /// takes the wrong payload (§3.1).
    case indentedCode

    public var isNone: Bool { self == .none }
}

/// One line of source, with the UTF-8 byte range it occupies.
///
/// Byte ranges, not character ranges: cmark reports `SourceRange` columns as
/// UTF-8 byte offsets, so every offset in the pipeline is measured the same way
/// (§3.1).
public struct SourceLine: Sendable {
    public let number: Int              // 1-indexed
    public let byteRange: Range<Int>    // excludes the terminator
    public let text: String
    public let state: BlockState        // the state this line begins in
}

public enum LineScanner {
    /// Splits on LF, CRLF and a lone CR — cmark breaks on all three, and only
    /// text that came through `TextFile` has been normalised; pasted text and
    /// `Document.text` have not — then labels each line with the block state it
    /// begins in.
    /// Everything the scanner carries from one line to the next.
    ///
    /// `BlockState` alone is not enough: two lines can share a block state and
    /// still differ in open list containers or whether a paragraph is open, and
    /// §5.2's "re-scan until the state matches" is only sound if the comparison
    /// covers all of it.
    public struct ScanState: Equatable, Sendable {
        var block: BlockState = .none
        // The content column of each open list item, outermost first. Indented
        // code inside a list begins four columns past the *item's* content, not
        // past the margin.
        var listIndents: [Int] = []
        // Indented code cannot interrupt a paragraph: an indented line beneath
        // one is a lazy continuation.
        var paragraphOpen: Bool = false

        public init() {}
    }

    public static func scan(_ text: String) -> [SourceLine] {
        let raw = split(text)
        let frontMatterEnd = frontMatterClose(raw.map(\.text))

        var lines: [SourceLine] = []
        lines.reserveCapacity(raw.count)
        var state = ScanState()

        for (offset, entry) in raw.enumerated() {
            let number = offset + 1
            let inFrontMatter = frontMatterEnd.map { number <= $0 } ?? false
            let entryState = step(&state, line: entry.text, insideFrontMatter: inFrontMatter)
            lines.append(
                SourceLine(number: number, byteRange: entry.range, text: entry.text, state: entryState)
            )
        }
        return lines
    }

    /// Advances one line. Returns the state that line *begins* in, leaving
    /// `state` holding what the next line begins in.
    static func step(_ state: inout ScanState, line: String, insideFrontMatter: Bool) -> BlockState {
        // Front matter is decided for the whole block or not at all: latching
        // on an opening `---` that never closes would disable every extraction
        // step for the rest of the file (§13).
        if insideFrontMatter {
            state.block = .none
            state.paragraphOpen = false
            return .frontMatter
        }

        let blank = isBlank(line)
        let indent = indentWidth(line)
        var entryState = state.block

        switch entryState {
        case .fence(let marker, let length, _):
            if closesFence(line, marker: marker, length: length) { state.block = .none }
            state.paragraphOpen = false
            return entryState

        case .htmlBlock:
            if blank { state.block = .none }
            state.paragraphOpen = false
            return entryState

        case .indentedCode:
            // Closed by the first non-blank line not indented far enough;
            // blank lines stay inside the block.
            guard !blank, indent < (state.listIndents.last ?? 0) + 4 else {
                state.paragraphOpen = false
                return .indentedCode
            }
            state.block = .none
            entryState = .none

        case .none, .frontMatter:
            break
        }

        if blank {
            state.paragraphOpen = false
            return .none
        }

        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let thematicBreak = isThematicBreak(trimmed)

        // Close any list item this line has outdented past, so the code
        // threshold below is measured against the container we are in.
        while let innermost = state.listIndents.last, indent < innermost {
            state.listIndents.removeLast()
        }

        if indent >= (state.listIndents.last ?? 0) + 4, !state.paragraphOpen {
            state.block = .indentedCode
            return .indentedCode
        }

        if !thematicBreak, let content = listItemContentIndent(line, indent: indent) {
            state.listIndents.append(content)
        }

        if let opened = opensFence(line) {
            state.block = opened
            state.paragraphOpen = false
        } else if opensHTMLBlock(line, interruptingParagraph: state.paragraphOpen) {
            state.block = .htmlBlock
            state.paragraphOpen = false
        } else {
            // A setext underline closes the paragraph it heads rather than
            // continuing it, so what follows is measured against a heading.
            let setext = state.paragraphOpen && isSetextUnderline(line)
            state.paragraphOpen = !setext
                && opensParagraph(line, trimmed: trimmed, thematicBreak: thematicBreak)
        }
        return .none
    }

    // MARK: - Lines

    /// Byte ranges exclude the terminator, and CRLF counts as one.
    static func split(_ text: String) -> [(range: Range<Int>, text: String)] {
        let bytes = Array(text.utf8)
        var out: [(range: Range<Int>, text: String)] = []
        var start = 0
        var index = 0
        while true {
            if index == bytes.count {
                out.append((start..<index, String(decoding: bytes[start..<index], as: UTF8.self)))
                break
            }
            let byte = bytes[index]
            if byte == 0x0A || byte == 0x0D {
                out.append((start..<index, String(decoding: bytes[start..<index], as: UTF8.self)))
                if byte == 0x0D, index + 1 < bytes.count, bytes[index + 1] == 0x0A { index += 1 }
                index += 1
                start = index
                continue
            }
            index += 1
        }
        // A trailing newline yields a final empty line. It is kept, so that
        // rejoining the lines reproduces the source byte for byte; cmark
        // ignores it.
        return out
    }

    static func isBlank(_ text: String) -> Bool {
        text.allSatisfy { $0 == " " || $0 == "\t" }
    }

    /// Tabs advance to the next multiple of four, as CommonMark requires.
    static func indentWidth(_ text: String) -> Int {
        var width = 0
        for character in text {
            if character == " " { width += 1 }
            else if character == "\t" { width += 4 - (width % 4) }
            else { break }
        }
        return width
    }

    // MARK: - Front matter

    /// How far a leading `---` may be trusted to be front matter. Beyond this
    /// the scan gives up rather than swallowing the document.
    static let frontMatterScanLimit = 200

    /// The 1-indexed closing line of a *valid* front-matter block, or nil.
    ///
    /// Validated, not assumed: `---` is also a thematic break, and claiming the
    /// block on the opening fence alone deletes everything up to the next `---`
    /// in the file — verified, and named in §13.
    static func frontMatterClose(_ texts: [String]) -> Int? {
        guard texts.first == "---" else { return nil }
        var close: Int?
        var number = 2
        while number <= min(texts.count, frontMatterScanLimit) {
            if texts[number - 1] == "---" || texts[number - 1] == "..." { close = number; break }
            number += 1
        }
        guard let close else { return nil }
        for number in 2..<close where !looksLikeFrontMatter(texts[number - 1]) { return nil }
        return close
    }

    /// A key/value pair, an indented or list continuation of one, a comment, or
    /// a blank line. Prose is not front matter.
    static func looksLikeFrontMatter(_ line: String) -> Bool {
        if isBlank(line) { return true }
        if line.hasPrefix(" ") || line.hasPrefix("\t") { return true }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("#") || trimmed.hasPrefix("- ") || trimmed == "-" { return true }
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        return colon != trimmed.startIndex
    }

    // MARK: - Openers

    /// Up to three spaces of indent, then three or more backticks or tildes.
    static func opensFence(_ line: String) -> BlockState? {
        let indent = line.prefix { $0 == " " }.count
        guard indent <= 3 else { return nil }
        let rest = line.dropFirst(indent)
        guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
        let length = rest.prefix { $0 == marker }.count
        guard length >= 3 else { return nil }
        // A backtick info string may not itself contain a backtick.
        if marker == "`", rest.dropFirst(length).contains("`") { return nil }
        return .fence(marker: marker, length: length, indent: indent)
    }

    /// Newlines are trimmed as well as spaces: `split` never leaves a
    /// terminator in a line, but the source pane's line model is built over
    /// `NSTextStorage` and a stray CR there used to leave a CRLF fence
    /// permanently open, painting the rest of the file as code (§5.2).
    static func closesFence(_ line: String, marker: Character, length: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0 == marker }) else { return false }
        return trimmed.count >= length
    }

    /// `===` or `---` directly under a paragraph line, which turns that line
    /// into a heading (§5.1). Line-local code cannot see the paragraph, so the
    /// caller supplies it from `ScanState.paragraphOpen`.
    static func isSetextUnderline(_ line: String) -> Bool {
        guard indentWidth(line) <= 3 else { return false }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let marker = trimmed.first, marker == "=" || marker == "-" else { return false }
        return trimmed.allSatisfy { $0 == marker }
    }

    static func isThematicBreak(_ trimmed: String) -> Bool {
        guard let marker = trimmed.first, marker == "-" || marker == "*" || marker == "_"
        else { return false }
        let stripped = trimmed.filter { $0 != " " && $0 != "\t" }
        return stripped.count >= 3 && stripped.allSatisfy { $0 == marker }
    }

    /// The content column of a list item started on this line, if any.
    static func listItemContentIndent(_ line: String, indent: Int) -> Int? {
        let rest = line.drop { $0 == " " || $0 == "\t" }
        guard let first = rest.first else { return nil }
        var markerLength = 0
        if first == "-" || first == "+" || first == "*" {
            markerLength = 1
        } else if first.isASCII, first.isNumber {
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard digits.count <= 9,
                  let delimiter = rest.dropFirst(digits.count).first,
                  delimiter == "." || delimiter == ")"
            else { return nil }
            markerLength = digits.count + 1
        } else {
            return nil
        }
        let after = rest.dropFirst(markerLength)
        guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
        let spaces = after.prefix { $0 == " " }.count
        // Content more than four columns past the marker is code inside an
        // otherwise empty item, so the item's own content column is marker + 1.
        return indent + markerLength + (spaces == 0 || spaces > 4 ? 1 : spaces)
    }

    /// Whether this line leaves a paragraph open on the next one.
    static func opensParagraph(_ line: String, trimmed: String, thematicBreak: Bool) -> Bool {
        if trimmed.isEmpty || thematicBreak { return false }
        if trimmed.hasPrefix("#") { return false }
        if listItemContentIndent(line, indent: indentWidth(line)) != nil {
            // An item with content on its line carries a paragraph that a
            // following indented line lazily continues; an empty one does not.
            var afterMarker = Substring(trimmed)
            afterMarker = afterMarker.drop { $0 == "-" || $0 == "+" || $0 == "*" }
            afterMarker = afterMarker.drop { $0.isASCII && $0.isNumber }
            afterMarker = afterMarker.drop { $0 == "." || $0 == ")" }
            return !isBlank(String(afterMarker))
        }
        return true
    }

    /// CommonMark's HTML block openers, narrowed to the forms that matter here.
    ///
    /// Type 7 — any complete tag — is the dangerous one: matching a bare `<name`
    /// prefix turns a paragraph beginning `<kbd>…` into an HTML block and
    /// silences every extraction step down to the next blank line. It therefore
    /// requires the tag to stand alone on its line, and cannot interrupt a
    /// paragraph.
    static func opensHTMLBlock(_ line: String, interruptingParagraph: Bool) -> Bool {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        guard trimmed.first == "<" else { return false }
        let body = trimmed.dropFirst()

        // Types 2–5: comments, processing instructions, declarations, CDATA.
        if body.hasPrefix("!--") || body.hasPrefix("?") || body.hasPrefix("![CDATA[") { return true }
        if let second = body.first, second == "!" { return true }

        let closing = body.first == "/"
        let name = String(body.drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber || $0 == "-" })
        guard !name.isEmpty else { return false }
        let lowered = name.lowercased()
        let after = body.drop { $0 == "/" }.dropFirst(name.count)
        let delimited = after.isEmpty || after.first == " " || after.first == "\t"
            || after.first == ">" || after.hasPrefix("/>")

        // Types 1 and 6: a known raw-text or block-level tag name.
        if delimited, Self.rawTextTags.contains(lowered) || Self.blockTags.contains(lowered) {
            return true
        }
        // Type 7: a complete tag, alone on its line, not interrupting a paragraph.
        guard !interruptingParagraph, delimited else { return false }
        guard let close = after.firstIndex(of: ">") else { return false }
        if closing, !after[..<close].allSatisfy({ $0 == " " || $0 == "\t" }) { return false }
        return after[after.index(after: close)...].allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static let rawTextTags: Set<String> = ["pre", "script", "style", "textarea"]

    private static let blockTags: Set<String> = [
        "address", "article", "aside", "base", "basefont", "blockquote", "body", "caption",
        "center", "col", "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "frame", "frameset", "h1", "h2",
        "h3", "h4", "h5", "h6", "head", "header", "hr", "html", "iframe", "legend", "li", "link",
        "main", "menu", "menuitem", "nav", "noframes", "ol", "optgroup", "option", "p", "param",
        "search", "section", "summary", "table", "tbody", "td", "tfoot", "th", "thead", "title",
        "tr", "track", "ul",
    ]
}
